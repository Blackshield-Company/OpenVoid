// Runs `openvoid stdio` for a program that has the conversation: the gateway
// for chats, and the servers for editors and apps.
package client

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sys/posix"

import "../textutil"

// One thread listens; `input` is written and closed by others, who must not do
// so at the same time.
Client :: struct {
	process: os.Process,
	input:   ^os.File, // nil: closed
	output:  ^os.File,
}

// What the process understands, see docs/scripts.md.
Line :: struct {
	type:    string,
	text:    string `json:"text,omitempty"`,
	ctx:     string `json:"context,omitempty"`,
	images:  []string `json:"images,omitempty"`,
	servers: json.Object `json:"servers,omitempty"`,
	history: bool `json:"history,omitempty"`,
}

// A process that has ended must not end this one. A handler instead of
// SIG_IGN, which the processes would inherit.
ignore_broken_pipes :: proc() {
	action: posix.sigaction_t
	action.sa_handler = proc "c" (_: posix.Signal) {}
	posix.sigaction(.SIGPIPE, &action, nil)
}

start :: proc(command: []string, folder: string) -> (c: Client, err: os.Error) {
	child_input, input := os.pipe() or_return
	defer os.close(child_input)
	output, child_output, output_err := os.pipe()
	if output_err != nil {
		os.close(input)
		return {}, output_err
	}
	defer os.close(child_output)
	process, start_err := os.process_start({command = command, working_dir = folder, stdin = child_input, stdout = child_output, stderr = os.stderr})
	if start_err != nil {
		os.close(input)
		os.close(output)
		return {}, start_err
	}
	return {process, input, output}, nil
}

send :: proc(c: ^Client, line: Line) -> bool {
	if c == nil || c.input == nil {
		return false
	}
	line := line
	line.text = strings.to_valid_utf8(line.text, "\ufffd", context.temp_allocator)
	line.ctx = strings.to_valid_utf8(line.ctx, "\ufffd", context.temp_allocator)
	textutil.whole_numbers(line.servers)
	data, err := json.marshal(line, allocator = context.temp_allocator)
	if err != nil {
		return false
	}
	_, write_err := os.write_string(c.input, strings.concatenate({string(data), "\n"}, context.temp_allocator))
	return write_err == nil
}

// The process stops its work and ends when its input does.
finish :: proc(c: ^Client) {
	if c != nil && c.input != nil {
		send(c, {type = "stop"})
		os.close(c.input)
		c.input = nil
	}
}

// Gives each line of the process to `hear`, until it ends. Frees the temp
// allocator after each.
listen :: proc(c: ^Client, data: rawptr, hear: proc(data: rawptr, event: json.Object)) {
	line: [dynamic]byte
	defer delete(line)
	block: [16 * 1024]byte
	for {
		count, err := os.read(c.output, block[:])
		if err != nil || count <= 0 {
			break
		}
		for char in block[:count] {
			if char != '\n' {
				append(&line, char)
				continue
			}
			if event, ok := textutil.parse_object(string(line[:]), context.temp_allocator); ok {
				hear(data, event)
			}
			clear(&line)
			free_all(context.temp_allocator)
		}
	}
	os.close(c.output)
	_, _ = os.process_wait(c.process)
}
