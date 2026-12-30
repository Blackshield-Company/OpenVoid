package session

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import "../provider"
import "../textutil"

MAX_SESSION_BYTES :: 256 * 1024 * 1024

// One transcript, for a list.
Summary :: struct {
	id:        string, // the file name without its extension
	workspace: string,
	name:      string, // given by the user, or ""
	title:     string, // the first prompt, "" if there is none
	updated:   time.Time,
}

@(private)
directory :: proc(home: string) -> string {
	return fmt.tprintf("%s/.local/share/openvoid/sessions", home)
}

// The transcripts of a workspace, or with "" of all, that contain a prompt,
// the one used last first.
list :: proc(home, workspace: string, limit: int, allocator := context.allocator) -> []Summary {
	result := make([dynamic]Summary, allocator)
	entries, err := os.read_all_directory_by_path(directory(home), context.temp_allocator)
	if err != nil {
		return result[:]
	}
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		x, y := time.to_unix_nanoseconds(a.modification_time), time.to_unix_nanoseconds(b.modification_time)
		return x > y || x == y && a.name > b.name
	})
	for entry in entries {
		if len(result) >= limit {
			break
		}
		if entry.type != .Regular || !strings.has_suffix(entry.name, ".jsonl") {
			continue
		}
		summary, ok := summarize(entry.fullpath, allocator)
		if ok && (workspace == "" || belongs(summary, workspace)) && summary.title != "" {
			summary.name = read_name(entry.fullpath, allocator)
			summary.id = strings.clone(strings.trim_suffix(entry.name, ".jsonl"), allocator)
			summary.updated = entry.modification_time
			append(&result, summary)
		}
	}
	return result[:]
}

// Reads the start of a transcript only; some are long. If the first prompt is
// long too, with files in it, it reads more.
@(private)
summarize :: proc(path: string, allocator := context.allocator) -> (summary: Summary, ok: bool) {
	for size := 256 * 1024; size <= MAX_SESSION_BYTES; size *= 8 {
		more: bool
		if summary, ok, more = summarize_start(path, size, allocator); !more {
			break
		}
	}
	return
}

@(private)
summarize_start :: proc(path: string, size: int, allocator: runtime.Allocator) -> (summary: Summary, ok, more: bool) {
	file, err := os.open(path)
	if err != nil {
		return
	}
	defer os.close(file)
	buffer := make([]byte, size)
	defer delete(buffer)
	count, _ := os.read_full(file, buffer)
	text := string(buffer[:count])
	for line in strings.split_lines_iterator(&text) {
		record, valid := textutil.parse_object(line, context.temp_allocator)
		if !valid {
			more = count == size && text == ""
			break
		}
		type, _ := textutil.string_field(record, "type")
		role, _ := textutil.string_field(record, "role")
		if type == "start" && summary.workspace == "" {
			workspace, _ := textutil.string_field(record, "workspace")
			summary.workspace = strings.clone(workspace, allocator)
		} else if type == "message" && role == "user" {
			content, typed := textutil.string_field(record, "typed")
			if !typed {
				content, _ = textutil.string_field(record, "content")
			}
			summary.title = strings.clone(strings.cut(content, 0, 300), allocator)
			return summary, true, false
		}
	}
	return summary, summary.workspace != "", more
}

// The name of a folder can be no valid text; `write_start` could not keep it then.
@(private)
belongs :: proc(summary: Summary, workspace: string) -> bool {
	return summary.workspace == strings.to_valid_utf8(workspace, "\ufffd", context.temp_allocator)
}

// Reads the conversation of a transcript, without the system prompt. `problem`
// is empty on success. In `allocator`, which should be an arena.
read :: proc(home, id, workspace: string, allocator := context.allocator) -> (path: string, whole: bool, messages: []provider.Message, problem: string) {
	for c in id {
		switch c {
		case '0' ..= '9', 'T', 'Z', '.', '-':
		case:
			return "", false, nil, "there is no session with that name or id; see 'openvoid sessions'"
		}
	}
	path = fmt.aprintf("%s/%s.jsonl", directory(home), id, allocator = allocator)
	info, stat_err := os.lstat(path, context.temp_allocator)
	if id == "" || stat_err != nil || info.type != .Regular {
		return "", false, nil, "there is no such session; see 'openvoid sessions'"
	}
	if info.size > MAX_SESSION_BYTES {
		return "", false, nil, "the session is too large"
	}
	data, read_err := os.read_entire_file(path, allocator)
	if read_err != nil {
		return "", false, nil, "cannot read the session"
	}
	summary, _ := summarize(path, context.temp_allocator)
	if !belongs(summary, workspace) {
		return "", false, nil, fmt.aprintf("that session belongs to %s; start OpenVoid there", summary.workspace, allocator = allocator)
	}
	return path, len(data) == 0 || data[len(data) - 1] == '\n', parse_messages(string(data), allocator), ""
}

@(private)
PATIENCE :: 3 * time.Second

// Like `read`, and opens the transcript to go on with it. The session itself is
// in the context's allocator.
resume :: proc(home, id, workspace: string, secrets: []string, allocator := context.allocator) -> (s: Session, messages: []provider.Message, problem: string) {
	path: string
	whole: bool
	path, whole, messages, problem = read(home, id, workspace, allocator)
	if problem != "" {
		return
	}
	file, open_err := os.open(path, {.Write, .Append})
	if open_err != nil {
		return {}, nil, "cannot write to the session"
	}
	if !take(file, 0) {
		if !take(file, PATIENCE) {
			os.close(file)
			return {}, nil, "that session is open in another OpenVoid; close it there, or go on in a copy with --fork"
		}
		// The other one may have written until now.
		if path, whole, messages, problem = read(home, id, workspace, allocator); problem != "" {
			os.close(file)
			return
		}
	}
	if !whole {
		os.write_string(file, "\n") // the last run was cut off within a line
	}
	return {file, strings.clone(path), secrets, context.allocator}, messages, ""
}

// Finds the calls at the end that have lost their results. That only happens if a
// line before the drop is damaged, so that it takes back too much.
@(private)
reopen_calls :: proc(messages: []provider.Message, open_calls: ^[dynamic]string) {
	at := len(messages)
	for at > 0 && messages[at - 1].role == .Tool {
		at -= 1
	}
	if at == 0 || messages[at - 1].role != .Assistant {
		return
	}
	for call in messages[at - 1].tool_calls {
		append(open_calls, call.id)
	}
	for result in messages[at:] {
		if done, found := slice.linear_search(open_calls[:], result.tool_call_id); found {
			ordered_remove(open_calls, done)
		}
	}
}

// Rebuilds a conversation that a server accepts: every tool call gets exactly
// one result, right after it, whatever happened to the file.
parse_messages :: proc(data: string, allocator := context.allocator) -> []provider.Message {
	messages := make([dynamic]provider.Message, allocator)
	open_calls := make([dynamic]string, context.temp_allocator)
	close_calls :: proc(messages: ^[dynamic]provider.Message, open_calls: ^[dynamic]string) {
		for id in open_calls {
			append(messages, provider.Message{role = .Tool, content = "error: the session ended before this was done", tool_call_id = id, failed = true})
		}
		clear(open_calls)
	}

	text := data
	for line in strings.split_lines_iterator(&text) {
		record, valid := textutil.parse_object(line, allocator)
		if !valid {
			continue
		}
		content, _ := textutil.string_field(record, "content")
		type, _ := textutil.string_field(record, "type")
		if type == "restart" {
			clear(&messages)
			clear(&open_calls)
			if content != "" {
				append(&messages, provider.Message{role = .User, content = content})
			}
			continue
		}
		if type == "drop" {
			close_calls(&messages, &open_calls)
			count, _ := record["count"].(json.Float)
			resize(&messages, len(messages) - int(clamp(count, 0, f64(len(messages)))))
			reopen_calls(messages[:], &open_calls)
			continue
		}
		if type == "image" && len(messages) > 0 {
			last := &messages[len(messages) - 1]
			media, _ := textutil.string_field(record, "media")
			image_data, has_data := textutil.string_field(record, "data")
			width, _ := record["width"].(json.Float)
			height, _ := record["height"].(json.Float)
			if has_data && last.role != .Assistant {
				images := make([]provider.Image, len(last.images) + 1, allocator)
				copy(images, last.images)
				images[len(last.images)] = {media, image_data, int(width), int(height)}
				last.images = images
			}
			continue
		}
		if type == "no_images" {
			count, _ := record["count"].(json.Float)
			for &message in messages[len(messages) - int(clamp(count, 0, f64(len(messages)))):] {
				provider.remove_images(&message, allocator)
			}
			continue
		}
		if type != "message" {
			continue
		}
		role, _ := textutil.string_field(record, "role")
		switch role {
		case "user":
			close_calls(&messages, &open_calls)
			typed, _ := textutil.string_field(record, "typed")
			automatic, _ := record["automatic"].(json.Boolean)
			append(&messages, provider.Message{role = .User, content = content, typed = typed, automatic = automatic})

		case "assistant":
			close_calls(&messages, &open_calls)
			values, _ := record["tool_calls"].(json.Array)
			calls := make([dynamic]provider.Tool_Call, allocator)
			for value in values {
				call, _ := value.(json.Object)
				id, has_id := textutil.string_field(call, "id")
				name, has_name := textutil.string_field(call, "name")
				arguments, _ := textutil.string_field(call, "arguments")
				if _, is_object := textutil.parse_object(arguments, context.temp_allocator); !is_object {
					arguments = "{}"
				}
				if has_id && has_name {
					append(&calls, provider.Tool_Call{id, name, arguments})
					append(&open_calls, id)
				}
			}
			append(&messages, provider.Message{role = .Assistant, content = content, tool_calls = calls[:]})

		case "tool":
			id, _ := textutil.string_field(record, "tool_call_id")
			status, _ := textutil.string_field(record, "status")
			at, expected := slice.linear_search(open_calls[:], id)
			if expected {
				ordered_remove(&open_calls, at)
				append(&messages, provider.Message{role = .Tool, content = content, tool_call_id = id, failed = status == "error"})
			}
		}
	}
	close_calls(&messages, &open_calls)
	return messages[:]
}
