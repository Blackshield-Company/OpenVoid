package tests

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/agent"
import "../src/permissions"
import "../src/provider"
import "../src/session"
import "../src/textutil"

// A provider that replays fixed replies and remembers what it was sent.
Script :: struct {
	replies: []provider.Message, // the last one repeats
	calls:   int,
	fail:    bool,
	seen:    [dynamic]provider.Message, // messages of the latest request
}

scripted :: proc(script: ^Script) -> provider.Provider {
	script.seen.allocator = context.temp_allocator
	return {data = script, complete = proc(data: rawptr, request: provider.Request, _: provider.Sink, _ := context.allocator) -> (provider.Message, provider.Error) {
		s := (^Script)(data)
		clear(&s.seen)
		append(&s.seen, ..request.messages)
		s.calls += 1
		if s.fail {
			return {}, {.Failed, "offline"}
		}
		return s.replies[min(s.calls, len(s.replies)) - 1], {}
	}}
}

tool_reply :: proc(calls: []provider.Tool_Call) -> provider.Message {
	return {role = .Assistant, tool_calls = calls}
}

@(test)
agent_feeds_tool_results_back :: proc(t: ^testing.T) {
	root := make_dir(t)
	put(t, join(root, "note"), "key is sk-secret \xff")
	gate := permissions.Gate{root = root}
	script := Script{replies = {
		tool_reply({{"1", "read_file", `{"path":"note"}`}, {"2", "read_file", `{"path":"../x"}`}, {"3", "read_file", `{"path`}}),
		{role = .Assistant, content = "done"},
	}}
	a: agent.Agent
	agent.init(&a, {model = scripted(&script), gate = &gate, secrets = {"other", "sk-secret"}})
	defer agent.destroy(&a)

	err := agent.run(&a, "go")
	testing.expect_value(t, err.kind, provider.Error_Kind.None)
	testing.expect_value(t, script.calls, 2)
	if !testing.expect_value(t, len(script.seen), 6) { // system, user, assistant, three results
		return
	}
	testing.expect_value(t, script.seen[3].content, "key is [redacted] \ufffd")
	testing.expect_value(t, script.seen[3].tool_call_id, "1")
	testing.expect(t, !script.seen[3].failed)
	testing.expect(t, script.seen[4].failed)
	testing.expect_value(t, script.seen[4].content, "error: permission denied: path is outside the workspace")
	testing.expect(t, strings.has_prefix(script.seen[5].content, "error: arguments are not a valid JSON object"))
	// Broken arguments must not be sent back to the server.
	testing.expect_value(t, script.seen[2].tool_calls[2].arguments, "{}")
}

@(test)
agent_stops_at_the_turn_limit :: proc(t: ^testing.T) {
	gate := permissions.Gate{root = make_dir(t)}
	script := Script{replies = {tool_reply({{"1", "list_dir", `{"path":"."}`}})}}
	a: agent.Agent
	agent.init(&a, {model = scripted(&script), gate = &gate, max_turns = 3})
	defer agent.destroy(&a)

	err := agent.run(&a, "loop")
	testing.expect_value(t, err.kind, provider.Error_Kind.Failed)
	testing.expect_value(t, script.calls, 3)
}

@(test)
agent_drops_a_prompt_that_was_never_answered :: proc(t: ^testing.T) {
	gate := permissions.Gate{root = make_dir(t)}
	script := Script{replies = {{role = .Assistant, content = "hi"}}, fail = true}
	a: agent.Agent
	agent.init(&a, {model = scripted(&script), gate = &gate})
	defer agent.destroy(&a)

	err := agent.run(&a, "first")
	testing.expect_value(t, err.message, "offline")
	script.fail = false
	err = agent.run(&a, "second")
	testing.expect_value(t, err.kind, provider.Error_Kind.None)
	testing.expect_value(t, len(script.seen), 2)
	testing.expect_value(t, script.seen[1].content, "second")
}

@(test)
session_is_private_valid_jsonl_without_the_key :: proc(t: ^testing.T) {
	home := make_dir(t)
	s, err := session.open(home, {"sk-secret", "sk-other"})
	testing.expect_value(t, err, nil)
	defer session.close(&s)
	testing.expect(t, strings.has_prefix(s.path, join(home, ".local/share/openvoid/sessions/")))

	testing.expect_value(t, session.write_start(&s, "0", "model", "/w"), nil)
	testing.expect_value(t, session.write_message(&s, {role = .User, content = "my key: sk-secret\n\xff\x1b"}), nil)
	testing.expect_value(t, session.write_message(&s, {role = .Tool, content = "no", tool_call_id = "1", failed = true}), nil)

	info, stat_err := os.stat(s.path, context.temp_allocator)
	testing.expect_value(t, stat_err, nil)
	testing.expect_value(t, info.mode, os.perm(0o600))

	content := get(s.path)
	testing.expect(t, !strings.contains(content, "sk-secret"))
	lines := strings.split_lines(strings.trim_suffix(content, "\n"), context.temp_allocator)
	if !testing.expect_value(t, len(lines), 3) {
		return
	}
	records: [3]json.Object
	for line, i in lines {
		ok: bool
		records[i], ok = textutil.parse_object(line, context.temp_allocator)
		testing.expectf(t, ok, "not a JSON object: %s", line)
	}
	user_text, _ := textutil.string_field(records[1], "content")
	testing.expect_value(t, user_text, "my key: [redacted]\n\ufffd\x1b")
	status, _ := textutil.string_field(records[2], "status")
	testing.expect_value(t, status, "error")
}
