// Short notes about a project that outlive a session. They are the user's own
// file, outside the project, and go into the system prompt.
package notes

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"

import "../permissions"
import "../provider"
import "../textutil"
import "../tools"
import "../userfile"

MAX_NOTES :: 100
MAX_NOTE  :: 500 // bytes
@(private)
MAX_FILE  :: 256 * 1024
@(private)
MAX_NAME  :: 220 // bytes of the folder's name in that of the file, which has at most 255

Book :: struct {
	gate:    ^permissions.Gate,
	path:    string,
	secrets: []string, // never stored
}

@(private)
SPECS := [1]provider.Tool_Spec {
	{
		name = "remember",
		description = "Keeps a short note about this project for later sessions. Only for what is not in the files and will matter again: " +
			"a decision of the user, how something is run here, a trap. No secrets, and nothing about the current task. The user is asked first.",
		parameters = `{"type":"object","properties":{"note":{"type":"string","description":"One line that makes sense on its own"}},"required":["note"]}`,
	},
}

init :: proc(book: ^Book, gate: ^permissions.Gate, home: string, secrets: []string, allocator := context.allocator) {
	name := gate.root[strings.last_index_byte(gate.root, '/') + 1:]
	if len(name) > MAX_NAME {
		name = strings.to_valid_utf8(name[:MAX_NAME], "", context.temp_allocator)
	}
	book^ = {gate = gate, secrets = secrets}
	// The first line of the file says which folder it is for.
	book.path = fmt.aprintf("%s/.local/share/openvoid/notes/%s-%016x.md", home, name if name != "" else "root", hash.fnv64a(transmute([]byte)gate.root), allocator = allocator)
}

external :: proc(book: ^Book) -> tools.External {
	return {book, SPECS[:], call}
}

// In the temp allocator. `ok` is false if there is a file that is not ours.
load :: proc(book: ^Book) -> (notes: []string, ok: bool) {
	data: string
	data, ok = read(book)
	if !ok || data == "" {
		return
	}
	list := make([dynamic]string, context.temp_allocator)
	text := strings.to_valid_utf8(data, "\ufffd", context.temp_allocator)
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, "- ") && len(list) < MAX_NOTES {
			append(&list, line[2:])
		}
	}
	return list[:], true
}

// The whole file, "" if there is none. The user may have written more than
// notes into it, which stays.
@(private)
read :: proc(book: ^Book) -> (text: string, ok: bool) {
	info, stat_err := os.lstat(book.path, context.temp_allocator)
	if stat_err == .Not_Exist {
		return "", true
	}
	if stat_err != nil || info.type != .Regular || info.size > MAX_FILE {
		return "", false
	}
	data, err := os.read_entire_file(book.path, context.temp_allocator)
	if err != nil {
		return "", false
	}
	rest := string(data)
	first, _ := strings.split_lines_iterator(&rest)
	return string(data), first == header(book)
}

// The part of the system prompt about the notes, or "".
summary :: proc(book: ^Book, allocator := context.allocator) -> string {
	list, _ := load(book)
	if len(list) == 0 {
		return ""
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, "\n\nNotes from earlier sessions in this project. They may be out of date; check what you rely on:\n")
	for note in list {
		fmt.sbprintf(&b, "\n- %s", note)
	}
	return strings.to_string(b)
}

add :: proc(book: ^Book, note: string) -> (problem: string) {
	line := textutil.redact(textutil.printable_line(strings.trim_space(note), context.temp_allocator), book.secrets, context.temp_allocator)
	if line == "" || len(line) > MAX_NOTE {
		return "a note is one line of up to 500 bytes"
	}
	list, ok := load(book)
	if !ok {
		return fmt.tprintf("%s cannot be read or belongs to something else", book.path)
	}
	for other in list {
		if other == line {
			return ""
		}
	}
	if len(list) >= MAX_NOTES {
		return "there are 100 notes already; remove some with /notes remove NUMBER"
	}
	text, _ := read(book)
	if text == "" {
		text = header(book)
	}
	return store(book, fmt.tprintf("%s\n- %s\n", strings.trim_suffix(text, "\n"), line))
}

// `number` starts at 1.
remove :: proc(book: ^Book, number: int) -> (problem: string) {
	list, _ := load(book)
	if number < 1 || number > len(list) {
		return "there is no such note"
	}
	text, _ := read(book)
	b := strings.builder_make(context.temp_allocator)
	count, inside := 0, false
	for line in strings.split_after_iterator(&text, "\n") {
		if strings.has_prefix(line, "- ") {
			count += 1
			inside = count == number
		} else if inside {
			// Its further lines are set in.
			inside = (line[0] == ' ' || line[0] == '\t') && strings.trim_space(line) != ""
		}
		if !inside {
			strings.write_string(&b, line)
		}
	}
	return store(book, strings.to_string(b))
}

@(private)
header :: proc(book: ^Book) -> string {
	return fmt.tprintf("# Notes for %s", textutil.printable_line(book.gate.root, context.temp_allocator))
}

@(private)
store :: proc(book: ^Book, text: string) -> (problem: string) {
	if len(text) > MAX_FILE {
		return fmt.tprintf("%s is full", book.path)
	}
	if err := userfile.store(book.path, transmute([]byte)text); err != nil {
		return fmt.tprintf("cannot write %s: %s", book.path, os.error_string(err))
	}
	return ""
}

@(private)
call :: proc(data: rawptr, name, arguments: string, allocator: runtime.Allocator) -> tools.Result {
	book := (^Book)(data)
	args, _ := textutil.parse_object(arguments, context.temp_allocator)
	note, ok := textutil.string_field(args, "note")
	if !ok || strings.trim_space(note) == "" {
		return {output = strings.clone("missing string argument \"note\"", allocator), failed = true}
	}
	if denied, allowed := tools.approve(book.gate, name, note, fmt.tprintf("Keep this note for later sessions in this folder?\n%s", note), allocator); !allowed {
		return denied
	}
	if problem := add(book, note); problem != "" {
		return {output = strings.clone(problem, allocator), failed = true}
	}
	return {output = strings.clone("Noted for later sessions.", allocator)}
}
