package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Another program has the conversation: each step waits for a text in the
// output and then sends a line.
drive :: proc(t: ^testing.T, home, project: string, arguments: []string, steps: []Step) -> (code: int, output: string) {
	input_read, input, _ := os.pipe()
	result, output_write, _ := os.pipe()
	command := make([dynamic]string, context.temp_allocator)
	append(&command, os.get_env("OPENVOID_BIN", context.temp_allocator))
	append(&command, ..arguments)
	append(&command, "stdio")
	process, err := os.process_start({
		working_dir = project, command = command[:], env = {fmt.tprintf("HOME=%s", home), "PATH=/usr/bin:/bin", "OPENVOID_MODEL=fake-model"},
		stdin = input_read, stdout = output_write,
	})
	os.close(input_read)
	os.close(output_write)
	testing.expect(t, err == nil)
	defer os.close(result)

	b := strings.builder_make(context.temp_allocator)
	seen, step := 0, 0
	closed := false
	for {
		for step < len(steps) {
			at := strings.index(strings.to_string(b)[seen:], steps[step].wait_for)
			if at < 0 {
				break
			}
			seen += at + len(steps[step].wait_for)
			os.write_string(input, fmt.tprintf("%s\n", steps[step].type))
			step += 1
		}
		if step == len(steps) && !closed {
			os.close(input)
			closed = true
		}
		block: [4096]byte
		count, read_err := os.read(result, block[:])
		if read_err != nil || count <= 0 {
			break
		}
		strings.write_bytes(&b, block[:count])
	}
	if !closed {
		os.close(input)
	}
	testing.expect_value(t, step, len(steps))
	state, wait_err := os.process_wait(process, 10 * time.Second)
	testing.expect(t, wait_err == nil)
	return state.exit_code, strings.to_string(b)
}

@(test)
auto_can_be_switched_in_a_session :: proc(t: ^testing.T) {
	home, project := make_project(t)
	server: Fake_Server
	server_start(t, &server, {
		command_reply("touch first"), event_stream(OK_REPLY, "[DONE]"),
		command_reply("touch second"), event_stream(OK_REPLY, "[DONE]"),
	})
	code, output := drive(t, home, project, {"--trust", "--no-sandbox", "--base-url", fmt.tprintf("%s/v1", server.url)}, {
		{`"type":"state"`, `{"type":"mode","text":"auto"}`},
		{`"mode":"auto"`, `{"type":"prompt","text":"go"}`},
		{`"type":"result"`, `{"type":"prompt","text":"/auto"}`},
		{`Auto mode is off`, `{"type":"prompt","text":"go"}`},
		{`"type":"question"`, `{"type":"answer","text":"n"}`},
		{`"type":"result"`, ``},
	})
	server_stop(&server)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, strings.count(output, `"type":"question"`), 1)
	testing.expect(t, os.exists(join(project, "first")) && !os.exists(join(project, "second")), output)
}

@(test)
stdio_serves_another_program :: proc(t: ^testing.T) {
	home, project := make_project(t)
	server: Fake_Server
	server_start(t, &server, {
		command_reply("touch first"), event_stream(OK_REPLY, "[DONE]"),
		command_reply("touch second"), event_stream(OK_REPLY, "[DONE]"),
		event_stream(OK_REPLY, "[DONE]"),
	})
	code, output := drive(t, home, project, {"--trust", "--no-sandbox", "--base-url", fmt.tprintf("%s/v1", server.url)}, {
		{`"type":"start"`, `nonsense`},
		{`"type":"error"`, `{"type":"answer","text":"y"}`}, // before any question
		{"", `{"type":"prompt","text":"go"}`},
		{`"type":"question"`, `{"type":"answer","text":"n"}`},
		{`"type":"result"`, `{"type":"prompt","text":"go"}`},
		{`"type":"question"`, `{"type":"answer","text":"y"}`},
		{`"type":"result"`, `{"type":"prompt","text":"/copy"}`},
		{`only in a terminal`, `{"type":"prompt","text":"/plan"}`},
		{`"type":"result"`, `{"type":"prompt","images":["R0lGODlhAQABAAAAACw=", "nothing"]}`},
		{`"type":"result"`, ``},
		{`"text":"fine","session"`, ``},
	})
	requests := server_stop(&server)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, len(requests), 5)
	testing.expect(t, !os.exists(join(project, "first")) && os.exists(join(project, "second")), output)
	testing.expect_value(t, strings.count(output, `"type":"result"`), 5)
	testing.expect(t, strings.contains(output, "a picture was left out") && strings.contains(output, "Plan mode is on"), output)
	testing.expect(t, len(requests) == 5 && strings.contains(requests[4], "data:image/gif;base64,R0lGODlh"))
	for line in strings.split_lines(strings.trim_space(output), context.temp_allocator) {
		testing.expect(t, strings.has_prefix(line, `{"type":`), line)
	}
}
