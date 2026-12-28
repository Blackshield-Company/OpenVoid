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

SERVER_SCRIPT :: #directory + "mcp_server.py"

@(private = "file")
collect :: proc(data: rawptr, message: string) {
	strings.write_string((^strings.Builder)(data), message)
	strings.write_byte((^strings.Builder)(data), '\n')
}

@(private = "file")
call :: proc(hub: ^mcp.Hub, name: string, arguments := "{}") -> tools.Result {
	return mcp.call(hub, strings.concatenate({"mcp__fake__", name}, context.temp_allocator), arguments, context.temp_allocator)
}

@(test)
mcp_servers_offer_and_run_tools :: proc(t: ^testing.T) {
	os.set_env("OPENVOID_API_KEY", "sk-not-for-servers")
	defer os.unset_env("OPENVOID_API_KEY")
	gate := permissions.Gate{root = make_dir(t), assume_yes = true}
	warnings := strings.builder_make(context.temp_allocator)
	hub: mcp.Hub
	mcp.start(&hub, {
		{name = "fake", command = {"/usr/bin/python3", "-I", SERVER_SCRIPT, "normal"}, env = {{"EXTRA", "42"}}},
		{name = "gone", command = {"/usr/bin/python3", "-I", SERVER_SCRIPT, "exit"}},
		{name = "missing", command = {"/no/such/program"}},
	}, &gate, collect, &warnings, context.temp_allocator)
	defer mcp.destroy(&hub)

	said := strings.to_string(warnings)
	testing.expect(t, strings.contains(said, "server gone is not available: the MCP server has stopped: no "), said)
	testing.expect(t, strings.contains(said, "license") && !strings.contains(said, "\x1b") && !strings.contains(said, "first line"), said)
	testing.expect(t, strings.contains(said, "server missing is not available"), said)
	testing.expect(t, strings.contains(said, `"bad name"`), said)
	specs := mcp.specs(&hub, context.temp_allocator)
	if !testing.expect_value(t, len(specs), 9) {
		return
	}
	testing.expect_value(t, specs[0].name, "mcp__fake__echo")
	testing.expect_value(t, specs[0].description, "Does echo")
	testing.expect_value(t, specs[0].parameters, `{"properties":{"text":{"maxLength":500,"type":"string"}},"type":"object"}`)

	result := call(&hub, "echo", "{\"text\":\n\"h\u00e9 \\\"x\\\"\"}")
	testing.expect_value(t, result.output, "echo: h\u00e9 \"x\"\nimage/png, 640 x 480 pixels\n[the picture is not valid base64]\n[audio content is not supported]")
	testing.expect(t, !result.failed && len(result.images) == 1)

	result = call(&hub, "environment")
	testing.expect(t, strings.contains(result.output, `"EXTRA": "42"`), result.output)
	testing.expect(t, !strings.contains(result.output, "sk-not-for-servers"), "the server received the key")

	result = call(&hub, "fail")
	testing.expect_value(t, result.output, "it broke")
	testing.expect(t, result.failed)

	result = call(&hub, "big")
	testing.expect(t, strings.has_suffix(result.output, "[truncated: first 65536 of 200000 bytes]"))
	testing.expect_value(t, call(&hub, "structured").output, `{"a":2,"b":1}`)
	testing.expect_value(t, call(&hub, "unknown").output, "the MCP server reports: no such tool")
	testing.expect(t, call(&hub, "nothing").failed)
	testing.expect_value(t, call(&hub, "echo", "[1]").output, "arguments are not a valid JSON object")
	testing.expect_value(t, call(&hub, "unversioned").output, "the MCP server sent an invalid answer")
	testing.expect_value(t, call(&hub, "structured").output, `{"a":2,"b":1}`)

	gate.read_only = true
	testing.expect(t, call(&hub, "echo").failed, "ran in plan mode")
	gate.read_only = false

	testing.expect_value(t, call(&hub, "die").output, "the MCP server has stopped: noise")
	testing.expect_value(t, call(&hub, "echo").output, "the MCP server has stopped")
}

@(test)
mcp_calls_need_approval :: proc(t: ^testing.T) {
	// No terminal and no --yes: only what the user allowed runs.
	gate := permissions.Gate{root = make_dir(t)}
	warnings := strings.builder_make(context.temp_allocator)
	hub: mcp.Hub
	mcp.start(&hub, {{
		name = "fake", command = {"/usr/bin/python3", "-I", SERVER_SCRIPT, "normal"},
		tools = {"echo", "fail", "typo"}, allow = {"echo"},
	}}, &gate, collect, &warnings, context.temp_allocator)
	testing.expect_value(t, len(hub.tools), 2)
	testing.expect(t, strings.contains(strings.to_string(warnings), `no tool named "typo"`), strings.to_string(warnings))
	testing.expect(t, !call(&hub, "echo").failed)
	result := call(&hub, "fail")
	testing.expect(t, result.failed && result.output != "it broke", result.output)

	// Leaves no process behind.
	pid := hub.servers[0].process.pid
	start := time.tick_now()
	mcp.destroy(&hub)
	testing.expect(t, time.tick_since(start) < 2 * time.Second)
	testing.expect(t, !os.exists(fmt.tprintf("/proc/%d", pid)), "the server still runs")
}

@(test)
mcp_config_is_checked :: proc(t: ^testing.T) {
	home := make_dir(t)
	servers, secrets, problem := mcp.load_config(home, context.temp_allocator)
	testing.expect(t, servers == nil && problem == "", problem)

	path := join(home, ".config/openvoid/mcp.json")
	testing.expect_value(t, os.mkdir_all(join(home, ".config/openvoid")), nil)
	put(t, path, `{"servers":{
		"zeta":{"command":["z"]},
		"off":{"command":["o"],"enabled":false},
		"alpha":{"command":["a","-x"],"env":{"API_TOKEN":"tok-123456","MODE":"plain-text-value"},"tools":["one"],"allow":["one"]}}}`)
	servers, secrets, problem = mcp.load_config(home, context.temp_allocator)
	testing.expect_value(t, problem, "")
	if testing.expect_value(t, len(servers), 3) {
		testing.expect_value(t, servers[0].name, "alpha")
		testing.expect_value(t, servers[0].command[1], "-x")
		testing.expect_value(t, servers[0].allow[0], "one")
		testing.expect_value(t, servers[2].name, "zeta")
		testing.expect(t, servers[1].disabled && !servers[2].disabled)
	}
	if testing.expect_value(t, len(secrets), 1) {
		testing.expect_value(t, secrets[0], "tok-123456")
	}

	for bad in ([]string{
		`[]`, `{}`, `{"servers":[]}`, `{"servers":{},"x":1}`,
		`{"servers":{"a":{}}}`, `{"servers":{"a":1}}`, `{"servers":{"a b":{"command":["x"]}}}`,
		`{"servers":{"a":{"command":"x"}}}`, `{"servers":{"a":{"command":[]}}}`,
		`{"servers":{"a":{"command":["x"],"comand":["y"]}}}`, `{"servers":{"a":{"command":["x"],"env":{"A":1}}}}`,
	}) {
		put(t, path, bad)
		_, _, problem = mcp.load_config(home, context.temp_allocator)
		testing.expectf(t, problem != "", "accepted %s", bad)
	}
}

@(test)
program_gives_mcp_tools_to_the_model :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, os.mkdir_all(join(home, ".config/openvoid")), nil)
	put(t, join(home, ".config/openvoid/mcp.json"), fmt.tprintf(
		`{{"servers":{{"fake":{{"command":["/usr/bin/python3","-I","%s","normal"],"env":{{"MY_TOKEN":"tok-987654321"}},"allow":["environment"]}}}}}}`, SERVER_SCRIPT))
	server: Fake_Server
	server_start(t, &server, {
		event_stream(`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"mcp__fake__environment","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}`, "[DONE]"),
		event_stream(OK_REPLY, "[DONE]"),
	})
	code, stdout, stderr := run_program(t, home, project, {}, {"--base-url", fmt.tprintf("%s/v1", server.url), "--trust", "run", "go"})
	requests := server_stop(&server)
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.contains(stdout, "fine"), stderr)
	if testing.expect_value(t, len(requests), 2) {
		testing.expect(t, strings.contains(requests[0], `"mcp__fake__echo"`))
		testing.expect(t, strings.contains(requests[0], `"maxLength":500,`), "changed a number of the schema")
		testing.expect(t, strings.contains(requests[1], "MY_TOKEN"), requests[1])
		testing.expect(t, !strings.contains(requests[1], "tok-987654321"), "a key of the server was sent")
	}
}

@(test)
mcp_call_ends_on_ctrl_c :: proc(t: ^testing.T) {
	before: posix.sigaction_t
	posix.sigaction(.SIGINT, nil, &before)
	interrupt.install()
	defer {
		posix.sigaction(.SIGINT, &before, nil)
		interrupt.reset()
	}
	gate := permissions.Gate{root = make_dir(t), assume_yes = true}
	warnings := strings.builder_make(context.temp_allocator)
	hub: mcp.Hub
	mcp.start(&hub, {{name = "fake", command = {"/usr/bin/python3", "-I", SERVER_SCRIPT, "normal"}}}, &gate, collect, &warnings, context.temp_allocator)
	presser := thread.create_and_start(proc() {
		time.sleep(300 * time.Millisecond)
		posix.kill(posix.getpid(), .SIGINT)
	})
	start := time.tick_now()
	result := call(&hub, "hang")
	testing.expect_value(t, result.output, "cancelled by the user")
	thread.join(presser)
	thread.destroy(presser)
	interrupt.reset()
	mcp.destroy(&hub) // also while the server is busy
	testing.expect(t, time.tick_since(start) < 3 * time.Second)
}

// Both sides write more than a pipe holds, and nobody may wait for the other.
@(test)
mcp_server_may_talk_while_it_is_called :: proc(t: ^testing.T) {
	gate := permissions.Gate{root = make_dir(t), assume_yes = true}
	warnings := strings.builder_make(context.temp_allocator)
	hub: mcp.Hub
	mcp.start(&hub, {{name = "fake", command = {"/usr/bin/python3", "-I", SERVER_SCRIPT, "loud"}}}, &gate, collect, &warnings, context.temp_allocator)
	defer mcp.destroy(&hub)
	long := strings.repeat("x", 300_000, context.temp_allocator)
	for _ in 0 ..< 3 {
		result := call(&hub, "echo", fmt.tprintf(`{{"text":"%s"}}`, long))
		testing.expect(t, !result.failed && strings.has_prefix(result.output, "echo: xxx"), result.output[:min(len(result.output), 100)])
	}
}
