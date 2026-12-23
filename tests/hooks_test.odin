package tests

import "core:os"
import "core:strings"
import "core:testing"

import "../src/agent"
import "../src/hooks"
import "../src/permissions"
import "../src/provider"
import "../src/undo"

@(private = "file")
load :: proc(t: ^testing.T, content: string) -> ([]hooks.Hook, string) {
	home := make_dir(t)
	testing.expect_value(t, os.mkdir_all(join(home, ".config/openvoid")), nil)
	put(t, join(home, ".config/openvoid/hooks.json"), content)
	return hooks.load_config(home, context.temp_allocator)
}

@(test)
hooks_config_is_checked :: proc(t: ^testing.T) {
	none, no_problem := hooks.load_config(make_dir(t), context.temp_allocator)
	testing.expect(t, none == nil && no_problem == "")

	list, problem := load(t, `{"hooks":[{"event":"finish","command":"x"},{"event":"after_tool","command":"y","tools":["a*"],"timeout":5,"sandbox":false}]}`)
	testing.expect_value(t, problem, "")
	if testing.expect_value(t, len(list), 2) {
		testing.expect(t, list[0].event == .Finish && list[0].sandbox && list[0].timeout == 60)
		testing.expect(t, list[1].event == .After_Tool && !list[1].sandbox && list[1].timeout == 5 && list[1].tools[0] == "a*")
	}
	for bad in ([]string{
		`[]`, `{"hooks":{}}`, `{"hooks":[1]}`, `{"hooks":[{"event":"finish"}]}`, `{"hooks":[{"command":"x"}]}`,
		`{"hooks":[{"event":"stop","command":"x"}]}`, `{"hooks":[{"event":"finish","command":"x","tools":["a"]}]}`,
		`{"hooks":[{"event":"finish","command":"x","timeout":0}]}`, `{"hooks":[{"event":"finish","command":"x","timout":1}]}`,
		`{"hooks":[{"event":"before_tool","command":"x","tools":"a"}]}`, `{"hooks":[{"event":"finish","command":" "}]}`,
	}) {
		_, problem = load(t, bad)
		testing.expectf(t, problem != "", "accepted %s", bad)
	}
}

@(test)
hooks_run_around_tools :: proc(t: ^testing.T) {
	root := make_dir(t)
	journal: undo.Journal
	gate := permissions.Gate{root = root, assume_yes = true, isolation = .Disabled, changed = undo.record, changed_data = &journal}
	defer undo.destroy(&journal)
	undo.begin_prompt(&journal)
	list := []hooks.Hook {
		{event = .Before_Tool, tools = {"write_*"}, command = "if grep -q FORBIDDEN; then echo not this; exit 1; fi", timeout = 5},
		{event = .After_Tool, tools = {"write_file"}, command = `cat > seen; echo formatted > f; echo said`, timeout = 5},
		{event = .After_Tool, tools = {"list_dir"}, command = "exit 4", timeout = 5},
	}
	script := Script{replies = {
		tool_reply({
			{"1", "write_file", `{"path":"g","content":"FORBIDDEN"}`}, {"2", "write_file", `{"path":"f","content":"raw"}`},
			{"3", "read_file", `{"path":"f"}`}, {"4", "list_dir", `{"path":"none"}`}, {"5", "list_dir", `{"path":"."}`},
		}),
		{role = .Assistant, content = "done"},
	}}
	a: agent.Agent
	agent.init(&a, {model = scripted(&script), gate = &gate, hooks = list})
	defer agent.destroy(&a)
	testing.expect_value(t, agent.run(&a, "go").kind, provider.Error_Kind.None)

	testing.expect(t, strings.contains(a.history[3].content, "stopped this call: not this"), a.history[3].content)
	testing.expect(t, a.history[3].failed && !os.exists(join(root, "g")))
	text := a.history[4].content
	testing.expect(t, strings.contains(text, "]\nsaid") && strings.contains(text, "read it again"), text)
	testing.expect_value(t, a.history[5].content, "formatted\n")
	testing.expect(t, !strings.contains(a.history[6].content, "hook"), "ran after a failure")
	testing.expect(t, strings.contains(a.history[7].content, "[FAILURE of the user's hook `exit 4`]\nexit code: 4"), a.history[7].content)
	seen := get(join(root, "seen"))
	testing.expect(t, strings.contains(seen, `"event":"after_tool"`) && strings.contains(seen, `"path":"f"`) && strings.contains(seen, `"result":"`), seen)

	// The formatter's change does not get in the way of /undo.
	for outcome in undo.undo_last(&journal) {
		testing.expect_value(t, outcome.problem, "")
	}
	testing.expect(t, !os.exists(join(root, "f")), "undo left the file")
}

@(test)
hooks_that_cannot_run_refuse :: proc(t: ^testing.T) {
	gate := permissions.Gate{root = make_dir(t), isolation = .Unavailable}
	call := provider.Tool_Call{"1", "list_dir", "{}"}
	hook := []hooks.Hook{{event = .Before_Tool, command = "true", timeout = 5, sandbox = true}}
	_, refused := hooks.before_tool(hook, &gate, call)
	testing.expect(t, refused, "ran without the sandbox")
	hook[0].sandbox = false
	_, refused = hooks.before_tool(hook, &gate, call)
	testing.expect(t, !refused)
	hook[0].command, hook[0].timeout = "sleep 20", 1
	_, refused = hooks.before_tool(hook, &gate, call)
	testing.expect(t, refused, "a guard that hangs let the call pass")
}

@(test)
hooks_send_the_model_back_to_work :: proc(t: ^testing.T) {
	root := make_dir(t)
	gate := permissions.Gate{root = root, assume_yes = true}
	list := []hooks.Hook{{event = .Finish, command = "echo run >> runs; test -e ok || { echo no ok file; false; }", timeout = 5}}
	script := Script{replies = {
		{role = .Assistant, content = "just an answer"},
	}}
	a: agent.Agent
	agent.init(&a, {model = scripted(&script), gate = &gate, hooks = list})
	defer agent.destroy(&a)
	agent.run(&a, "question")
	testing.expect(t, !os.exists(join(root, "runs")), "ran although nothing was done")

	script.replies = {
		tool_reply({{"1", "write_file", `{"path":"x","content":""}`}}), {role = .Assistant, content = "done"},
		tool_reply({{"2", "write_file", `{"path":"ok","content":""}`}}), {role = .Assistant, content = "really done"},
	}
	script.calls = 0
	testing.expect_value(t, agent.run(&a, "work").kind, provider.Error_Kind.None)
	testing.expect_value(t, script.calls, 4)
	testing.expect_value(t, get(join(root, "runs")), "run\nrun\n")

	// Not forever.
	testing.expect_value(t, os.remove(join(root, "ok")), nil)
	script.replies = {tool_reply({{"3", "write_file", `{"path":"x","content":"1"}`}}), {role = .Assistant, content = "done"}}
	script.calls = 0
	err := agent.run(&a, "work")
	testing.expect(t, err.kind == .Failed && strings.contains(err.message, "no ok file"), err.message)
	testing.expect_value(t, script.calls, 5)
}
