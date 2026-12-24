package tools

import "base:runtime"
import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

import "../permissions"
import "../textutil"

MAX_EDIT_BYTES     :: 16 * 1024 * 1024
MAX_QUESTION_LINES :: 400

@(private)
edit_file :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result {
	path, given, refusal, ok := path_argument(gate, args, allocator)
	if !ok {
		return refusal
	}
	old, has_old := textutil.string_field(args, "old_text")
	new, has_new := textutil.string_field(args, "new_text")
	if !has_old || !has_new {
		return failure(allocator, "missing string argument \"old_text\" or \"new_text\"")
	}
	if old == "" {
		return failure(allocator, "old_text is empty; use write_file to create a file")
	}
	if old == new {
		return failure(allocator, "old_text and new_text are the same")
	}
	replace_all, _ := args["replace_all"].(json.Boolean)

	if !gate.full_access && (permissions.is_env_file(path) || permissions.is_env_file(given)) {
		// Errors and matches would tell the model what is in it.
		return failure(allocator, "edit_file does not work on .env files; ask the user to change it")
	}
	data, problem := read_text(path, MAX_EDIT_BYTES)
	if problem != "" {
		return failure(allocator, "%s", problem)
	}
	before := string(data)

	edit: Edit
	edit, problem = find_edit(before, old, new, replace_all)
	if problem != "" {
		return failure(allocator, "%s", problem)
	}

	question := fmt.tprintf("Edit %s?\n%s", textutil.printable_line(path, context.temp_allocator), edit_preview(edit))
	if denied, allowed := approve(gate, "edit_file", relative(gate, path), question, allocator, git_danger(gate, path, given)); !allowed {
		return denied
	}
	// The user may have taken a while, and may have changed the file.
	if again, again_problem := read_text(path, MAX_EDIT_BYTES); again_problem != "" || string(again) != before {
		return failure(allocator, "the file changed in the meantime; read it again")
	}
	if problem = replace_file(gate, path, before, edit.after, true); problem != "" {
		return failure(allocator, "%s", problem)
	}

	b := strings.builder_make(allocator)
	if edit.count == 1 {
		fmt.sbprintf(&b, "replaced lines %d-%d", edit.line, edit.line + strings.count(strings.trim_suffix(edit.old, "\n"), "\n"))
	} else {
		fmt.sbprintf(&b, "replaced %d occurrences", edit.count)
	}
	if edit.loose {
		strings.write_string(&b, " (old_text matched except for white space; the indentation of new_text was adapted to the file)")
	}
	if edit.count == 1 {
		strings.write_string(&b, ". The file now has:\n")
		write_region(&b, edit.after, edit.line, strings.count(strings.trim_suffix(edit.new, "\n"), "\n") + 1)
	}
	return {output = strings.to_string(b)}
}

// Shows the changed lines and three around them, so that the model need not
// read the file again to check. Of a long change only both ends are shown.
@(private = "file")
write_region :: proc(b: ^strings.Builder, text: string, line, count: int) {
	AROUND :: 3
	SHOWN  :: 12 // of the changed lines, at each end
	WIDTH  :: 300
	rest, number, skipped := text, 0, false
	for each in strings.split_lines_iterator(&rest) {
		number += 1
		if number < line - AROUND {
			continue
		}
		if number >= line + count + AROUND {
			break
		}
		if number >= line + SHOWN && number < line + count - SHOWN {
			if !skipped {
				strings.write_string(b, "...\n")
			}
			skipped = true
			continue
		}
		shown := each[:min(len(each), WIDTH)]
		fmt.sbprintf(b, "%d: %s%s\n", number, strings.to_valid_utf8(shown, "", context.temp_allocator), "..." if len(shown) < len(each) else "")
	}
}

Edit :: struct {
	after:    string, // the whole new file
	old, new: string, // what is really replaced, and by what
	line:     int,    // of the first occurrence
	count:    int,
	loose:    bool,   // only matched when ignoring white space
}

// Whether lines end with \r\n where `old` was found at `at`.
@(private)
has_windows_lines :: proc(text: string, at: int, old: string) -> bool {
	if strings.contains(old, "\n") {
		return strings.contains(old, "\r\n")
	}
	end := at + len(old)
	if next := strings.index_byte(text[end:], '\n'); next >= 0 {
		return next > 0 && text[end + next - 1] == '\r' || next == 0 && strings.has_suffix(old, "\r")
	}
	before := strings.last_index_byte(text[:at], '\n')
	return before > 0 && text[before - 1] == '\r'
}

// Works out an edit. Models often get white space slightly wrong, so when the
// exact text is missing, whole lines are compared without it. That must match
// in exactly one place. Everything is in the temp allocator.
find_edit :: proc(text, old, new: string, replace_all: bool) -> (edit: Edit, problem: string) {
	context.allocator = context.temp_allocator

	if at := strings.index(text, old); at >= 0 {
		count := strings.count(text, old)
		if count > 1 && !replace_all {
			return {}, fmt.tprintf(
				"old_text occurs %d times, in lines %s; add lines around it to make it unique, or set replace_all",
				count, occurrence_lines(text, old),
			)
		}
		fitting := new
		if strings.contains(new, "\n") && !strings.contains(new, "\r\n") && has_windows_lines(text, at, old) {
			fitting, _ = strings.replace_all(new, "\n", "\r\n")
		}
		after, _ := strings.replace_all(text, old, fitting)
		return {after, old, fitting, strings.count(text[:at], "\n") + 1, count, false}, ""
	}

	lines := strings.split(text, "\n")
	wanted := strings.split(strings.trim_suffix(old, "\n"), "\n")
	if strings.trim_space(old) == "" {
		return {}, "old_text was not found"
	}
	found, matches := -1, 0
	for start in 0 ..= len(lines) - len(wanted) {
		same := true
		for line, i in wanted {
			if strings.trim_space(lines[start + i]) != strings.trim_space(line) {
				same = false
				break
			}
		}
		if same {
			matches += 1
			found = start if found < 0 else found
		}
	}
	if matches > 1 {
		return {}, fmt.tprintf("old_text was not found exactly, and ignoring white space it occurs %d times; copy it exactly from the file", matches)
	}
	if matches == 0 {
		return {}, not_found(lines, wanted)
	}

	old_indents, file_indents := make([]string, len(wanted)), make([]string, len(wanted))
	for line, i in wanted {
		old_indents[i], file_indents[i] = indent_of(line), indent_of(lines[found + i])
	}
	b := strings.builder_make()
	ending := "\r" if strings.has_suffix(lines[found], "\r") else ""
	last_ending := "\r" if strings.has_suffix(lines[found + len(wanted) - 1], "\r") else "" // the file may end there
	replacement := strings.split(strings.trim_suffix(new, "\n"), "\n")
	if new != "" {
		for line, i in replacement {
			if i > 0 {
				strings.write_byte(&b, '\n')
			}
			body := strings.trim_right(line, "\r")
			if i == len(replacement) - 1 {
				ending = last_ending
			}
			if strings.trim_space(body) == "" {
				strings.write_string(&b, ending)
				continue
			}
			strings.write_string(&b, adapted_indent(indent_of(body), old_indents, file_indents, wanted))
			strings.write_string(&b, strings.trim_left(body, " \t"))
			strings.write_string(&b, ending)
		}
	}
	edit.old = strings.join(lines[found:found + len(wanted)], "\n")
	edit.new = strings.to_string(b)
	edit.line = found + 1
	edit.count = 1
	edit.loose = true

	kept := make([dynamic]string)
	append(&kept, ..lines[:found])
	if new != "" {
		append(&kept, edit.new)
	}
	append(&kept, ..lines[found + len(wanted):])
	edit.after = strings.join(kept[:], "\n")
	return
}

@(private)
indent_of :: proc(line: string) -> string {
	return line[:len(line) - len(strings.trim_left(line, " \t"))]
}

// Translates an indentation used in new_text into the one the file uses,
// going by the lines of old_text. For a depth that does not occur there, the
// closest shallower line is the base and the rest is added.
@(private)
adapted_indent :: proc(indent: string, old_indents, file_indents, wanted: []string) -> string {
	best := -1
	for old, i in old_indents {
		if strings.trim_space(wanted[i]) == "" || !strings.has_prefix(indent, old) {
			continue
		}
		if best < 0 || len(old) > len(old_indents[best]) {
			best = i
		}
	}
	if best < 0 {
		return indent
	}
	return strings.concatenate({file_indents[best], indent[len(old_indents[best]):]}, context.temp_allocator)
}

@(private)
occurrence_lines :: proc(text, old: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	at, line := 0, 1
	for shown in 0 ..< 10 {
		next := strings.index(text[at:], old)
		if next < 0 {
			return strings.to_string(b)
		}
		line += strings.count(text[at:at + next], "\n")
		fmt.sbprintf(&b, ", %d" if shown > 0 else "%d", line)
		line += strings.count(old, "\n")
		at += next + len(old)
	}
	strings.write_string(&b, ", ...")
	return strings.to_string(b)
}

// Points at the place the model probably meant, with its real content.
@(private)
not_found :: proc(lines, wanted: []string) -> string {
	best, best_score := -1, 0
	for start in 0 ..< len(lines) {
		score := 0
		for line, i in wanted {
			if start + i < len(lines) && strings.trim_space(line) != "" && strings.trim_space(lines[start + i]) == strings.trim_space(line) {
				score += 1
			}
		}
		if score > best_score {
			best, best_score = start, score
		}
	}
	if best < 0 {
		return "old_text was not found; read the file again and copy the text exactly"
	}
	LIMIT :: 40
	end := min(best + min(len(wanted), LIMIT), len(lines))
	return fmt.tprintf(
		"old_text was not found. The closest place is lines %d-%d, which contain:\n%s",
		best + 1, end, strings.join(lines[best:end], "\n", context.temp_allocator),
	)
}

// The change as removed and added lines, for the question to the user.
@(private)
edit_preview :: proc(edit: Edit) -> string {
	b := strings.builder_make(context.temp_allocator)
	if edit.count > 1 {
		fmt.sbprintf(&b, "%d places, each:\n", edit.count)
	} else {
		fmt.sbprintf(&b, "line %d:\n", edit.line)
	}
	shown := 0
	for side in ([][2]string{{"- ", edit.old}, {"+ ", edit.new}}) {
		text := strings.trim_suffix(side[1], "\n")
		if side[1] == "" {
			continue
		}
		for line in strings.split(text, "\n", context.temp_allocator) {
			shown += 1
			if shown <= MAX_QUESTION_LINES {
				fmt.sbprintf(&b, "%s%s\n", side[0], strings.trim_suffix(line, "\r"))
			}
		}
	}
	if shown > MAX_QUESTION_LINES {
		fmt.sbprintf(&b, "[%d more lines are not shown]\n", shown - MAX_QUESTION_LINES)
	}
	return strings.trim_suffix(strings.to_string(b), "\n")
}

// Reads a whole text file into the temp allocator.
@(private)
read_text :: proc(path: string, limit: int) -> (data: []byte, problem: string) {
	data, problem = read_bytes(path, limit)
	if problem == "" && bytes.index_byte(data, 0) >= 0 {
		return nil, "file is binary"
	}
	return
}

@(private)
read_bytes :: proc(path: string, limit: int) -> (data: []byte, problem: string) {
	info, stat_err := os.lstat(path, context.temp_allocator)
	if stat_err != nil {
		return nil, fmt.tprintf("cannot read file: %s", os.error_string(stat_err))
	}
	// Checked before opening, also by `lstat`: opening a named pipe would block.
	if info.type != .Regular {
		return nil, "not a regular file"
	}
	if info.size > i64(limit) {
		return nil, fmt.tprintf("the file is larger than %d MiB; use run_command for it", limit / 1024 / 1024)
	}
	file, open_err := os.open(path)
	if open_err != nil {
		return nil, fmt.tprintf("cannot read file: %s", os.error_string(open_err))
	}
	defer os.close(file)
	if !opened_expected(file, path) {
		return nil, "path changed while it was being opened"
	}
	read_err: os.Error
	data, read_err = os.read_entire_file(file, context.temp_allocator)
	if read_err != nil {
		return nil, fmt.tprintf("cannot read file: %s", os.error_string(read_err))
	}
	return data, ""
}

// Writes a file and tells the gate's listener.
@(private)
replace_file :: proc(gate: ^permissions.Gate, path, before, after: string, existed: bool) -> (problem: string) {
	if problem = write_atomically(path, after, existed); problem == "" && gate.changed != nil {
		gate.changed(gate.changed_data, {path, existed, before, after})
	}
	return
}

// Writes a file so that it has either the old or the new content, never a part
// of it. `path` must be canonical. With `existed`, the file keeps its permissions.
write_atomically :: proc(path, content: string, existed: bool) -> (problem: string) {
	if err := os.mkdir_all(os.dir(path)); err != nil && err != .Exist {
		return fmt.tprintf("cannot create directory: %s", os.error_string(err))
	}
	temporary := fmt.tprintf("%s/.openvoid-%d.tmp", os.dir(path) if os.dir(path) != "/" else "", os.get_pid())
	os.remove(temporary) // left by a crashed process with the same id
	file, open_err := os.open(temporary, {.Write, .Create, .Excl}, os.perm(0o666))
	if open_err != nil {
		return fmt.tprintf("cannot write file: %s", os.error_string(open_err))
	}
	defer if problem != "" {
		os.remove(temporary)
	}
	err: os.Error
	if !opened_expected(file, temporary) {
		os.close(file)
		return "path changed while it was being opened"
	}
	if existed {
		info: os.File_Info
		info, err = os.stat(path, context.temp_allocator)
		if err == nil {
			err = os.fchange_mode(file, info.mode)
		}
	}
	if err == nil {
		_, err = os.write_string(file, content)
	}
	if close_err := os.close(file); err == nil {
		err = close_err
	}
	if err == nil {
		err = os.rename(temporary, path)
	}
	if err != nil {
		return fmt.tprintf("cannot write file: %s", os.error_string(err))
	}
	return ""
}

@(private)
git_danger :: proc(gate: ^permissions.Gate, path, given: string) -> string {
	if gate.full_access {
		return ""
	}
	if permissions.is_in_git_directory(path) || permissions.is_in_git_directory(given) {
		return "files in .git can make git run programs"
	}
	return ""
}
