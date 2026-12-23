package session

import "core:fmt"
import "core:os"
import "core:strings"

import "../textutil"

MAX_NAME_BYTES :: 100

// A name lives in its own small file, because the transcript only grows at the
// end and a list reads only its start.
@(private)
name_path :: proc(transcript: string) -> string {
	return fmt.tprintf("%s.name", strings.trim_suffix(transcript, ".jsonl"))
}

set_name :: proc(s: ^Session, name: string) -> (problem: string) {
	name := name
	name = clean(s, textutil.printable_line(name, context.temp_allocator))
	if name == "" || len(name) > MAX_NAME_BYTES {
		return "a name has 1 to 100 bytes"
	}
	file, err := os.open(name_path(s.path), {.Write, .Create, .Trunc}, os.perm(0o600))
	if err == nil {
		_, err = os.write_string(file, name)
		os.close(file)
	}
	return "" if err == nil else fmt.tprintf("cannot store the name: %s", os.error_string(err))
}

@(private)
read_name :: proc(transcript: string, allocator := context.allocator) -> string {
	path := name_path(transcript)
	info, stat_err := os.lstat(path, context.temp_allocator)
	if stat_err != nil || info.type != .Regular || info.size > MAX_NAME_BYTES {
		return ""
	}
	data, err := os.read_entire_file(path, allocator)
	return string(data) if err == nil else ""
}

// The id that a text means: a name of a session of this workspace, the newest
// first, or else the text itself.
find :: proc(home, workspace, text: string) -> string {
	for each in list(home, workspace, max(int), context.temp_allocator) {
		if each.id == text {
			return text
		}
		if each.name == text {
			return each.id
		}
	}
	return text
}
