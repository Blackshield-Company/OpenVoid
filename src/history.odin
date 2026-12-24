package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

import "textutil"
import "userfile"

// One earlier prompt. The file has one of these per line.
Past_Prompt :: struct {
	folder: string,
	text:   string,
}

KEPT_PROMPTS     :: 1000
MAX_PAST_PROMPT  :: 16 * 1024
MAX_HISTORY_FILE :: 32 * 1024 * 1024

@(private = "file")
history_path :: proc(home: string) -> string {
	return fmt.tprintf("%s/.local/share/openvoid/history.jsonl", home)
}

// Oldest first. A long file is shortened.
history_load :: proc(home: string, allocator := context.allocator) -> []Past_Prompt {
	list := make([dynamic]Past_Prompt, allocator)
	path := history_path(home)
	info, err := os.lstat(path, context.temp_allocator)
	if err != nil || info.type != .Regular || info.size > MAX_HISTORY_FILE {
		return nil
	}
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {
		return nil
	}
	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		entry: Past_Prompt
		// A line can be cut off, or be by a newer version.
		if json.unmarshal(transmute([]byte)line, &entry, allocator = context.temp_allocator) == nil && entry.text != "" {
			append(&list, entry)
		}
	}
	if len(list) > 2 * KEPT_PROMPTS {
		remove_range(&list, 0, len(list) - KEPT_PROMPTS)
		b := strings.builder_make(context.temp_allocator)
		for entry in list {
			line, _ := json.marshal(entry, allocator = context.temp_allocator)
			strings.write_bytes(&b, line)
			strings.write_byte(&b, '\n')
		}
		userfile.store(path, transmute([]byte)strings.to_string(b))
	}
	for &entry in list {
		entry = {strings.clone(entry.folder, allocator), strings.clone(entry.text, allocator)}
	}
	return list[:]
}

// Adds a prompt. Several OpenVoids may do that at the same time.
history_add :: proc(home, folder, text: string, secrets: []string) {
	if len(text) > MAX_PAST_PROMPT {
		return
	}
	path := history_path(home)
	line, err := json.marshal(Past_Prompt{folder, textutil.redact(text, secrets, context.temp_allocator)}, allocator = context.temp_allocator)
	if err != nil {
		return
	}
	os.mkdir_all(os.dir(path), os.perm(userfile.DIRECTORY_MODE))
	file, open_err := os.open(path, {.Write, .Create, .Append}, os.perm(userfile.FILE_MODE))
	if open_err != nil {
		return
	}
	defer os.close(file)
	os.fchange_mode(file, os.perm(userfile.FILE_MODE))
	os.write_string(file, strings.concatenate({string(line), "\n"}, context.temp_allocator))
}
