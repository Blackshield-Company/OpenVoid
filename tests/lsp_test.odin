package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/lsp"
import "../src/permissions"

LSP_SCRIPT :: #directory + "lsp_server.py"

@(private = "file")
count_warnings :: proc(data: rawptr, _: string) {
	(^int)(data)^ += 1
}

@(test)
language_servers_report_errors :: proc(t: ^testing.T) {
	gate := permissions.Gate{root = make_dir(t), isolation = .Disabled}
	path, other := join(gate.root, "a \u00e4.x"), join(gate.root, "b.x")
	for mode in ([]string{"exact", "vague"}) {
		warnings := 0
		servers: lsp.Servers
		lsp.init(&servers, {
			{command = {"no-such-program"}, files = {".x"}},
			{command = {"python3", "-I", LSP_SCRIPT, mode}, files = {".x", ".y"}},
		}, &gate, count_warnings, &warnings, context.temp_allocator)
		defer lsp.destroy(&servers)

		text := lsp.check(&servers, path, "fine\nBUG one\nMAYBE\n")
		testing.expect(t, strings.contains(text, "line 2: bad BUG one") && !strings.contains(text, "MAYBE"), text)
		testing.expect(t, !strings.contains(text, "old") && !strings.contains(text, "\x1b"), text)
		testing.expect_value(t, lsp.check(&servers, path, "fine now \"\u00e4\"\n"), "")
		testing.expect(t, strings.contains(lsp.check(&servers, other, "BUG"), "line 1: "))
		testing.expect(t, strings.contains(lsp.check(&servers, path, strings.repeat("BUG\n", 25, context.temp_allocator)), "and 15 more"))
		testing.expect_value(t, lsp.check(&servers, join(gate.root, "a.z"), "BUG"), "")
		testing.expect_value(t, lsp.check(&servers, path, "BUG \xff"), "")
		gate.isolation = .Unavailable
		testing.expect_value(t, lsp.check(&servers, path, "BUG"), "")
		gate.isolation = .Disabled
		testing.expect_value(t, warnings, 0)
	}

	// One that dies is reported once and left alone.
	warnings := 0
	servers: lsp.Servers
	lsp.init(&servers, {{command = {"/usr/bin/python3", "-I", LSP_SCRIPT, "dies"}, files = {".x"}}}, &gate, count_warnings, &warnings, context.temp_allocator)
	defer lsp.destroy(&servers)
	start := time.tick_now()
	for _ in 0 ..< 3 {
		testing.expect_value(t, lsp.check(&servers, path, "BUG"), "")
	}
	testing.expect(t, warnings == 1 && time.tick_since(start) < 5 * time.Second)
}

@(test)
language_server_settings :: proc(t: ^testing.T) {
	home := make_dir(t)
	list, problem := lsp.load_config(home, context.temp_allocator)
	testing.expect(t, problem == "" && len(list) == 1 && list[0].command[0] == "clangd", problem)
	testing.expect_value(t, os.mkdir_all(join(home, ".config/openvoid")), nil)
	path := join(home, ".config/openvoid/language_servers.json")
	put(t, path, `{"servers":[{"command":["ols"],"files":[".odin"]}]}`)
	list, problem = lsp.load_config(home, context.temp_allocator)
	testing.expect(t, problem == "" && len(list) == 1 && list[0].files[0] == ".odin", problem)
	put(t, path, `{"servers":[]}`)
	list, problem = lsp.load_config(home, context.temp_allocator)
	testing.expect(t, problem == "" && len(list) == 0, problem)
	for text in ([]string{`[]`, `{}`, `{"servers":[{}]}`, `{"servers":[{"command":"x","files":["y"]}]}`, `{"servers":[{"command":[],"files":["y"]}]}`, `{"servers":[{"command":["x"],"files":["y"],"z":1}]}`}) {
		put(t, path, text)
		_, problem = lsp.load_config(home, context.temp_allocator)
		testing.expect(t, problem != "", text)
	}
}

// Through the whole program, in the sandbox, after an edit.
@(test)
the_model_sees_what_a_language_server_finds :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, os.mkdir_all(join(home, ".config/openvoid")), nil)
	// The home directory is hidden, so the script has to be in the workspace.
	script, _ := os.read_entire_file(LSP_SCRIPT, context.temp_allocator)
	put(t, join(project, "server.py"), string(script))
	put(t, join(home, ".config/openvoid/language_servers.json"), fmt.tprintf(`{{"servers":[{{"command":["python3","-I","%s/server.py","exact"],"files":[".x"]}}]}}`, project))
	WRITE :: `{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"write_file","arguments":"{\"path\":\"a.x\",\"content\":\"one\\nBUG two\"}"}}]},"finish_reason":"tool_calls"}]}`
	server: Fake_Server
	server_start(t, &server, {event_stream(WRITE, "[DONE]"), event_stream(OK_REPLY, "[DONE]")})
	code, _, stderr := run_program(t, home, project, {}, {"--trust", "--yes", "--base-url", fmt.tprintf("%s/v1", server.url), "run", "go"})
	requests := server_stop(&server)
	if testing.expect(t, code == 0 && len(requests) == 2, stderr) {
		testing.expect(t, strings.contains(requests[1], "python3 finds errors in this file") && strings.contains(requests[1], "line 2: bad BUG two"), requests[1])
	}
}
