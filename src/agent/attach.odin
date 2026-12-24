package agent

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

import "../permissions"
import "../provider"
import "../tools"

MAX_ATTACHMENTS :: 20
// Starts the part of a prompt that `attach` adds.
ATTACHED :: "\n\nAttached by the user:\n"

// Adds the files and folders that the prompt names as @path. What is no path in
// the workspace stays plain text. Reads through the tools, so their rules for
// credentials and .env files hold here too. If the user `typed` the prompt, it
// may also name pictures elsewhere.
attach :: proc(gate: ^permissions.Gate, prompt: string, allocator := context.allocator, typed := false) -> (text: string, images: []provider.Image) {
	pictures := make([dynamic]provider.Image, allocator)
	b := strings.builder_make(allocator)
	strings.write_string(&b, prompt)
	seen := make([dynamic]string, context.temp_allocator)
	rest := prompt
	words: for word in strings.fields_iterator(&rest) {
		// Prompts from a pipe need not be valid text; JSON must be.
		if len(word) < 2 || !utf8.valid_string(word) || word[0] != '@' || len(seen) == MAX_ATTACHMENTS {
			continue
		}
		path := word[1:]
		full, err := permissions.resolve(gate, path, context.temp_allocator)
		if err != .None || !os.exists(full) {
			path = strings.trim_right(path, ".,;:!?)\"'")
			full, err = permissions.resolve(gate, path, context.temp_allocator)
			if err != .None || !os.exists(full) {
				if !typed {
					continue
				}
				result, found := tools.outside_image(gate, word[1:], allocator)
				path = word[1:] if found else path
				if !found {
					result, found = tools.outside_image(gate, path, allocator)
				}
				if found {
					append(&seen, path)
					write_attachment(&b, len(seen) == 1, path, result)
					append(&pictures, ..result.images)
				}
				continue
			}
		}
		for other in seen {
			if other == full {
				continue words
			}
		}
		append(&seen, full)
		tool := "list_dir" if permissions.is_directory(full) else "read_file"
		arguments, _ := json.marshal(struct{path: string}{path}, allocator = context.temp_allocator)
		result := tools.execute(gate, tool, string(arguments), allocator)
		write_attachment(&b, len(seen) == 1, path, result)
		append(&pictures, ..result.images)
	}
	return strings.to_string(b), pictures[:]
}

@(private)
write_attachment :: proc(b: ^strings.Builder, first: bool, path: string, result: tools.Result) {
	if first {
		strings.write_string(b, ATTACHED)
	}
	fmt.sbprintf(b, "\n=== %s%s ===\n%s\n", path, " (not readable)" if result.failed else "", result.output)
}

// What the user typed, without the attachments.
typed_part :: proc(message: provider.Message) -> string {
	if message.typed != "" {
		return message.typed
	}
	at := strings.index(message.content, ATTACHED)
	return message.content if at < 0 else message.content[:at]
}

// Completes the path at the end of "text @some/pa" as far as it is clear.
complete_path :: proc(gate: ^permissions.Gate, text: string, allocator: runtime.Allocator) -> (completed: string, count: int) {
	at := strings.last_index_any(text, " \n\t") + 1
	if at >= len(text) || text[at] != '@' {
		return text, 0
	}
	typed := text[at + 1:]
	cut := strings.last_index_byte(typed, '/') + 1
	folder, start := typed[:cut], typed[cut:]
	path, err := permissions.resolve(gate, folder if folder != "" else ".", context.temp_allocator)
	if err != .None {
		return text, 0
	}
	entries, read_err := os.read_all_directory_by_path(path, context.temp_allocator)
	if read_err != nil {
		return text, 0
	}
	found := ""
	for entry in entries {
		name := entry.name
		if entry.type == .Directory {
			name = strings.concatenate({name, "/"}, context.temp_allocator)
		}
		if !strings.has_prefix(name, start) || name[0] == '.' && start == "" {
			continue
		}
		found = name if count == 0 else strings.common_prefix(found, name)
		count += 1
	}
	if count == 0 {
		return text, 0
	}
	return strings.concatenate({text[:at + 1], folder, found}, allocator), count
}
