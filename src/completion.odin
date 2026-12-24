package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import "search"
import "textutil"
import "tui"

MENU_LIMIT :: 50

// The names of the project's files for "@", read again when they are old.
File_List :: struct {
	names: [dynamic]tui.Menu_Item, // folders end with "/"
	read:  time.Tick,
	known: bool,
}

@(private = "file")
MAX_FILES    :: 20_000
@(private = "file")
FILES_FRESH  :: 10 * time.Second
@(private = "file")
LONGEST_WALK :: 300 * time.Millisecond // the person is typing

file_list_destroy :: proc(files: ^File_List) {
	for item in files.names {
		delete(item.name)
	}
	delete(files.names)
	files^ = {}
}

// The commands that /help lists, in the temp allocator.
builtin_commands :: proc() -> []tui.Menu_Item {
	items := make([dynamic]tui.Menu_Item, context.temp_allocator)
	rest := REPL_HELP
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "/") {
			name, _, about := strings.partition(line, " ")
			append(&items, tui.Menu_Item{name, strings.trim_space(about), name})
		}
	}
	return items[:]
}

// What can stand where the cursor is, and the part of the text it replaces.
suggestions :: proc(s: ^Interactive, files: ^File_List, text: string, cursor: int, busy: bool) -> (items: []tui.Menu_Item, start: int) {
	before := text[:cursor]
	start = strings.last_index_any(before, " \n\t") + 1
	word := before[start:]
	if start == 0 && strings.has_prefix(word, "/") {
		all := make([dynamic]tui.Menu_Item, context.temp_allocator)
		append(&all, ..builtin_commands())
		for command in s.library.commands { // the library never changes
			append(&all, named_item(command.name, command.description))
		}
		for skill in s.library.skills {
			append(&all, named_item(skill.name, skill.description))
		}
		for prompt in s.hub.prompts {
			append(&all, named_item(prompt.command, prompt.description))
		}
		return tui.rank(word, all[:], MENU_LIMIT), start
	}
	if strings.has_prefix(word, "@") {
		path := word[1:]
		// Those are no files of the project.
		if strings.has_prefix(path, "/") || strings.has_prefix(path, "~") || strings.has_prefix(path, ".") {
			return nil, start
		}
		read_files(s, files)
		found := tui.rank(path, files.names[:], MENU_LIMIT)
		for &item in found {
			item.value = fmt.tprintf("@%s", item.name)
		}
		return found, start
	}
	command := strings.trim_space(before[:start])
	choices := make([dynamic]tui.Menu_Item, context.temp_allocator)
	switch command {
	case "/model":
		if busy { // the worker may change them
			return nil, start
		}
		for choice in s.models.choices {
			if choice.name != "" {
				append(&choices, tui.Menu_Item{choice.name, fmt.tprintf("%s at %s", choice.model, choice.base_url), choice.name})
			}
		}
	case "/effort":
		for level in ([]string{"low", "medium", "high", "xhigh", "max", "default"}) {
			append(&choices, tui.Menu_Item{level, "", level})
		}
	case "/theme":
		for name in tui.theme_names() {
			append(&choices, tui.Menu_Item{name, "", name})
		}
	}
	return tui.rank(word, choices[:], MENU_LIMIT), start
}

@(private = "file")
named_item :: proc(plain, description: string) -> tui.Menu_Item {
	name := fmt.tprintf("/%s", plain)
	return {name, textutil.printable_line(description, context.temp_allocator), name}
}

@(private = "file")
read_files :: proc(s: ^Interactive, files: ^File_List) {
	if files.known && time.tick_since(files.read) < FILES_FRESH {
		return
	}
	file_list_destroy(files)
	Reading :: struct {
		files:   ^File_List,
		folders: map[string]bool,
		since:   time.Tick,
	}
	reading := Reading{files = files, folders = make(map[string]bool, context.temp_allocator), since = time.tick_now()}
	walk := search.Walk {
		gate = s.agent.gate, // its folders never change
		data = &reading,
		visit = proc(data: rawptr, file: search.File) -> bool {
			r := (^Reading)(data)
			// A prompt cannot name a path with a space or something odd in it.
			for i in 0 ..< len(file.name) {
				if file.name[i] <= ' ' || file.name[i] == 0x7f {
					return true
				}
			}
			for at in 0 ..< len(file.name) {
				if file.name[at] == '/' && !r.folders[file.name[:at + 1]] {
					r.folders[file.name[:at + 1]] = true
					append(&r.files.names, tui.Menu_Item{name = strings.clone(file.name[:at + 1])})
				}
			}
			append(&r.files.names, tui.Menu_Item{name = strings.clone(file.name)})
			return len(r.files.names) < MAX_FILES
		},
		stop = proc(data: rawptr) -> bool {
			return time.tick_since((^Reading)(data).since) > LONGEST_WALK
		},
	}
	search.walk(&walk, s.agent.gate.root)
	files.known, files.read = true, time.tick_now()
}

// Lets the person write in $VISUAL or $EDITOR. The terminal must be free.
edit_outside :: proc(text: string) -> (result, problem: string) {
	if os.get_env("VISUAL", context.temp_allocator) == "" && os.get_env("EDITOR", context.temp_allocator) == "" {
		return "", "set $EDITOR first"
	}
	file, err := os.create_temp_file("", "openvoid-*.md") // for its owner only
	if err != nil {
		return "", "no temporary file"
	}
	path := strings.clone(os.name(file), context.temp_allocator)
	defer os.remove(path)
	_, write_err := os.write_string(file, text)
	os.close(file)
	if write_err != nil {
		return "", "cannot write the temporary file"
	}
	// The variable may hold options too.
	command := []string{"/bin/sh", "-c", `exec ${VISUAL:-$EDITOR} "$1"`, "sh", path}
	process, start_err := os.process_start({command = command, stdin = os.stdin, stdout = os.stdout, stderr = os.stderr})
	if start_err != nil {
		return "", "cannot start the editor"
	}
	state, wait_err := os.process_wait(process)
	if wait_err != nil || !state.success {
		return "", "the editor failed, nothing changed"
	}
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {
		return "", "cannot read what you wrote"
	}
	return strings.trim_right(string(data), "\n"), ""
}
