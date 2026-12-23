package main

import "core:fmt"
import "core:strings"

import "agent"
import "interrupt"
import "mcp"
import "permissions"
import "skills"
import "textutil"
import "undo"

REPL_HELP :: `/help     this list
/plan     plan mode on or off: look and think, but change nothing
/undo     take back the file edits of the last prompt that made any
/compact  replace the conversation with a summary, to free context
/clear    forget the conversation
/status   model, context, workspace and protections
/skills   skills; /name uses one
/mcp      MCP servers and their tools
/exit     quit (also Ctrl-D)
Ctrl-C stops a reply. End a line with \ to go on in the next one.`

// Reads prompts until /exit or end of input. Errors do not end the session.
repl :: proc(a: ^agent.Agent, ui: ^UI, journal: ^undo.Journal, hub: ^mcp.Hub, library: ^skills.Library, model: string) -> int {
	ui_banner(ui)
	if ui.can_ask {
		fmt.eprintfln("OpenVoid %s, model %s, workspace %s\n/help lists the commands, /exit quits.", VERSION, model, textutil.printable_line(a.gate.root, context.temp_allocator))
	}
	for {
		free_all(context.temp_allocator)
		if ui.can_ask {
			fmt.eprint("\nplan> " if a.gate.read_only else "\n> ")
		}
		line, ok := read_prompt(ui)
		if !ok {
			if ui.can_ask {
				fmt.eprintln()
			}
			return EXIT_INTERRUPTED if interrupt.requested() else 0
		}
		switch line {
		case "":
			continue
		case "/exit", "/quit":
			return 0
		case "/help":
			fmt.eprintln(REPL_HELP)
		case "/plan":
			a.gate.read_only = !a.gate.read_only
			fmt.eprintln("Plan mode is on: no file is changed and no command runs." if a.gate.read_only else "Plan mode is off.")
		case "/skills":
			show_skills(library)
		case "/mcp":
			show_servers(hub)
		case "/undo":
			show_undo(a, journal)
		case "/clear":
			agent.clear_history(a)
			fmt.eprintln("The conversation is forgotten. Files stay as they are.")
		case "/compact":
			before := agent.context_used(a)
			if err := agent.compact(a); err.kind != .None {
				ui_error(ui, err.message)
			} else {
				fmt.eprintfln("Context: about %d tokens before, %d now.", before, agent.context_used(a))
			}
			interrupt.reset()
		case "/status":
			show_status(a, model)
		case:
			if prompt, is_skill := skills.expand(library, line, context.temp_allocator); is_skill {
				line = prompt
			} else if line[0] == '/' && !strings.contains_any(line[1:], "/ \n") {
				// A path such as /etc/hosts is no command.
				fmt.eprintfln("Unknown command %s; /help lists them.", textutil.printable_line(line, context.temp_allocator))
				continue
			}
			undo.begin_prompt(journal)
			prompt_once(a, ui, line)
			interrupt.reset()
		}
	}
}

// One prompt, which may go over several lines.
@(private = "file")
read_prompt :: proc(ui: ^UI) -> (text: string, ok: bool) {
	b := strings.builder_make(context.temp_allocator)
	for {
		line := read_line(context.temp_allocator) or_return
		if !strings.has_suffix(line, "\\") {
			strings.write_string(&b, line)
			return strings.trim_space(strings.to_string(b)), true
		}
		strings.write_string(&b, line[:len(line) - 1])
		strings.write_byte(&b, '\n')
		if ui.can_ask {
			fmt.eprint("  ")
		}
	}
}

@(private = "file")
show_undo :: proc(a: ^agent.Agent, journal: ^undo.Journal) {
	outcomes := undo.undo_last(journal)
	if len(outcomes) == 0 {
		fmt.eprintln("Nothing to undo. Changes made by commands are not recorded.")
		return
	}
	b := strings.builder_make(context.temp_allocator)
	for outcome in outcomes {
		name := textutil.printable_line(outcome.path, context.temp_allocator)
		if outcome.problem == "" {
			fmt.eprintfln("Restored %s", name)
			fmt.sbprintf(&b, "\n%s", outcome.path)
		} else {
			fmt.eprintfln("Left alone: %s %s", name, outcome.problem)
		}
	}
	if strings.builder_len(b) > 0 {
		// Otherwise the model goes on as if its edits were still there.
		agent.tell(a, fmt.tprintf("(The user took back your last edits. These files are as they were before:%s)", strings.to_string(b)))
	}
}

@(private = "file")
show_skills :: proc(library: ^skills.Library) {
	if len(library.skills) == 0 {
		fmt.eprintln("No skills. They are folders with a SKILL.md in ~/.config/openvoid/skills or .agents/skills.")
	}
	for skill in library.skills {
		fmt.eprintfln("/%s  %s", skill.name, textutil.printable_line(skill.description, context.temp_allocator))
	}
}

@(private = "file")
show_servers :: proc(hub: ^mcp.Hub) {
	if len(hub.servers) == 0 {
		fmt.eprintln("No MCP servers are running. They are set up in ~/.config/openvoid/mcp.json.")
	}
	for &server in hub.servers {
		fmt.eprintfln("%s: %s", server.name, fmt.tprintf("%d tools", server.tool_count) if server.alive else "stopped")
		for tool in hub.tools {
			if tool.server == &server {
				fmt.eprintfln("  %s%s", tool.name, "" if !tool.free else "  (runs without asking)")
			}
		}
	}
}

@(private = "file")
show_status :: proc(a: ^agent.Agent, model: string) {
	used := agent.context_used(a)
	fmt.eprintfln("Model:     %s", model)
	fmt.eprintfln("Context:   about %d of %d tokens (%d%%), shortened at %d%%", used, a.context_tokens, used * 100 / a.context_tokens, agent.COMPACT_PERCENT)
	fmt.eprintfln("Workspace: %s", textutil.printable_line(a.gate.root, context.temp_allocator))
	commands: string
	switch a.gate.isolation {
	case .Sandboxed:   commands = "in the sandbox"
	case .Unavailable: commands = "without a sandbox, each needs approval"
	case .Disabled:    commands = "without a sandbox"
	}
	fmt.eprintfln("Commands:  %s", commands)
	fmt.eprintfln("Approval:  %s", "not possible (plan mode)" if a.gate.read_only else "only for risky actions (--yes)" if a.gate.assume_yes else permissions_text(a.gate))
}

@(private = "file")
permissions_text :: proc(gate: ^permissions.Gate) -> string {
	return "for every edit and command" if gate.interactive else "no terminal to ask on"
}
