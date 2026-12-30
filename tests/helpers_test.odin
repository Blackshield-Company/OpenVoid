package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "../src/agent"
import "../src/permissions"
import "../src/provider"
import "../src/skills"
import "../src/tools"

// A model whose helpers only answer once two of them ask at the same time.
@(private = "file")
Meeting :: struct {
	script: Script,
	mutex:  sync.Mutex,
	here:   int,
	most:   int,
	freed:  int,
}

@(private = "file")
meeting_model :: proc(m: ^Meeting) -> provider.Provider {
	main_model := scripted(&m.script)
	return {data = m, complete = proc(data: rawptr, request: provider.Request, sink: provider.Sink, allocator := context.allocator) -> (provider.Message, provider.Error) {
		m := (^Meeting)(data)
		inner := scripted(&m.script)
		return inner.complete(inner.data, request, sink, allocator)
	}, context_tokens = main_model.context_tokens, branch = proc(data: rawptr, name: string) -> (provider.Provider, bool) {
		if name != "" {
			return {}, false // no such model: the one of the session is used
		}
		return {data = data, complete = proc(data: rawptr, request: provider.Request, _: provider.Sink, allocator := context.allocator) -> (provider.Message, provider.Error) {
			m := (^Meeting)(data)
			{
				sync.guard(&m.mutex)
				m.here += 1
				m.most = max(m.most, m.here)
			}
			for start := time.tick_now(); time.tick_since(start) < 3 * time.Second; {
				sync.lock(&m.mutex)
				both := m.most >= 2
				sync.unlock(&m.mutex)
				if both {
					break
				}
				time.sleep(time.Millisecond)
			}
			question := request.messages[len(request.messages) - 1].content
			reply := provider.Message{role = .Assistant, content = fmt.aprintf("answer to %s", question, allocator = allocator), usage = {input = 7, output = 1}}
			time.sleep(20 * time.Millisecond)
			sync.guard(&m.mutex)
			m.here -= 1
			return reply, {}
		}, destroy = proc(data: rawptr) {
			(^Meeting)(data).freed += 1
		}}, true
	}}
}

@(test)
helpers_work_at_the_same_time :: proc(t: ^testing.T) {
	root := make_dir(t)
	gate := permissions.Gate{root = root}
	m := Meeting{script = {replies = {
		tool_reply({{"1", "explore", `{"question":"A?"}`}, {"2", "agent", `{"name":"scout","task":"B?"}`}, {"3", "explore", `{}`}, {"4", "list_dir", `{"path":"."}`}}),
		{role = .Assistant, content = "done"},
	}}}
	tokens := 0
	options := agent.Options{model = meeting_model(&m), gate = &gate, observer = {data = &tokens, usage = proc(data: rawptr, usage: provider.Usage, _: string) {
		(^int)(data)^ += usage.input
	}}}
	helpers := agent.Helpers{options = &options, own = {{name = "scout", instructions = "look", model = "unknown", tools = {"read_file"}}}}
	options.external = {agent.helpers(&helpers, context.temp_allocator)}
	a: agent.Agent
	agent.init(&a, options)
	defer agent.destroy(&a)
	testing.expect_value(t, agent.run(&a, "go").kind, provider.Error_Kind.None)
	testing.expect_value(t, m.most, 2)
	testing.expect_value(t, m.freed, 2)
	testing.expect_value(t, tokens, 14)
	if testing.expect_value(t, len(a.history), 8) {
		testing.expect_value(t, a.history[3].content, "answer to A?")
		testing.expect_value(t, a.history[4].content, "answer to B?")
		testing.expect_value(t, a.history[5].content, `error: missing string argument "question"`)
		testing.expect_value(t, a.history[6].tool_call_id, "4")
	}
}

@(test)
own_agents_have_only_their_tools :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, os.mkdir_all(join(home, ".config/openvoid/agents")), nil)
	testing.expect_value(t, os.mkdir_all(join(project, ".claude/agents")), nil)
	put(t, join(home, ".config/openvoid/agents/writer.md"), "---\ndescription: writes\ntools:\n  - Write\n  - Rubbish\nmodel: fast\n---\nWRITE WELL")
	put(t, join(project, ".claude/agents/writer.md"), "---\ndescription: other\n---\nNOT ME")
	put(t, join(project, ".claude/agents/all.md"), "---\ndescription: \"all of it\"\n---\nDO")
	put(t, join(project, ".claude/agents/table.md"), "---\ndescription: x\ntools:\n  write: false\n---\nDO")
	put(t, join(project, ".claude/agents/careful.md"), "---\ndescription: x\ndisallowedTools: Write, Edit, Bash(rm *)\n---\nDO")
	put(t, join(project, ".claude/agents/both.md"), "---\ndescription: x\ntools: Read, Bash\ndisallowedTools:\n  - Bash\n---\nDO")
	put(t, join(project, ".claude/agents/marked.md"), "\ufeff---\ndescription: x\ntools: Read\n---\nDO")
	gate := permissions.Gate{root = project, home = home, assume_yes = true}
	library := skills.load(&gate, home, context.temp_allocator)
	testing.expect_value(t, len(library.agents), 6)
	for own in library.agents {
		switch own.name {
		case "writer":
			testing.expect(t, own.instructions == "WRITE WELL" && own.model == "fast" && !own.every_tool && len(own.tools) == 1)
		case "all":
			testing.expect(t, own.every_tool && own.description == "all of it")
		case "careful":
			testing.expect_value(t, strings.join(own.tools, " ", context.temp_allocator), "read_file list_dir grep glob web_fetch")
			testing.expect(t, !own.every_tool)
		case "both":
			testing.expect_value(t, strings.join(own.tools, " ", context.temp_allocator), "read_file")
		case "marked":
			testing.expect(t, own.instructions == "DO" && !own.every_tool && len(own.tools) == 1)
		case "table":
			testing.expect(t, !own.every_tool && len(own.tools) == 0)
		}
	}

	script := Script{replies = {
		tool_reply({{"1", "agent", `{"name":"writer","task":"do it"}`}}),
		tool_reply({{"2", "write_file", `{"path":"g","content":"x"}`}, {"3", "run_command", `{"command":"touch h"}`}, {"4", "agent", `{"name":"all","task":"more"}`}}),
		{role = .Assistant, content = "written"},
		{role = .Assistant, content = "done"},
	}}
	options := agent.Options{model = scripted(&script), gate = &gate}
	helpers := agent.Helpers{options = &options, own = library.agents}
	options.external = {agent.helpers(&helpers, context.temp_allocator)}
	a: agent.Agent
	agent.init(&a, options)
	defer agent.destroy(&a)
	testing.expect_value(t, agent.run(&a, "go").kind, provider.Error_Kind.None)
	testing.expect_value(t, script.calls, 4)
	testing.expect(t, os.exists(join(project, "g")))
	testing.expect(t, !os.exists(join(project, "h")), "it ran a command")
}

@(test)
background_commands :: proc(t: ^testing.T) {
	root := make_dir(t)
	gate := permissions.Gate{root = root, assume_yes = true, isolation = .Disabled}
	jobs := tools.Jobs{gate = &gate}
	source := tools.jobs_external(&jobs)
	run :: proc(source: tools.External, name, arguments: string) -> string {
		return source.call(source.data, name, arguments, context.temp_allocator).output
	}
	testing.expect_value(t, run(source, "start_command", `{"command":"echo one; exit 3"}`), "started, id 1")
	testing.expect(t, strings.contains(run(source, "read_command", `{"id":1,"wait":5}`), "one"))
	testing.expect_value(t, run(source, "start_command", `{"command":"echo $$ > pid; sleep 1000 & sleep 1000"}`), "started, id 2")
	testing.expect_value(t, run(source, "read_command", `{"id":2}`), "still running\nno new output")
	testing.expect_value(t, run(source, "read_command", `{"id":2,"wait":0}`), "still running\nno new output")
	testing.expect_value(t, run(source, "read_command", `{"id":3}`), "there is no background command with that id")
	testing.expect_value(t, run(source, "stop_command", `{"id":2}`), "ended, exit code: 9\nno new output")

	// More output than is kept.
	run(source, "start_command", `{"command":"seq 100000"}`)
	time.sleep(500 * time.Millisecond)
	output := run(source, "read_command", `{"id":3,"wait":5}`)
	testing.expect(t, strings.contains(output, "bytes left out]") && strings.has_suffix(output, "100000\n") && len(output) < 60_000)

	// They end with OpenVoid.
	run(source, "start_command", `{"command":"sleep 1000"}`)
	pid := jobs.list[3].process.pid
	start := time.tick_now()
	tools.jobs_destroy(&jobs)
	testing.expect(t, time.tick_since(start) < 2 * time.Second)
	testing.expect(t, !os.exists(fmt.tprintf("/proc/%d", pid)))

	// Also when they have only just been started.
	for _ in 0 ..< 20 {
		run(source, "start_command", `{"command":"sleep 1000"}`)
		tools.jobs_destroy(&jobs)
	}

	// The same rules as for other commands.
	gate.read_only = true
	testing.expect(t, strings.contains(run(source, "start_command", `{"command":"touch x"}`), "plan mode"))
	gate.read_only = false
	gate.rules = make([dynamic]permissions.Rule, context.temp_allocator)
	append(&gate.rules, permissions.parse_rule(.Deny, "run_command:touch *"))
	testing.expect(t, strings.contains(run(source, "start_command", `{"command":"touch x"}`), "forbids"))
	testing.expect(t, !os.exists(join(root, "x")))
	delete(jobs.list)
}
