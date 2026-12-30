package tests

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "../src/credentials"
import "../src/textutil"

// Runs the built program with a clean environment.
run_program :: proc(t: ^testing.T, home, workspace: string, environment, arguments: []string) -> (code: int, stdout, stderr: string) {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, os.get_env("OPENVOID_BIN", context.temp_allocator))
	append(&command, ..arguments)
	env := make([dynamic]string, context.temp_allocator)
	append(&env, fmt.tprintf("HOME=%s", home), "PATH=/usr/bin:/bin")
	append(&env, ..environment)
	append(&env, "OPENVOID_MODEL=fake-model") // or it asks the server; the first one counts

	state, out, errors, err := os.process_exec({working_dir = workspace, command = command[:], env = env[:]}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	return state.exit_code, string(out), string(errors)
}

transcript :: proc(t: ^testing.T, home: string) -> string {
	dir := join(home, ".local/share/openvoid/sessions")
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	if !testing.expect_value(t, len(entries), 1) {
		return ""
	}
	return get(entries[0].fullpath)
}

// One command that tries to get at the key in every way but encoding it.
LEAK :: `env; cat .config/openvoid/credentials.json; echo ran`

@(test)
program_keeps_the_anthropic_key_to_itself :: proc(t: ^testing.T) {
	STORED :: "sk-ant-stored-fake-key"
	home := make_dir(t)
	testing.expect_value(t, credentials.store(home, STORED), nil)

	call :: proc(index: int, name, input: string) -> string {
		quoted, _ := strings.replace_all(input, `"`, `\"`, context.temp_allocator)
		return fmt.tprintf(
			`{{"type":"content_block_start","index":%d,"content_block":{{"type":"tool_use","id":"toolu_%d","name":"%s","input":{{}}}}}}` + "\n\n" +
			`data: {{"type":"content_block_delta","index":%d,"delta":{{"type":"input_json_delta","partial_json":"%s"}}}}` + "\n\n" +
			`data: {{"type":"content_block_stop","index":%d}}`,
			index, index, name, index, quoted, index,
		)
	}
	replies := []string {
		error_reply(529, OVERLOADED, "retry-after: 1\r\n"),
		event_stream(
			START,
			call(0, "run_command", `{"command":"` + LEAK + `"}`),
			call(1, "read_file", `{"path":".config/openvoid/credentials.json"}`),
			stop_with("tool_use"),
			STOP,
		),
		event_stream(..text_reply("all done")),
	}
	server: Fake_Server
	server_start(t, &server, replies)
	code, stdout, stderr := run_program(t, home, home,
		{"ANTHROPIC_API_KEY=" + FAKE_KEY, "OPENVOID_PROVIDER=anthropic", "OPENVOID_BASE_URL=http://127.0.0.1:1/v1"},
		{"--anthropic-base-url", server.url, "--trust", "--yes", "run", "go"},
	)
	requests := server_stop(&server)
	session := transcript(t, home)

	testing.expect_value(t, code, 0)
	testing.expect_value(t, stdout, "all done\n")
	testing.expect(t, strings.contains(stderr, "retry 1 of 4 in 1.0 s"), stderr)
	testing.expect(t, strings.contains(stderr, "[tokens] input 123 (100 from cache, 20 written to cache), output 42"), stderr)
	testing.expect(t, strings.contains(session, `ran\n`), session)
	testing.expect(t, strings.contains(session, "this path holds credentials"), session)
	testing.expect(t, strings.contains(session, "credentials.json: No such file"), "the sandbox did not hide the key")
	testing.expect(t, !strings.contains(session, "ANTHROPIC_API_KEY"), "the command saw the variable")

	if !testing.expect_value(t, len(requests), 3) {
		return
	}
	last := request_body(requests[2])
	testing.expect(t, strings.contains(last, `"content":[{"type":"tool_result","tool_use_id":"toolu_0"`), last)
	testing.expect(t, strings.contains(last, `},{"type":"tool_result","tool_use_id":"toolu_1"`), last)
	testing.expect(t, strings.contains(last, `"is_error":true`), last)
	for request in requests {
		testing.expect_value(t, header_value(request, "x-api-key"), FAKE_KEY)
	}
	for key in ([]string{FAKE_KEY, STORED}) {
		for text in ([]string{stdout, stderr, session, last}) {
			testing.expect(t, !strings.contains(text, key), "a key leaked")
		}
	}
}

@(test)
program_never_gives_the_key_to_the_other_provider :: proc(t: ^testing.T) {
	home := make_dir(t)
	testing.expect_value(t, credentials.store(home, FAKE_KEY), nil)
	server: Fake_Server
	server_start(t, &server, {
		event_stream(
			`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"run_command","arguments":"{\"command\":\"` + LEAK + `\"}"}}]},"finish_reason":"tool_calls"}]}`,
			"[DONE]",
		),
		event_stream(`{"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}`, "[DONE]"),
	})
	code, stdout, stderr := run_program(t, home, home,
		{"ANTHROPIC_API_KEY=" + FAKE_KEY},
		{"--base-url", fmt.tprintf("%s/v1", server.url), "--trust", "--no-sandbox", "--yes", "run", "go"},
	)
	requests := server_stop(&server)
	session := transcript(t, home)

	testing.expect_value(t, code, 0)
	testing.expect_value(t, len(requests), 2)
	testing.expect(t, strings.contains(session, "[redacted]"), session)
	for text in requests {
		testing.expect(t, !strings.contains(text, FAKE_KEY), "the key was sent to the other provider")
	}
	for text in ([]string{stdout, stderr, session}) {
		testing.expect(t, !strings.contains(text, FAKE_KEY), "the key leaked")
	}
}

// Closing the terminal must not leave a server behind, not even without a sandbox.
@(test)
program_takes_its_commands_along :: proc(t: ^testing.T) {
	for signal in ([]string{"TERM", "HUP"}) {
		home := make_dir(t)
		server: Fake_Server
		server_start(t, &server, {event_stream(
			fmt.tprintf(`{{"choices":[{{"delta":{{"tool_calls":[{{"index":0,"id":"a","function":{{"name":"run_command","arguments":"{{\"command\":\"echo $$ > shell; kill -%s $PPID; sleep 20; true\"}}"}}}}]}},"finish_reason":"tool_calls"}}]}}`, signal),
			"[DONE]",
		)})
		code, _, stderr := run_program(t, home, home, {}, {"--base-url", fmt.tprintf("%s/v1", server.url), "--trust", "--no-sandbox", "--yes", "run", "go"})
		server_stop(&server)
		testing.expect(t, code != 0, stderr)

		shell, _ := strconv.parse_int(strings.trim_space(get(join(home, "shell"))), 10)
		if !testing.expect(t, shell > 1, stderr) {
			return
		}
		gone := false
		for _ in 0 ..< 40 {
			if gone = posix.kill(posix.pid_t(shell), .NONE) != .OK; gone {
				break
			}
			time.sleep(50 * time.Millisecond)
		}
		testing.expect(t, gone, "the command goes on")
	}
}

@(test)
program_auth_commands :: proc(t: ^testing.T) {
	home := make_dir(t)
	code, _, stderr := run_program(t, home, home, {}, {"--provider", "anthropic", "--trust", "run", "go"})
	testing.expect_value(t, code, 2)
	testing.expect(t, strings.contains(stderr, "auth login anthropic"), stderr)

	code, _, stderr = run_program(t, home, home, {}, {"auth", "login", "anthropic"})
	testing.expect_value(t, code, 2)
	testing.expect(t, strings.contains(stderr, "needs a terminal"), stderr)

	testing.expect_value(t, credentials.store(home, FAKE_KEY), nil)
	code, _, stderr = run_program(t, home, home, {}, {"auth", "logout", "anthropic"})
	testing.expect_value(t, code, 0)
	testing.expect(t, !os.exists(credentials.path(home, context.temp_allocator)))
	code, _, stderr = run_program(t, home, home, {}, {"auth", "logout", "anthropic"})
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.contains(stderr, "No key was stored"), stderr)
}

@(test)
run_prints_json :: proc(t: ^testing.T) {
	home, project := make_project(t)
	READ :: `{"choices":[{"delta":{"content":"look\u00e9","tool_calls":[{"index":0,"id":"c1","function":{"name":"list_dir","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}`
	COUNT :: `{"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":2}}`
	server: Fake_Server
	reply := event_stream(OK_REPLY, COUNT, "[DONE]")
	server_start(t, &server, {event_stream(READ, COUNT, "[DONE]"), reply, reply, "HTTP/1.1 400 Bad\r\nConnection: close\r\n\r\nno"})
	url := fmt.tprintf("%s/v1", server.url)

	code, stdout, stderr := run_program(t, home, project, {}, {"--trust", "--base-url", url, "--output", "stream-json", "run", "go"})
	testing.expect(t, code == 0 && stderr == "", stderr)
	types := make([dynamic]string, context.temp_allocator)
	last: json.Object
	for line in strings.split_lines(strings.trim_space(stdout), context.temp_allocator) {
		event, ok := textutil.parse_object(line, context.temp_allocator)
		testing.expect(t, ok, line)
		type, _ := textutil.string_field(event, "type")
		append(&types, type)
		last = event
	}
	testing.expect_value(t, strings.join(types[:], " ", context.temp_allocator), "start text usage tool_call tool_result text usage result")
	testing.expect(t, last["ok"].(json.Boolean) && last["text"].(json.String) == "fine" && last["requests"].(json.Float) == 2)
	usage, _ := last["usage"].(json.Object)
	testing.expect_value(t, usage["input"].(json.Float), 20)

	code, stdout, _ = run_program(t, home, project, {}, {"--trust", "--base-url", url, "--output=json", "run", "go"})
	testing.expect(t, code == 0 && strings.count(stdout, "\n") == 1 && strings.contains(stdout, `"text":"fine"`), stdout)
	code, stdout, _ = run_program(t, home, project, {}, {"--trust", "--base-url", url, "--output=json", "run", "go"})
	testing.expect(t, code == 1 && strings.contains(stdout, `"ok":false,"exit_code":1`) && strings.contains(stdout, "HTTP 400"), stdout)
	server_stop(&server)

	code, _, stderr = run_program(t, home, project, {}, {"--output", "json"})
	testing.expect(t, code == 2 && strings.contains(stderr, "openvoid run"), stderr)
}

@(test)
program_starts_without_a_model_in_the_settings :: proc(t: ^testing.T) {
	list :: proc(body: string) -> string {
		return fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(body), body)
	}
	answer := event_stream(`{"choices":[{"delta":{"content":"hello"},"finish_reason":"stop"}]}`, "[DONE]")
	Case :: struct {
		models, model, notice: string,
	}
	for c in ([]Case{
		{list(`{"data":[{"id":"first/one"},{"id":"second"}]}`), "first/one", "the first of 2 models"},
		{list(`{"data":[{"id":"bad\u001b[31m"},{"id":"good"}]}`), "good", ""},
		{error_reply(404, "no list"), "default", ""},
	}) {
		server: Fake_Server
		server_start(t, &server, {c.models, answer})
		home, project := make_dir(t), make_dir(t)
		url := fmt.tprintf("OPENVOID_BASE_URL=%s", server.url)
		code, stdout, stderr := run_program(t, home, project, {"OPENVOID_MODEL=", url}, {"run", "--trust", "--no-sandbox", "hi"})
		requests := server_stop(&server)
		testing.expect_value(t, code, 0)
		testing.expect(t, strings.contains(stdout, "hello"), stdout)
		testing.expect(t, strings.contains(stderr, c.notice), stderr)
		if testing.expect_value(t, len(requests), 2) {
			testing.expect(t, strings.contains(requests[1], fmt.tprintf(`"model":"%s"`, c.model)), requests[1])
		}
	}

	// Nothing answers: say what to do.
	code, _, stderr := run_program(t, make_dir(t), make_dir(t), {"OPENVOID_MODEL=", "OPENVOID_BASE_URL=http://127.0.0.1:1/v1"}, {"run", "--trust", "--no-sandbox", "hi"})
	testing.expect_value(t, code, 1)
	testing.expect(t, strings.contains(stderr, "OpenVoid needs a model"), stderr)
}
