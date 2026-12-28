package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

import "../src/interrupt"
import "../src/mcp"
import "../src/permissions"
import "../src/tools"

Web_Server :: struct {
	process: os.Process,
	output:  ^os.File,
	url:     string,
}

web_server_start :: proc(t: ^testing.T, token: string, script := "mcp_http_server.py") -> (s: Web_Server) {
	read, write, _ := os.pipe()
	process, err := os.process_start({command = {"/usr/bin/python3", "-I", strings.concatenate({#directory, script}, context.temp_allocator), token}, stdout = write})
	os.close(write)
	if err != nil {
		testing.fail_now(t, "cannot start the server")
	}
	line := make([dynamic]byte, context.temp_allocator)
	for len(line) == 0 || line[len(line) - 1] != '\n' {
		one: [1]byte
		if count, _ := os.read(read, one[:]); count != 1 {
			testing.fail_now(t, "the server ended")
		}
		append(&line, one[0])
	}
	return {process, read, fmt.tprintf("http://127.0.0.1:%s/mcp", strings.trim_space(string(line[:])))}
}

// Returns the requests it got, one per line.
web_server_stop :: proc(s: ^Web_Server) -> string {
	_ = os.process_kill(s.process)
	_, _ = os.process_wait(s.process)
	data, _ := os.read_entire_file(s.output, context.temp_allocator)
	os.close(s.output)
	return string(data)
}

@(private = "file")
collect :: proc(data: rawptr, message: string) {
	strings.write_string((^strings.Builder)(data), message)
	strings.write_byte((^strings.Builder)(data), '\n')
}

@(private = "file")
call :: proc(hub: ^mcp.Hub, name: string) -> tools.Result {
	return mcp.call(hub, strings.concatenate({"mcp__web__", name}, context.temp_allocator), "{}", context.temp_allocator)
}

@(test)
mcp_servers_behind_a_url :: proc(t: ^testing.T) {
	server := web_server_start(t, "tok-abcdefgh")
	gate := permissions.Gate{root = make_dir(t), assume_yes = true}
	warnings := strings.builder_make(context.temp_allocator)
	hub: mcp.Hub
	mcp.start(&hub, {
		{name = "bad", url = server.url, headers = {"Authorization: Bearer wrong"}},
		{name = "gone", url = "http://127.0.0.1:1/mcp"},
		{name = "web", url = server.url, headers = {"Authorization: Bearer tok-abcdefgh"}},
	}, &gate, collect, &warnings, context.temp_allocator)
	said := strings.to_string(warnings)
	testing.expect(t, strings.contains(said, "server bad is not available: the MCP server refused the access (status 401)"), said)
	testing.expect(t, strings.contains(said, "server gone is not available: cannot reach the MCP server: "), said)
	testing.expect_value(t, len(hub.tools), 8)

	testing.expect_value(t, call(&hub, "plain").output, "plain answer")
	start := time.tick_now()
	testing.expect_value(t, call(&hub, "stream").output, "streamed")
	testing.expect(t, time.tick_since(start) < 5 * time.Second, "waited for the end of the stream")
	testing.expect_value(t, call(&hub, "forget").output, "new session")
	testing.expect_value(t, call(&hub, "plain").output, "plain answer")
	testing.expect_value(t, call(&hub, "refuse").output, "the MCP server reports: not like this")
	broken := call(&hub, "broken")
	testing.expect(t, broken.failed && strings.has_prefix(broken.output, "the MCP server answered with status 500: it "), broken.output)
	testing.expect(t, !strings.contains(broken.output, "\x1b") && !strings.contains(broken.output, "more"), broken.output)

	if testing.expect_value(t, len(hub.prompts), 2) {
		testing.expect_value(t, mcp.usage(&hub.prompts[0]), "/web:review <file> [style]")
	}
	text, problem, ok := mcp.expand(&hub, "/web:review a\"b.odin very  strict", context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, text, `Review {"file": "a\"b.odin", "style": "very  strict"}` + "\n\n(An example of your answer:) Fine.")
	_, problem, ok = mcp.expand(&hub, "/web:review", context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, problem, "Usage: /web:review <file> [style]")
	_, problem, _ = mcp.expand(&hub, "/web:empty", context.temp_allocator)
	testing.expect_value(t, problem, "the MCP server sent an empty prompt")
	_, _, ok = mcp.expand(&hub, "/web:other", context.temp_allocator)
	testing.expect(t, !ok)

	mcp.destroy(&hub)
	requests := web_server_stop(&server)
	testing.expect(t, strings.contains(requests, "initialize None None\nnotifications/initialized s1 2025-03-26\n"), requests)
	testing.expect(t, strings.contains(requests, "DELETE s3"), requests)
}

@(test)
mcp_url_retries_a_failed_session_restart :: proc(t: ^testing.T) {
	server := web_server_start(t, "t")
	gate := permissions.Gate{root = make_dir(t), assume_yes = true}
	warnings := strings.builder_make(context.temp_allocator)
	hub: mcp.Hub
	mcp.start(&hub, {{name = "web", url = server.url, headers = {"Authorization: Bearer t"}}}, &gate, collect, &warnings, context.temp_allocator)
	result := call(&hub, "recover")
	testing.expect(t, result.failed && strings.contains(result.output, "status 500"), result.output)
	testing.expect_value(t, call(&hub, "plain").output, "plain answer")
	mcp.destroy(&hub)
	requests := web_server_stop(&server)
	testing.expect_value(t, strings.count(requests, "initialize None None\n"), 3)
}

@(test)
mcp_url_call_ends_on_ctrl_c :: proc(t: ^testing.T) {
	before: posix.sigaction_t
	posix.sigaction(.SIGINT, nil, &before)
	interrupt.install()
	defer {
		posix.sigaction(.SIGINT, &before, nil)
		interrupt.reset()
	}
	server := web_server_start(t, "t")
	gate := permissions.Gate{root = make_dir(t), assume_yes = true}
	warnings := strings.builder_make(context.temp_allocator)
	hub: mcp.Hub
	mcp.start(&hub, {{name = "web", url = server.url, headers = {"Authorization: Bearer t"}}}, &gate, collect, &warnings, context.temp_allocator)
	presser := thread.create_and_start(proc() {
		time.sleep(300 * time.Millisecond)
		posix.kill(posix.getpid(), .SIGINT)
	})
	start := time.tick_now()
	testing.expect_value(t, call(&hub, "hang").output, "cancelled by the user")
	testing.expect(t, time.tick_since(start) < 3 * time.Second)
	thread.join(presser)
	thread.destroy(presser)
	interrupt.reset()
	testing.expect_value(t, call(&hub, "was_cancelled").output, "True")
	mcp.destroy(&hub)
	web_server_stop(&server)
}

@(test)
mcp_url_config_is_checked :: proc(t: ^testing.T) {
	home := make_dir(t)
	path := join(home, ".config/openvoid/mcp.json")
	testing.expect_value(t, os.mkdir_all(join(home, ".config/openvoid")), nil)
	put(t, path, `{"servers":{
		"a":{"url":"https://example.org/mcp","headers":{"X-Two":"2","Authorization":"Bearer tok-123456"}},
		"b":{"url":"http://localhost:80/mcp","headers":{"X":"y"}},
		"c":{"url":"http://intranet/mcp"}}}`)
	servers, secrets, problem := mcp.load_config(home, context.temp_allocator)
	testing.expect_value(t, problem, "")
	if testing.expect_value(t, len(servers), 3) {
		testing.expect_value(t, servers[0].headers[0], "Authorization: Bearer tok-123456")
	}
	if testing.expect_value(t, len(secrets), 2) {
		testing.expect_value(t, secrets[1], "tok-123456")
	}
	for bad in ([]string{
		`{"url":"ftp://a/"}`, `{"url":"https://"}`, `{"url":"https://a@b/"}`, `{"url":"https://a b/"}`, `{"url":1}`,
		`{"url":"http://example.org/","headers":{"X":"y"}}`, `{"url":"http://localhost.example.org/","headers":{"X":"y"}}`,
		`{"url":"https://a/","command":["x"]}`, `{"url":"https://a/","env":{"A":"b"}}`, `{"command":["x"],"headers":{"A":"b"}}`,
		`{"url":"https://a/","headers":{"X":"a\nB: c"}}`, `{"url":"https://a/","headers":{"X: y":"z"}}`, `{"url":"https://a/","headers":{"X":1}}`,
	}) {
		put(t, path, fmt.tprintf(`{{"servers":{{"a":%s}}}}`, bad))
		_, _, problem = mcp.load_config(home, context.temp_allocator)
		testing.expectf(t, problem != "", "accepted %s", bad)
	}
}
