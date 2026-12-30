package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "../src/agent"
import "../src/permissions"
import "../src/provider"
import "../src/session"
import "../src/tools"
import "../src/trust"
import "../src/undo"

@(test)
agent_shortens_a_long_conversation :: proc(t: ^testing.T) {
	root := make_dir(t)
	put(t, join(root, "big"), strings.repeat("0123456789\n", 1500, context.temp_allocator))
	gate := permissions.Gate{root = root}
	script := Script{replies = {
		tool_reply({{"1", "read_file", `{"path":"big"}`}}),
		{role = .Assistant, content = "SUMMARY"},
		{role = .Assistant, content = "done"},
	}}
	a: agent.Agent
	agent.init(&a, {model = scripted(&script), gate = &gate, context_tokens = 5000})
	defer agent.destroy(&a)

	err := agent.run(&a, "the task")
	testing.expect_value(t, err.kind, provider.Error_Kind.None)
	testing.expect_value(t, script.calls, 3)
	// The last request: the system prompt and the summary with the task.
	if testing.expect_value(t, len(script.seen), 2) {
		text := script.seen[1].content
		testing.expect(t, strings.contains(text, "SUMMARY") && strings.contains(text, "the task") && !strings.contains(text, "0123456789"), text)
		testing.expect(t, strings.contains(script.seen[0].content, "You are OpenVoid"))
	}

	// The next summary has the task again, but not the older summary.
	script.replies = {{role = .Assistant, content = "NEWER"}}
	testing.expect_value(t, agent.compact(&a).kind, provider.Error_Kind.None)
	again := a.history[1].content
	testing.expect(t, strings.contains(again, "NEWER") && strings.has_suffix(again, "\n\nthe task") && !strings.contains(again, "SUMMARY"), again)

	// Without a usable summary nothing is lost.
	script.replies = {{role = .Assistant, content = " "}}
	before := len(a.history)
	err = agent.compact(&a)
	testing.expect_value(t, err.kind, provider.Error_Kind.Failed)
	testing.expect_value(t, len(a.history), before)

	agent.clear_history(&a)
	testing.expect_value(t, len(a.history), 1)
	script.replies = {{role = .Assistant, content = "again"}}
	agent.tell(&a, "NEWS")
	gate.read_only = true
	testing.expect_value(t, agent.run(&a, "second").kind, provider.Error_Kind.None)
	text := script.seen[1].content
	testing.expect(t, strings.has_prefix(text, "NEWS\n\n(Plan mode is on") && strings.has_suffix(text, "second"), text)
}

@(test)
agent_counts_with_the_numbers_of_the_server :: proc(t: ^testing.T) {
	gate := permissions.Gate{root = make_dir(t)}
	script := Script{replies = {{role = .Assistant, content = "hi", usage = {input = 1000, output = 50}}}}
	a: agent.Agent
	agent.init(&a, {model = scripted(&script), gate = &gate})
	defer agent.destroy(&a)
	agent.run(&a, "x")
	testing.expect_value(t, agent.context_used(&a), 1050)
}

@(test)
agent_breaks_loops_of_the_same_call :: proc(t: ^testing.T) {
	gate := permissions.Gate{root = make_dir(t)}
	script := Script{replies = {tool_reply({{"1", "list_dir", `{"path":"."}`}})}}
	a: agent.Agent
	agent.init(&a, {model = scripted(&script), gate = &gate, max_turns = 5})
	defer agent.destroy(&a)
	agent.run(&a, "loop")
	// system, user, then a call and a result per turn
	testing.expect_value(t, a.history[7].content, "(empty directory)")
	testing.expect(t, strings.contains(a.history[9].content, "several times in a row"), a.history[9].content)
}

@(test)
instructions_come_from_the_user_and_the_project :: proc(t: ^testing.T) {
	home := make_dir(t)
	root := join(home, "project")
	testing.expect_value(t, os.mkdir_all(join(home, ".config/openvoid")), nil)
	testing.expect_value(t, os.mkdir(root), nil)
	gate := permissions.Gate{root = root, home = home}
	text, sources := agent.load_instructions(&gate, home, context.temp_allocator)
	testing.expect(t, text == "" && len(sources) == 0)

	put(t, join(root, "CLAUDE.md"), "from claude file")
	text, sources = agent.load_instructions(&gate, home, context.temp_allocator)
	testing.expect(t, strings.contains(text, "from claude file"))
	put(t, join(root, "AGENTS.md"), "from project")
	put(t, join(home, ".config/openvoid/AGENTS.md"), "from user")
	text, sources = agent.load_instructions(&gate, home, context.temp_allocator)
	testing.expect(t, strings.contains(text, "from project") && strings.contains(text, "from user") && !strings.contains(text, "claude file"), text)
	testing.expect_value(t, len(sources), 2)

	// A link out of the workspace is not followed.
	put(t, join(home, "private"), "PRIVATE")
	os.remove(join(root, "AGENTS.md"))
	os.remove(join(root, "CLAUDE.md"))
	testing.expect_value(t, os.symlink("../private", join(root, "AGENTS.md")), nil)
	text, _ = agent.load_instructions(&gate, home, context.temp_allocator)
	testing.expect(t, !strings.contains(text, "PRIVATE"))
	os.remove(join(root, "AGENTS.md"))
	put(t, join(root, "AGENTS.md"), strings.repeat("x", 40_000, context.temp_allocator))
	text, _ = agent.load_instructions(&gate, home, context.temp_allocator)
	testing.expect(t, len(text) < 34_000 && strings.contains(text, "[truncated"))
}

@(test)
session_rebuilds_a_valid_conversation :: proc(t: ^testing.T) {
	messages := session.parse_messages(`{"type":"start","workspace":"/w"}
{"type":"message","role":"user","content":"old"}
{"type":"restart","content":"summary"}
{"type":"message","role":"assistant","content":"","tool_calls":[{"id":"a","name":"x","arguments":"{\"k\":1}"},{"id":"b","name":"y","arguments":"broken"}]}
{"type":"message","role":"tool","content":"one","tool_call_id":"a"}
{"type":"message","role":"tool","content":"stray","tool_call_id":"zzz"}
{"type":"message","role":"user","content":"next"}
{"type":"message","role":"assistant","content":"end","tool_calls":[{"id":"c","name":"x","arguments":"{}"}]}
{"type":"message","role":"tool","con`, context.temp_allocator)
	if !testing.expect_value(t, len(messages), 7) {
		return
	}
	testing.expect_value(t, messages[0].content, "summary")
	testing.expect_value(t, messages[1].tool_calls[0].arguments, `{"k":1}`)
	testing.expect_value(t, messages[1].tool_calls[1].arguments, "{}")
	testing.expect_value(t, messages[2].content, "one")
	testing.expect(t, messages[3].tool_call_id == "b" && messages[3].failed)
	testing.expect_value(t, messages[4].content, "next")
	testing.expect(t, messages[6].tool_call_id == "c" && messages[6].failed)

	// The same conversation for Claude, which did not write it.
	body, ok := provider.anthropic_encode("m", {messages = messages}, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect(t, strings.contains(string(body), `{"role":"assistant","content":[{"type":"tool_use","id":"a","name":"x","input":{"k":1}},{"type":"tool_use","id":"b","name":"y","input":{}}]}`), string(body))
	testing.expect(t, strings.contains(string(body), `{"type":"text","text":"end"},{"type":"tool_use","id":"c"`), string(body))
	// Ids of other servers, and text that is only white space.
	body, ok = provider.anthropic_encode("m", {messages = {
		{role = .User, content = "go"}, {role = .Assistant, content = "\n\n", tool_calls = {{"functions.x:0", "x", "{}"}}}, {role = .Tool, content = "r", tool_call_id = "functions.x:0"},
		{role = .Assistant, content = "\n"}, {role = .User, content = "on"},
	}}, context.temp_allocator)
	testing.expect(t, strings.contains(string(body), `{"role":"assistant","content":[{"type":"tool_use","id":"functions_x_0","name":"x","input":{}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"functions_x_0","content":"r"},{"type":"text","text":"on"`), string(body))
}

@(test)
undo_restores_files_of_the_last_prompt :: proc(t: ^testing.T) {
	root := make_dir(t)
	journal: undo.Journal
	defer undo.destroy(&journal)
	gate := permissions.Gate{root = root, assume_yes = true, changed = undo.record, changed_data = &journal}
	put(t, join(root, "a"), "1")
	put(t, join(root, "b"), "1")

	undo.begin_prompt(&journal)
	run_tool(&gate, "write_file", `{"path":"a","content":"2"}`)
	undo.begin_prompt(&journal)
	run_tool(&gate, "write_file", `{"path":"a","content":"3"}`)
	run_tool(&gate, "edit_file", `{"path":"a","old_text":"3","new_text":"4"}`)
	run_tool(&gate, "write_file", `{"path":"b","content":"2"}`)
	run_tool(&gate, "write_file", `{"path":"new","content":"n"}`)
	put(t, join(root, "b"), "by hand")
	undo.begin_prompt(&journal) // changed nothing

	outcomes := undo.undo_last(&journal)
	testing.expect_value(t, len(outcomes), 3)
	for outcome in outcomes {
		testing.expect(t, (outcome.problem == "") != strings.has_suffix(outcome.path, "/b"), outcome.path)
	}
	testing.expect_value(t, get(join(root, "a")), "2")
	testing.expect_value(t, get(join(root, "b")), "by hand")
	testing.expect(t, !os.exists(join(root, "new")))
	undo.undo_last(&journal)
	testing.expect_value(t, get(join(root, "a")), "1")
	testing.expect_value(t, len(undo.undo_last(&journal)), 0)
	testing.expect_value(t, journal.bytes, 0)

	// Files that are no text come back too. What cannot be read is not replaced,
	// and nothing waits for a named pipe.
	BINARY :: "\x89PNG\x00\x01\xff"
	put(t, join(root, "logo"), BINARY)
	undo.begin_prompt(&journal)
	testing.expect(t, !run_tool(&gate, "write_file", `{"path":"logo","content":"2"}`).failed)
	undo.undo_last(&journal)
	testing.expect(t, get(join(root, "logo")) == BINARY)
	put(t, join(root, "locked"), "mine")
	os.change_mode(join(root, "locked"), {})
	testing.expect(t, run_tool(&gate, "write_file", `{"path":"locked","content":"2"}`).failed)
	testing.expect(t, posix.mkfifo(strings.clone_to_cstring(join(root, "pipe"), context.temp_allocator), {.IRUSR, .IWUSR}) == .OK)
	for tool in ([]string{"read_file", "write_file", "edit_file", "grep"}) {
		result := run_tool(&gate, tool, `{"path":"pipe","content":"x","old_text":"a","new_text":"b","pattern":"a"}`)
		testing.expectf(t, result.failed || tool == "grep" && result.output == "no matches\n", "%s: %s", tool, result.output)
	}
}

@(test)
undo_never_restores_half_a_file :: proc(t: ^testing.T) {
	root := make_dir(t)
	journal: undo.Journal
	defer undo.destroy(&journal)
	content :: proc(letter: string) -> string {
		return strings.repeat(letter, 9 * 1024 * 1024, context.temp_allocator)
	}
	change :: proc(journal: ^undo.Journal, path, before, after: string) {
		_ = os.write_entire_file(path, after)
		undo.record(journal, {path = path, existed = true, before = before, after = after})
	}
	a, b, small := join(root, "a"), join(root, "b"), join(root, "small")
	letters := [?]string{content("0"), content("1"), content("2"), content("3"), content("4"), content("5")}

	// Many edits of a large file need no more room than one.
	undo.begin_prompt(&journal)
	for i in 1 ..< len(letters) {
		change(&journal, a, letters[i - 1], letters[i])
	}
	outcomes := undo.undo_last(&journal)
	testing.expect(t, len(outcomes) == 1 && outcomes[0].problem == "" && get(a) == letters[0])
	testing.expect_value(t, journal.bytes, 0)

	// What was dropped is said, and such a file is not touched at all.
	undo.begin_prompt(&journal)
	first := journal.prompt
	change(&journal, a, letters[0], letters[1])
	change(&journal, small, "old", "new")
	for i in 1 ..< len(letters) {
		undo.begin_prompt(&journal)
		change(&journal, b, letters[i - 1], letters[i])
	}
	undo.begin_prompt(&journal)
	change(&journal, a, letters[1], letters[2])
	outcomes = undo.undo_since(&journal, first)
	testing.expect_value(t, len(outcomes), 3)
	for outcome in outcomes {
		testing.expectf(t, outcome.problem != "", "%s: %s", outcome.path, outcome.problem)
	}
	testing.expect(t, get(a) == letters[2] && get(b) == letters[5] && get(small) == "new")
	testing.expect(t, !undo.has_changes_since(&journal, 0) && journal.bytes == 0 && len(undo.undo_last(&journal)) == 0)

	// One change that is too large on its own.
	undo.begin_prompt(&journal)
	huge := strings.repeat("x", undo.MAX_BYTES, context.temp_allocator)
	undo.record(&journal, {path = a, existed = true, before = huge, after = "y"})
	outcomes = undo.undo_last(&journal)
	testing.expect(t, len(outcomes) == 1 && outcomes[0].problem != "")
}

@(test)
openai_retries_and_counts_tokens :: proc(t: ^testing.T) {
	server: Fake_Server
	server_start(t, &server, {
		error_reply(503, "loading"),
		event_stream(`{"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}`, `{"choices":[],"usage":{"prompt_tokens":70,"completion_tokens":5,"prompt_tokens_details":{"cached_tokens":60}}}`, "[DONE]"),
		error_reply(400, "bad"),
	})
	p := provider.openai_make(server.url, "m", "", backoff = time.Millisecond)
	defer p.destroy(p.data)
	message, err := p.complete(p.data, USER_GO, {}, context.temp_allocator)
	testing.expect(t, err.kind == .None && message.content == "hi", err.message)
	testing.expect_value(t, message.usage, provider.Usage{input = 70, cache_read = 60, output = 5})
	_, err = p.complete(p.data, USER_GO, {}, context.temp_allocator)
	testing.expect(t, strings.contains(err.message, "HTTP 400"), err.message)
	testing.expect_value(t, len(server_stop(&server)), 3) // no retry of a 400
}

@(test)
program_continues_a_session :: proc(t: ^testing.T) {
	home, project := make_project(t)
	put(t, join(project, "AGENTS.md"), "PROJECT RULES")
	server: Fake_Server
	reply := event_stream(OK_REPLY, "[DONE]")
	server_start(t, &server, {reply, reply, reply, reply})
	url := fmt.tprintf("%s/v1", server.url)

	code, _, stderr := run_program(t, home, project, {}, {"--trust", "--base-url", url, "--continue", "run", "x"})
	testing.expect(t, code == 1 && strings.contains(stderr, "no earlier session"), stderr)
	code, _, stderr = run_program(t, home, project, {}, {"--trust", "--base-url", url, "run", "FIRST"})
	testing.expect(t, code == 0 && strings.contains(stderr, "instructions from AGENTS.md"), stderr)
	code, _, stderr = run_program(t, home, project, {}, {"--trust", "--base-url", url, "-c", "run", "SECOND"})
	testing.expect_value(t, code, 0)
	stdout: string
	code, stdout, stderr = run_program(t, home, project, {}, {"sessions"})
	testing.expect(t, code == 0 && strings.has_suffix(stdout, "  FIRST\n") && strings.count(stdout, "\n") == 1, stdout)
	id := strings.fields(stdout, context.temp_allocator)[0]
	code, _, stderr = run_program(t, home, project, {}, {"--trust", "--base-url", url, "--resume", id, "run", "THIRD"})
	testing.expect_value(t, code, 0)

	// Not while another process writes to it, but a copy is fine.
	held, _, held_problem := session.resume(home, id, project, nil, context.temp_allocator)
	testing.expect_value(t, held_problem, "")
	code, _, stderr = run_program(t, home, project, {}, {"--trust", "--base-url", url, "--resume", id, "run", "x"})
	testing.expect(t, code == 1 && strings.contains(stderr, "open in another OpenVoid"), stderr)
	code, _, stderr = run_program(t, home, project, {}, {"--trust", "--base-url", url, "--resume", id, "--fork", "run", "COPY"})
	testing.expect_value(t, code, 0)
	session.close(&held)

	// Not from another folder, and not by a path.
	for arguments in ([][]string{{"--trust", "--resume", id, "run", "x"}, {"--trust", "--resume", "../../x", "run", "x"}, {"--trust", "-c", "run", "x"}}) {
		code, _, stderr = run_program(t, home, join(project, "sub"), {}, arguments)
		testing.expect_value(t, code, 1)
	}
	requests := server_stop(&server)
	if testing.expect_value(t, len(requests), 4) {
		last := request_body(requests[2])
		testing.expect(t, strings.contains(last, "PROJECT RULES") && strings.contains(last, "FIRST") && strings.contains(last, "SECOND") && strings.contains(last, "THIRD"), last)
		testing.expect_value(t, strings.count(last, `"role":"assistant","content":"fine"`), 2)
	}
}

// Records of dropped messages and of what was typed.
// The transcript is JSON, which cannot hold such a name as it is.
@(test)
program_continues_in_a_folder_that_is_not_utf8 :: proc(t: ^testing.T) {
	home, project := make_project(t)
	folder := join(project, "caf\xe9")
	testing.expect_value(t, os.make_directory(folder), nil)
	server: Fake_Server
	reply := event_stream(OK_REPLY, "[DONE]")
	server_start(t, &server, {reply, reply})
	url := fmt.tprintf("%s/v1", server.url)
	for more in ([]string{"--trust", "--continue"}) {
		code, _, stderr := run_program(t, home, folder, {}, {"--trust", "--base-url", url, more, "run", "go"})
		testing.expect(t, code == 0, stderr)
	}
	testing.expect_value(t, len(server_stop(&server)), 2)
}

@(test)
session_goes_back_and_knows_what_was_typed :: proc(t: ^testing.T) {
	messages := session.parse_messages(`{"type":"message","role":"user","content":"news\n\nA","typed":"A"}
{"type":"message","role":"assistant","content":"","tool_calls":[{"id":"1","name":"x","arguments":"{}"}]}
{"type":"message","role":"user","content":"hook","automatic":true}
{"type":"drop","count":1}
{"type":"message","role":"user","content":"B"}
{"type":"drop","count":99}
{"type":"drop","count":-5}
{"type":"message","role":"user","content":"C\n\nmore","typed":"C"}
`, context.temp_allocator)
	if testing.expect_value(t, len(messages), 1) {
		testing.expect_value(t, agent.typed_part(messages[0]), "C")
	}

	// The damaged line was the prompt that the drop is about.
	messages = session.parse_messages(`{"type":"message","role":"user","content":"A"}
{"type":"message","role":"assistant","content":"","tool_calls":[{"id":"1","name":"x","arguments":"{}"},{"id":"2","name":"x","arguments":"{}"}]}
{"type":"message","role":"tool","content":"one","tool_call_id":"1"}
{"type":"message","role":"tool","content":"two","tool_call_id":"2"}
{"type":"message","role":"us
{"type":"drop","count":1}
{"type":"message","role":"user","content":"B"}
`, context.temp_allocator)
	if testing.expect_value(t, len(messages), 5) {
		testing.expect(t, messages[2].content == "one" && messages[3].tool_call_id == "2" && messages[3].failed && messages[4].content == "B")
	}
}

@(test)
sessions_can_be_named_copied_and_switched :: proc(t: ^testing.T) {
	home, project := make_project(t)
	put(t, join(project, "f"), "old")
	WRITE :: `{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"write_file","arguments":"{\"path\":\"f\",\"content\":\"new\"}"}}]},"finish_reason":"tool_calls"}]}`
	reply := event_stream(OK_REPLY, `{"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":2}}`, "[DONE]")
	server: Fake_Server
	server_start(t, &server, {reply, event_stream(WRITE, "[DONE]"), reply, reply, reply, reply, reply})
	url := fmt.tprintf("%s/v1", server.url)
	code, screen := converse(t, home, project, {}, {"--trust", "--yes", "--base-url", url}, {
		{"\n> ", "ONE\n"}, {"fine", "TWO\n"}, {"fine", "/name my work\n"}, {"Named", "/rewind\n"},
		{"2  TWO", "/rewind 2\n"}, {"number or text> ", "1\n"}, {"The prompt was:\r\nTWO", "THREE\n"},
		{"fine", "/fork\n"}, {"is a copy", "FOUR\n"}, {"fine", "/resume my work\n"}, {"Continuing", "FIVE\n"},
		{"fine", "/export out.md\n"}, {"Written to", "/export out.md\n"}, {"exists already", "/usage\n"},
		{"5 requests, input 50 (0 from cache, 0 written to cache), output 10", "/resume\n"}, {"[my work] ONE  (this one)", "/exit\n"},
	})
	testing.expect(t, code == 0, screen)
	testing.expect_value(t, get(join(project, "f")), "old")

	stdout: string
	code, stdout, _ = run_program(t, home, project, {}, {"export", "my work"})
	testing.expect(t, code == 0 && strings.contains(stdout, "FIVE") && !strings.contains(stdout, "TWO") && !strings.contains(stdout, "FOUR"), stdout)
	testing.expect_value(t, get(join(project, "out.md")), stdout)

	stderr: string
	code, _, stderr = run_program(t, home, project, {}, {"--trust", "--base-url", url, "--resume", "my work", "--fork", "run", "SIX"})
	testing.expect(t, code == 0, stderr)
	_, stdout, _ = run_program(t, home, project, {}, {"export", "my work"})
	testing.expect(t, !strings.contains(stdout, "SIX"), "the original has changed")

	requests := server_stop(&server)
	has :: proc(request, expected: string) -> bool {
		for word in ([]string{"ONE", "TWO", "THREE", "FOUR", "FIVE", "SIX"}) {
			if strings.contains(request, word) != strings.contains(expected, word) {
				return false
			}
		}
		return true
	}
	if testing.expect(t, len(requests) == 7, screen) {
		for expected, i in ([]string{"ONE", "ONE TWO", "ONE TWO", "ONE THREE", "ONE THREE FOUR", "ONE THREE FIVE", "ONE THREE FIVE SIX"}) {
			testing.expectf(t, has(requests[i], expected), "request %d: %s", i, requests[i])
		}
	}
}

// The full-screen interface shows the other conversation and gives the prompt
// back into the editor.
@(test)
full_screen_goes_back :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, trust.remember(home, project), "")
	reply := event_stream(OK_REPLY, "[DONE]")
	server: Fake_Server
	server_start(t, &server, {reply, reply, reply})
	code, screen := converse(t, home, project, {}, {"--base-url", fmt.tprintf("%s/v1", server.url)}, {
		{"ready", "ONE\r"}, {"fine", ""}, {"ready", "TWO\r"}, {"fine", ""}, {"ready", "/rewind 2\r"}, {"Back to before", ""}, {"ready", "x\r"}, {"fine", ""}, {"ready", "\x04"},
	}, 100, full = true)
	requests := server_stop(&server)
	testing.expect(t, code == 0, screen)
	if testing.expect_value(t, len(requests), 3) {
		testing.expect(t, strings.contains(requests[2], "ONE") && strings.contains(requests[2], "TWOx") && strings.count(requests[2], "TWO") == 1, requests[2])
	}
}

// Files the user kept in one rewind stay as they are in the next.
@(test)
rewind_leaves_kept_files_alone :: proc(t: ^testing.T) {
	home, project := make_project(t)
	write_call :: proc(path: string) -> string {
		CALL :: `{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"write_file","arguments":"{\"path\":\"%s\",\"content\":\"new\"}"}}]},"finish_reason":"tool_calls"}]}`
		text, _ := strings.replace(CALL, "%s", path, 1, context.temp_allocator)
		return text
	}
	reply := event_stream(OK_REPLY, "[DONE]")
	server: Fake_Server
	server_start(t, &server, {
		reply, event_stream(write_call("kept"), "[DONE]"), reply,
		event_stream(write_call("gone"), "[DONE]"), reply,
	})
	code, screen := converse(t, home, project, {}, {"--trust", "--yes", "--base-url", fmt.tprintf("%s/v1", server.url)}, {
		{"\n> ", "ONE\n"}, {"fine", "TWO\n"}, {"fine", "/rewind 2\n"}, {"number or text> ", "2\n"}, {"Back to before", "THREE\n"},
		{"fine", "/rewind 2\n"}, {"number or text> ", "1\n"}, {"Back to before", "/exit\n"},
	})
	server_stop(&server)
	testing.expect(t, code == 0, screen)
	testing.expect(t, os.exists(join(project, "kept")) && !os.exists(join(project, "gone")), screen)
}

// Ctrl-C empties the editor, so the open menu has nothing to act on.
@(test)
full_screen_closes_the_menu_with_the_text :: proc(t: ^testing.T) {
	home, project := make_project(t)
	put(t, join(project, "notes.txt"), "x")
	testing.expect_value(t, trust.remember(home, project), "")
	reply := event_stream(OK_REPLY, "[DONE]")
	server: Fake_Server
	server_start(t, &server, {reply})
	code, screen := converse(t, home, project, {}, {"--base-url", fmt.tprintf("%s/v1", server.url)}, {
		{"ready", "please look at @not"}, {"notes.txt", "\x03\t"}, {"", "/ini"}, {"/init", "\x03\r"}, {"", "ONE\r"}, {"fine", ""}, {"", "\x04"},
	}, 100, full = true)
	requests := server_stop(&server)
	testing.expect(t, code == 0, screen)
	if testing.expect_value(t, len(requests), 1) {
		testing.expect(t, strings.contains(requests[0], `"ONE"`), requests[0])
	}
}

// The one used last comes first, and a first prompt with much text is found too.
@(test)
sessions_are_listed_by_their_last_use :: proc(t: ^testing.T) {
	home := make_dir(t)
	folder := join(home, ".local/share/openvoid/sessions")
	testing.expect_value(t, os.mkdir_all(folder), nil)
	START :: `{"type":"start","workspace":"/w"}` + "\n" + `{"type":"message","role":"user","content":"`
	put(t, join(folder, "20260102T000000Z-1.jsonl"), strings.concatenate({START, "newer\"}\n"}, context.temp_allocator))
	put(t, join(folder, "20260101T000000Z-1.jsonl"), strings.concatenate({START, strings.repeat("long ", 80000, context.temp_allocator), "\"}\n"}, context.temp_allocator))
	past := time.time_add(time.now(), -time.Hour)
	testing.expect_value(t, os.change_times(join(folder, "20260102T000000Z-1.jsonl"), past, past), nil)
	all := session.list(home, "/w", 10, context.temp_allocator)
	if testing.expect_value(t, len(all), 2) {
		testing.expect(t, strings.has_prefix(all[0].title, "long long") && len(all[0].title) == 300, all[0].title)
		testing.expect_value(t, all[1].title, "newer")
	}
}

@(test)
repl_commands_work :: proc(t: ^testing.T) {
	home, project := make_project(t)
	put(t, join(project, "f"), "old")
	WRITE :: `{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"write_file","arguments":"{\"path\":\"f\",\"content\":\"new\"}"}}]},"finish_reason":"tool_calls"}]}`
	reply := event_stream(OK_REPLY, "[DONE]")
	server: Fake_Server
	server_start(t, &server, {event_stream(WRITE, "[DONE]"), reply, event_stream(WRITE, "[DONE]"), reply})
	code, screen := converse(t, home, project, {}, {"--trust", "--yes", "--base-url", fmt.tprintf("%s/v1", server.url)}, {
		{"\n> ", "/nonsense\n"}, {"Unknown command", "/status\n"}, {"Context:", "write \\\n"}, {"  ", "it\n"},
		{"fine", "/undo\n"}, {"Restored", "/plan\n"}, {"plan> ", "again\n"}, {"plan mode", ""}, {"fine", "/clear\n"},
		{"forgotten", "/undo\n"}, {"Nothing to undo", "/help\n"}, {"/compact", "/exit\n"},
	})
	requests := server_stop(&server)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, get(join(project, "f")), "old")
	if testing.expect(t, len(requests) == 4, screen) {
		testing.expect(t, strings.contains(requests[0], `write \nit`), requests[0])
		testing.expect(t, strings.contains(requests[2], "took back your last edits") && strings.contains(requests[2], "Plan mode is on"), requests[2])
	}
}

@(test)
agent_asks_a_helper_that_can_only_read :: proc(t: ^testing.T) {
	root := make_dir(t)
	put(t, join(root, "f"), "42")
	gate := permissions.Gate{root = root, assume_yes = true}
	script := Script{replies = {
		tool_reply({{"1", "explore", `{"question":"what is in f?"}`}}),
		tool_reply({{"2", "write_file", `{"path":"g","content":"x"}`}, {"3", "read_file", `{"path":"f"}`}}),
		{role = .Assistant, content = " f holds 42 "},
		{role = .Assistant, content = "done"},
	}}
	options := agent.Options{model = scripted(&script), gate = &gate}
	helpers := agent.Helpers{options = &options}
	external := []tools.External{agent.helpers(&helpers, context.temp_allocator)}
	options.external = external
	a: agent.Agent
	agent.init(&a, options)
	defer agent.destroy(&a)
	testing.expect_value(t, agent.run(&a, "go").kind, provider.Error_Kind.None)
	testing.expect_value(t, script.calls, 4)
	// system, prompt, call, answer of the helper, reply
	if testing.expect_value(t, len(a.history), 5) {
		testing.expect_value(t, a.history[3].content, "f holds 42")
	}
	testing.expect(t, !os.exists(join(root, "g")), "the helper wrote a file")
	testing.expect(t, !gate.read_only)
}

@(test)
program_gives_the_model_its_thoughts_back :: proc(t: ^testing.T) {
	Case :: struct {
		first, second, name, other: string,
	}
	for each in ([]Case {
		{`"reasoning_content":"first "`, `"reasoning_content":"thought"`, "reasoning_content", "reasoning"},
		{`"content":"","reasoning":"first "`, `"content":"","reasoning":"thought"`, "reasoning", "reasoning_content"},
		{`"reasoning":"first ","reasoning_content":"first "`, `"reasoning":"thought","reasoning_content":"thought"`, "reasoning_content", "reasoning"},
	}) {
		home, project := make_project(t)
		server: Fake_Server
		server_start(t, &server, {
			event_stream(
				`{"choices":[{"delta":{"role":"assistant","reasoning":null}}]}`,
				fmt.tprintf(`{{"choices":[{{"delta":{{%s}}}}]}}`, each.first),
				fmt.tprintf(`{{"choices":[{{"delta":{{%s}}}}]}}`, each.second),
				`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"list_dir","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}`, "[DONE]"),
			event_stream(OK_REPLY, "[DONE]"),
		})
		code, stdout, stderr := run_program(t, home, project, {}, {"--base-url", fmt.tprintf("%s/v1", server.url), "--trust", "run", "go"})
		requests := server_stop(&server)
		testing.expect(t, code == 0 && !strings.contains(stdout, "thought"), stderr)
		if testing.expect_value(t, len(requests), 2) {
			testing.expect(t, !strings.contains(requests[0], `"reasoning`))
			testing.expect_value(t, strings.count(requests[1], fmt.tprintf(`"%s":"first thought"`, each.name)), 1)
			testing.expect(t, !strings.contains(requests[1], fmt.tprintf(`"%s"`, each.other)), requests[1])
		}
	}
}
