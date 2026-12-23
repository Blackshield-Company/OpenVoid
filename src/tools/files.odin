package tools

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import "../permissions"
import "../textutil"

MAX_READ_BYTES  :: 64 * 1024
MAX_DIR_ENTRIES :: 500

@(private)
read_file :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result {
	path, given, refusal, ok := path_argument(gate, args, allocator)
	if !ok {
		return refusal
	}
	first, limit: int
	if first, ok = count_argument(args, "offset", 1); !ok {
		return failure(allocator, "offset must be a line number, starting at 1")
	}
	if limit, ok = count_argument(args, "limit", max(int)); !ok {
		return failure(allocator, "limit must be a positive number of lines")
	}
	if !gate.full_access && (permissions.is_env_file(path) || permissions.is_env_file(given)) {
		question := fmt.tprintf("Read %s and send it to the model?", textutil.printable_line(path, context.temp_allocator))
		if denied, allowed := approve(gate, "read_file", relative(gate, path), question, allocator, danger = ".env files often hold secrets"); !allowed {
			return denied
		}
	}
	data, problem := read_text(path, MAX_EDIT_BYTES)
	if problem != "" {
		return failure(allocator, "%s", problem)
	}
	return {output = page(string(data), first, limit, allocator)}
}

// Cuts lines out of a text, at most MAX_READ_BYTES, and says how to go on.
@(private)
page :: proc(text: string, first, limit: int, allocator: runtime.Allocator) -> string {
	start := 0
	for _ in 1 ..< first {
		next := strings.index_byte(text[start:], '\n')
		if next < 0 || start + next + 1 == len(text) {
			return fmt.aprintf("[the file has fewer than %d lines]", first, allocator = allocator)
		}
		start += next + 1
	}
	end := start
	lines := 0
	for end < len(text) && lines < limit {
		next := strings.index_byte(text[end:], '\n')
		line_end := len(text) if next < 0 else end + next + 1
		if line_end - start > MAX_READ_BYTES {
			break
		}
		end = line_end
		lines += 1
	}
	if end == len(text) {
		return strings.clone(text[start:], allocator)
	}
	if lines == 0 { // one line that is too long
		return fmt.aprintf(
			"%s\n[truncated: first %d bytes of line %d; use run_command for the rest]",
			text[start:start + MAX_READ_BYTES], MAX_READ_BYTES, first, allocator = allocator,
		)
	}
	total := strings.count(text, "\n") + (0 if strings.has_suffix(text, "\n") else 1)
	return fmt.aprintf(
		"%s[truncated: lines %d-%d of %d; continue with offset %d]",
		text[start:end], first, first + lines - 1, total, first + lines, allocator = allocator,
	)
}

// An optional whole number of at least 1.
@(private)
count_argument :: proc(args: json.Object, name: string, default: int) -> (value: int, ok: bool) {
	given, exists := args[name]
	if !exists {
		return default, true
	}
	number, is_number := given.(json.Float)
	if !is_number || number < 1 || number > 1e9 || number != f64(int(number)) {
		return
	}
	return int(number), true
}

@(private)
list_dir :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result {
	path, _, refusal, ok := path_argument(gate, args, allocator)
	if !ok {
		return refusal
	}
	if !os.is_directory(path) {
		return failure(allocator, "not a directory")
	}
	entries, err := os.read_all_directory_by_path(path, context.temp_allocator)
	if err != nil {
		return failure(allocator, "cannot list directory: %s", os.error_string(err))
	}
	if len(entries) == 0 {
		return {output = strings.clone("(empty directory)", allocator)}
	}

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
	b := strings.builder_make(allocator)
	for entry in entries[:min(len(entries), MAX_DIR_ENTRIES)] {
		strings.write_string(&b, entry.name)
		if entry.type == .Directory {
			strings.write_byte(&b, '/')
		}
		strings.write_byte(&b, '\n')
	}
	if len(entries) > MAX_DIR_ENTRIES {
		fmt.sbprintf(&b, "[truncated: first %d of %d entries]\n", MAX_DIR_ENTRIES, len(entries))
	}
	return {output = strings.to_string(b)}
}

@(private)
write_file :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result {
	path, given, refusal, ok := path_argument(gate, args, allocator)
	if !ok {
		return refusal
	}
	content, has_content := textutil.string_field(args, "content")
	if !has_content {
		return failure(allocator, "missing string argument \"content\"")
	}

	info, stat_err := os.stat(path, context.temp_allocator)
	exists := stat_err == nil
	if exists && info.type != .Regular {
		return failure(allocator, "not a regular file")
	}

	before := ""
	if exists {
		data, problem := read_text(path, MAX_EDIT_BYTES)
		if problem != "" && problem != "file is binary" {
			return failure(allocator, "%s", problem)
		}
		before = string(data)
	}
	verb := "Replace" if exists else "Create"
	question := fmt.tprintf("%s %s (%d bytes)?", verb, textutil.printable_line(path, context.temp_allocator), len(content))
	if denied, allowed := approve(gate, "write_file", relative(gate, path), question, allocator, git_danger(gate, path, given)); !allowed {
		return denied
	}
	if problem := replace_file(gate, path, before, content, exists); problem != "" {
		return failure(allocator, "%s", problem)
	}
	return {output = fmt.aprintf("wrote %d bytes", len(content), allocator = allocator)}
}

// `path` is canonical and allowed; `given` is what the model wrote.
@(private)
path_argument :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> (path, given: string, refusal: Result, ok: bool) {
	has_path: bool
	given, has_path = textutil.string_field(args, "path")
	if !has_path {
		return "", "", failure(allocator, "missing string argument \"path\""), false
	}
	resolved, err := permissions.resolve(gate, given, context.temp_allocator)
	if err != .None {
		return "", "", failure(allocator, "%s", permissions.path_error_message(err)), false
	}
	return resolved, given, {}, true
}

// core:os names an open file after what the kernel really opened, so this
// catches a component that became a symlink after the path was resolved.
@(private)
opened_expected :: proc(file: ^os.File, path: string) -> bool {
	return os.name(file) == path
}
