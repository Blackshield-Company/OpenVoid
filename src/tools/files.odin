package tools

import "base:runtime"
import "core:bytes"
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
	// Checked before opening: opening a named pipe would block.
	info, stat_err := os.stat(path, context.temp_allocator)
	if stat_err != nil {
		return failure(allocator, "cannot read file: %s", os.error_string(stat_err))
	}
	if info.type != .Regular {
		return failure(allocator, "not a regular file")
	}
	if permissions.is_env_file(path) || permissions.is_env_file(given) {
		question := fmt.tprintf("Read %s and send it to the model?", textutil.printable_line(path, context.temp_allocator))
		if denied, allowed := approve(gate, question, allocator, danger = ".env files often hold secrets"); !allowed {
			return denied
		}
	}

	file, open_err := os.open(path)
	if open_err != nil {
		return failure(allocator, "cannot read file: %s", os.error_string(open_err))
	}
	defer os.close(file)
	if !opened_expected(file, path) {
		return failure(allocator, "path changed while it was being opened")
	}

	buffer := make([]byte, MAX_READ_BYTES + 1, context.temp_allocator)
	count, read_err := os.read_full(file, buffer)
	if read_err != nil && read_err != .EOF && read_err != .Unexpected_EOF {
		return failure(allocator, "cannot read file: %s", os.error_string(read_err))
	}
	truncated := count > MAX_READ_BYTES
	data := buffer[:min(count, MAX_READ_BYTES)]
	if bytes.index_byte(data, 0) >= 0 {
		return failure(allocator, "file is binary")
	}
	if truncated {
		return {output = fmt.aprintf("%s\n[truncated: first %d of %d bytes]", string(data), len(data), info.size, allocator = allocator)}
	}
	return {output = strings.clone(string(data), allocator)}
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

	verb := "Replace" if exists else "Create"
	question := fmt.tprintf("%s %s (%d bytes)?", verb, textutil.printable_line(path, context.temp_allocator), len(content))
	danger := ""
	if permissions.is_in_git_directory(path) || permissions.is_in_git_directory(given) {
		danger = "files in .git can make git run programs"
	}
	if denied, allowed := approve(gate, question, allocator, danger); !allowed {
		return denied
	}

	if mkdir_err := os.mkdir_all(os.dir(path)); mkdir_err != nil && mkdir_err != .Exist {
		return failure(allocator, "cannot create directory: %s", os.error_string(mkdir_err))
	}
	// Truncate only after checking what was opened.
	file, open_err := os.open(path, {.Write, .Create}, os.perm(0o666))
	if open_err != nil {
		return failure(allocator, "cannot write file: %s", os.error_string(open_err))
	}
	defer os.close(file)
	if !opened_expected(file, path) {
		return failure(allocator, "path changed while it was being opened")
	}
	if err := os.truncate(file, 0); err != nil {
		return failure(allocator, "cannot write file: %s", os.error_string(err))
	}
	if _, err := os.write_string(file, content); err != nil {
		return failure(allocator, "cannot write file: %s", os.error_string(err))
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
