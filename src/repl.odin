package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import "agent"
import "config"
import "images"
import "interrupt"
import "mcp"
import "models"
import "notes"
import "permissions"
import "provider"
import "skills"
import "textutil"
import "tools"
import "tui"
import "undo"

REPL_HELP :: `/help     this list
/plan     plan mode on or off: look and think, but change nothing
/edits    change files without asking, on or off
/auto     auto mode on or off: only risky actions ask
/undo     take back the file edits of the last prompt that made any
/model    list the models; /model NAME takes another one
/effort   /effort high: low, medium, high, xhigh, max or default
/compact  replace the conversation with a summary, to free context
/clear    forget the conversation
/rewind   list your prompts; /rewind NUMBER goes back to before one, also in the files
/resume   list the sessions of this folder; /resume NUMBER switches to one
/fork     go on in a copy of this session
/name     /name TEXT names this session
/export   write the conversation to a Markdown file; /export FILE chooses it
/usage    tokens used so far, by model
/status   model, context, workspace and protections
/init     let the model write or improve AGENTS.md for this project
/review   let the model look for mistakes in your changes; /review TEXT says which, such as main..HEAD
/notes    what OpenVoid remembers about this project; /notes add TEXT, /notes remove NUMBER
/skills   skills, your own commands (/name uses one) and your own agents
/mcp      MCP servers and their tools
/loop     /loop 10m TEXT repeats a prompt while the full screen is open; /loop stop ends that
/jobs     commands in the background; /jobs stop NUMBER ends one
/copy     copy the last answer to the clipboard
/theme    the colors of the full screen; /theme NAME takes another one
/paste    show the model the picture in the clipboard, with your next prompt
/exit     quit (also Ctrl-D)
!command  run a command yourself; the model sees its output with your next prompt
@path     add a file, a folder or a picture to the prompt
Ctrl-C stops a reply. End a line with \ to go on in the next one.`

INIT_PROMPT :: "Write an AGENTS.md at the top of this project: what a coding agent has to know before it works here. " +
	"First look at the project: its files, build and test setup, and existing instructions such as CLAUDE.md, CONTRIBUTING.md or a README. " +
	"Include the commands to build, test, check and run a single test, as they really are here; how the code is organized, where that needs " +
	"several files to see; and rules and traps that are not obvious. Leave out what any developer knows, long lists of files, and everything " +
	"you did not verify. Keep it under 60 lines. If there is an AGENTS.md already, improve it and keep what is still right."

REVIEW_PROMPT :: "Review changes to this project and change nothing yourself. What to review: %s.\n" +
	"Read the changes with git, then as much of the code around them as you need to judge them. Look for mistakes that matter: wrong results, " +
	"crashes, broken callers, lost data, security holes, missing error handling, tests that do not test what they claim. Check each suspicion " +
	"in the code before you report it, and leave out matters of taste. List what you found, the worst first, each with file and line, " +
	"what goes wrong and when, and how to fix it. If you found nothing, say so, and say what you did not check."

OWN_COMMAND_TIME :: 10 * time.Minute

// What the commands of an interactive session work on.
Interactive :: struct {
	agent:   ^agent.Agent,
	ui:      ^UI,
	journal: ^undo.Journal,
	hub:     ^mcp.Hub,
	library: ^skills.Library,
	models:  ^models.Models,
	jobs:    ^tools.Jobs,
	book:    ^notes.Book,
	home:    string,
	marks:   [dynamic]Mark,
	listed:  [dynamic]string, // ids that /resume showed last, for its numbers
	images:  []provider.Image, // of the prompt that `run_line` returned; in the temp allocator
	reshow:  bool,   // a command replaced the conversation; the screen should follow
	draft:   string, // a command gives this prompt back; in the temp allocator
}

Line_Action :: enum {
	Done, // `said` is the answer
	Exit,
	Prompt, // `prompt` goes to the model
}

// Reads prompts until /exit or end of input. Errors do not end the session.
repl :: proc(s: ^Interactive) -> int {
	ui, a := s.ui, s.agent
	ui_banner(ui)
	if ui.can_ask {
		fmt.eprintfln("OpenVoid %s, model %s, workspace %s\n/help lists the commands, /exit quits.", VERSION, models.label(models.current(s.models)), textutil.printable_line(a.gate.root, context.temp_allocator))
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
		if line == "" {
			continue
		}
		action, said, prompt := run_line(s, line)
		if said != "" {
			fmt.eprintln(said)
		}
		if s.draft != "" {
			state: textutil.Strip_State
			fmt.eprintfln("The prompt was:\n%s", textutil.strip_controls(&state, s.draft, context.temp_allocator))
		}
		s.draft, s.reshow = "", false
		switch action {
		case .Done:
		case .Exit:
			return 0
		case .Prompt:
			report(ui, ask_model(s, prompt, line))
		}
		interrupt.reset()
	}
}

// Runs a command, or finds out what to send to the model. The texts are in the
// temp allocator.
run_line :: proc(s: ^Interactive, line: string) -> (action: Line_Action, said, prompt: string) {
	b := strings.builder_make(context.temp_allocator)
	a := s.agent
	if len(line) > 1 && line[0] == '!' {
		return .Done, run_own_command(s, strings.trim_space(line[1:])), ""
	}
	command, _, argument := strings.partition(line, " ")
	argument = strings.trim_space(argument)
	switch command {
	case "/model":
		switch_model(&b, s, argument)
		return .Done, strings.trim_right(strings.to_string(b), "\n"), ""
	case "/effort":
		problem := models.set_effort(s.models, "" if argument == "default" else argument) if argument != "" else ""
		effort := models.current(s.models).effort
		return .Done, problem if problem != "" else fmt.tprintf("Effort: %s", effort if effort != "" else "default of the model"), ""
	case "/jobs":   return .Done, jobs_command(s, argument), ""
	case "/notes":  return .Done, notes_command(s, argument), ""
	case "/resume": return .Done, resume_command(s, argument), ""
	case "/rewind": return .Done, rewind_command(s, argument), ""
	case "/export": return .Done, export_command(s, argument), ""
	case "/loop":   return .Done, "/loop works only in the full screen.", ""
	case "/theme":  return .Done, theme_command(s.home, argument), ""
	case "/review":
		what := argument if argument != "" else "everything that is not committed, new files too; if there is nothing, the last commit"
		return .Prompt, "", fmt.tprintf(REVIEW_PROMPT, what)
	case "/name":   return .Done, name_command(s, argument), ""
	}
	switch line {
	case "/exit", "/quit":
		return .Exit, "", ""
	case "/help":
		strings.write_string(&b, REPL_HELP)
	case "/plan":
		a.gate.read_only = !a.gate.read_only
		strings.write_string(&b, "Plan mode is on: no file is changed and no command runs." if a.gate.read_only else "Plan mode is off, and auto mode is on." if a.gate.assume_yes && !a.gate.full_access else "Plan mode is off.")
	case "/edits":
		// From auto mode it goes back to asking before commands.
		a.gate.accept_edits = a.gate.assume_yes || !a.gate.accept_edits
		a.gate.assume_yes = false
		strings.write_string(&b, "Files are changed without asking. Commands still need approval." if a.gate.accept_edits else "Edits need approval again.")
	case "/auto":
		if !a.gate.full_access {
			a.gate.assume_yes, a.gate.accept_edits = !a.gate.assume_yes, false
			a.gate.read_only &&= !a.gate.assume_yes // turning it on ends plan mode
		}
		strings.write_string(&b, auto_text(a.gate))
	case "/mode": // Shift-Tab: ask, accept edits, auto, plan
		switch {
		case a.gate.read_only:    a.gate.read_only, a.gate.assume_yes, a.gate.accept_edits = false, false, false
		case a.gate.full_access:  a.gate.read_only = true // the others change nothing then
		case a.gate.assume_yes:   a.gate.read_only, a.gate.assume_yes, a.gate.accept_edits = true, false, false
		case a.gate.accept_edits: a.gate.assume_yes, a.gate.accept_edits = true, false
		case:                     a.gate.accept_edits = true
		}
	case "/skills":
		show_skills(&b, s.library)
	case "/mcp":
		show_servers(&b, s.hub)
	case "/undo":
		show_undo(&b, a, s.journal)
	case "/paste":
		strings.write_string(&b, paste_command(s))
	case "/copy":
		strings.write_string(&b, copy_command(s))
	case "/init":
		return .Prompt, "", INIT_PROMPT
	case "/fork":
		strings.write_string(&b, fork_command(s))
	case "/usage":
		strings.write_string(&b, usage_command(s))
	case "/clear":
		agent.clear_history(a)
		s.reshow = true
		strings.write_string(&b, "The conversation is forgotten. Files stay as they are.")
	case "/compact":
		before := agent.context_used(a)
		if err := agent.compact(a); err.kind != .None {
			ui_error(s.ui, err.message)
		} else {
			fmt.sbprintf(&b, "Context: about %d tokens before, %d now.", before, agent.context_used(a))
		}
	case "/status":
		show_status(&b, a, models.current(s.models))
	case:
		expanded, is_skill := skills.expand(s.library, line, context.temp_allocator)
		if is_skill {
			prompt, s.images = agent.attach(a.gate, expanded, context.temp_allocator)
			return .Prompt, "", prompt
		}
		// Files that a server names in its text are not attached.
		if text, problem, is_prompt := mcp.expand(s.hub, line, context.temp_allocator); is_prompt {
			if problem != "" {
				ui_error(s.ui, problem)
				return .Done, "", ""
			}
			return .Prompt, "", textutil.redact(text, a.secrets, context.temp_allocator)
		}
		// A path such as /etc/hosts is no command.
		if line[0] != '/' || strings.contains_any(line[1:], "/ \n") {
			prompt, s.images = agent.attach(a.gate, line, context.temp_allocator, typed = true)
			return .Prompt, "", prompt
		}
		fmt.sbprintf(&b, "Unknown command %s; /help lists them.", textutil.printable_line(line, context.temp_allocator))
	}
	return .Done, strings.trim_right(strings.to_string(b), "\n"), ""
}

// Runs what the user typed after "!". It needs no approval, but it is contained
// like the commands of the model.
@(private = "file")
run_own_command :: proc(s: ^Interactive, command: string) -> string {
	gate := s.agent.gate
	result := tools.shell(gate.root, command, OWN_COMMAND_TIME, context.temp_allocator, gate.isolation, permissions.wrapper(gate))
	output := textutil.redact(result.output, s.agent.secrets, context.temp_allocator)
	agent.tell(s.agent, fmt.tprintf("(The user ran this command: %s\n%s)", command, output))
	state: textutil.Strip_State
	return textutil.strip_controls(&state, output, context.temp_allocator)
}

@(private = "file")
copy_command :: proc(s: ^Interactive) -> string {
	#reverse for message in s.agent.history {
		if message.role == .Assistant && strings.trim_space(message.content) != "" {
			return "Copied." if tui.copy_text(message.content) else "This cannot be copied here."
		}
	}
	return "There is no answer yet."
}

@(private = "file")
paste_command :: proc(s: ^Interactive) -> string {
	COMMANDS := [?][]string {
		{"/usr/bin/timeout", "5", "wl-paste", "--no-newline", "--type", "image/png"},
		{"/usr/bin/timeout", "5", "xclip", "-selection", "clipboard", "-target", "image/png", "-out"},
	}
	problem := "There is no picture in the clipboard. This needs wl-paste (Wayland) or xclip (X11)."
	for command in COMMANDS {
		state, data, _, err := os.process_exec({command = command}, context.temp_allocator)
		if err != nil || !state.success || len(data) == 0 {
			continue
		}
		image, fault := images.encode(data, context.temp_allocator)
		if fault == "" {
			agent.show(s.agent, image)
			return fmt.tprintf("Your next prompt has this picture: %s", images.describe(image))
		}
		problem = fault
	}
	return problem
}

@(private = "file")
switch_model :: proc(out: ^strings.Builder, s: ^Interactive, name: string) {
	if name != "" {
		if problem := models.select(s.models, name); problem != "" {
			strings.write_string(out, problem)
			return
		}
	}
	now := models.current(s.models)
	fmt.sbprintfln(out, "Model: %s at %s", now.model, now.base_url)
	if name != "" {
		return
	}
	for &choice in s.models.choices {
		if choice.name != "" {
			fmt.sbprintfln(out, "/model %s  %s at %s", choice.name, choice.model, choice.base_url)
		}
	}
	strings.write_string(out, "Any other name is a model of the same server. \"models\" in ~/.config/openvoid/config.json adds more.")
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
show_undo :: proc(out: ^strings.Builder, a: ^agent.Agent, journal: ^undo.Journal) {
	outcomes := undo.undo_last(journal)
	if len(outcomes) == 0 {
		strings.write_string(out, "Nothing to undo. Changes made by commands are not recorded.")
		return
	}
	show_outcomes(out, outcomes)
	b := strings.builder_make(context.temp_allocator)
	for outcome in outcomes {
		if outcome.problem == "" {
			fmt.sbprintf(&b, "\n%s", outcome.path)
		}
	}
	if strings.builder_len(b) > 0 {
		// Otherwise the model goes on as if its edits were still there.
		agent.tell(a, fmt.tprintf("(The user took back your last edits. These files are as they were before:%s)", strings.to_string(b)))
	}
}

@(private = "file")
show_skills :: proc(out: ^strings.Builder, library: ^skills.Library) {
	if len(library.skills) == 0 {
		strings.write_string(out, "No skills. They are folders with a SKILL.md in ~/.config/openvoid/skills or .agents/skills.\n")
	}
	if len(library.commands) == 0 {
		strings.write_string(out, "No commands of your own. They are .md files in ~/.config/openvoid/commands or .agents/commands.\n")
	}
	for command in library.commands {
		fmt.sbprintfln(out, "/%s  %s", command.name, textutil.printable_line(command.description, context.temp_allocator))
	}
	for skill in library.skills {
		fmt.sbprintfln(out, "/%s  %s", skill.name, textutil.printable_line(skill.description, context.temp_allocator))
	}
	for own in library.agents {
		fmt.sbprintfln(out, "agent %s  %s", own.name, textutil.printable_line(own.description, context.temp_allocator))
	}
}

@(private = "file")
notes_command :: proc(s: ^Interactive, argument: string) -> string {
	word, _, rest := strings.partition(argument, " ")
	rest = strings.trim_space(rest)
	switch word {
	case "":
		list, ok := notes.load(s.book)
		if !ok {
			return fmt.tprintf("%s cannot be read or belongs to something else.", s.book.path)
		}
		if len(list) == 0 {
			return "There are no notes about this project. /notes add TEXT makes one."
		}
		b := strings.builder_make(context.temp_allocator)
		for note, i in list {
			fmt.sbprintfln(&b, "%d  %s", i + 1, textutil.printable_line(note, context.temp_allocator))
		}
		fmt.sbprintf(&b, "The model gets them at the start of each session. They are in %s", s.book.path)
		return strings.to_string(b)
	case "add":
		if problem := notes.add(s.book, rest); problem != "" {
			return problem
		}
		agent.tell(s.agent, fmt.tprintf("(The user made a note for all sessions: %s)", rest))
		return "Noted."
	case "remove":
		number, _ := strconv.parse_int(rest, 10)
		if problem := notes.remove(s.book, number); problem != "" {
			return problem
		}
		return "Removed. This session may still know it."
	}
	return "/notes lists them, /notes add TEXT makes one, /notes remove NUMBER removes one."
}

@(private = "file")
jobs_command :: proc(s: ^Interactive, argument: string) -> string {
	if argument != "" {
		word, _, rest := strings.partition(argument, " ")
		number, ok := strconv.parse_int(strings.trim_space(rest), 10)
		if word != "stop" || !ok || number < 1 || number > len(s.jobs.list) {
			return "/jobs stop NUMBER ends a command from the list."
		}
		tools.job_stop(s.jobs.list[number - 1])
		return "Stopped."
	}
	if len(s.jobs.list) == 0 {
		return "No command has been started in the background."
	}
	b := strings.builder_make(context.temp_allocator)
	for job, i in s.jobs.list {
		fmt.sbprintfln(&b, "%d  %s", i + 1, textutil.printable_line(tools.job_line(job), context.temp_allocator))
	}
	return strings.trim_right(strings.to_string(b), "\n")
}

@(private = "file")
show_servers :: proc(out: ^strings.Builder, hub: ^mcp.Hub) {
	if len(hub.servers) == 0 {
		strings.write_string(out, "No MCP servers are running. They are set up in ~/.config/openvoid/mcp.json.")
	}
	for &server in hub.servers {
		fmt.sbprintfln(out, "%s: %s", server.name, fmt.tprintf("%d tools", server.tool_count) if server.alive else "stopped")
		for tool in hub.tools {
			if tool.server == &server {
				fmt.sbprintfln(out, "  %s%s", tool.name, "" if !tool.free else "  (runs without asking)")
			}
		}
		for &prompt in hub.prompts {
			if prompt.server == &server {
				fmt.sbprintfln(out, "  %s", textutil.printable_line(mcp.usage(&prompt), context.temp_allocator))
			}
		}
	}
}

@(private = "file")
show_status :: proc(out: ^strings.Builder, a: ^agent.Agent, model: ^config.Choice) {
	used := agent.context_used(a)
	fmt.sbprintfln(out, "Model:     %s at %s%s", model.model, model.base_url, fmt.tprintf(", effort %s", model.effort) if model.effort != "" else "")
	limit := agent.context_limit(a)
	fmt.sbprintfln(out, "Context:   about %d of %d tokens (%d%%), shortened at %d%%", used, limit, used * 100 / limit, agent.COMPACT_PERCENT)
	fmt.sbprintfln(out, "Workspace: %s", textutil.printable_line(a.gate.root, context.temp_allocator))
	commands: string
	switch a.gate.isolation {
	case .Sandboxed:   commands = "in the sandbox"
	case .Unavailable: commands = "without a sandbox, each needs approval"
	case .Disabled:    commands = "without a sandbox"
	}
	fmt.sbprintfln(out, "Commands:  %s", commands)
	fmt.sbprintfln(out, "Approval:  %s", "not possible (plan mode)" if a.gate.read_only else "only before wiping a disk or the home directory (full access)" if a.gate.full_access else "only for risky actions (auto mode)" if a.gate.assume_yes else permissions_text(a.gate))
	if len(a.gate.rules) > 0 {
		fmt.sbprintfln(out, "Rules:     %d, see ~/.config/openvoid/permissions.json", len(a.gate.rules))
	}
}

@(private = "file")
auto_text :: proc(gate: ^permissions.Gate) -> string {
	if gate.full_access {
		return "Full access is on, so almost nothing asks anyway."
	}
	if !gate.assume_yes {
		return "Auto mode is off: edits and commands need approval again."
	}
	commands: string
	switch gate.isolation {
	case .Sandboxed:
	case .Unavailable: commands = " There is no sandbox here, so commands ask too."
	case .Disabled:    commands = " Commands run without the sandbox."
	}
	return fmt.tprintf("Auto mode is on: files, commands, web pages and MCP tools without asking. " +
		"Clearly destructive commands, the file tools on .env files and in .git, and your own \"ask\" rules still ask.%s", commands)
}

@(private = "file")
permissions_text :: proc(gate: ^permissions.Gate) -> string {
	if !gate.interactive {
		return "no terminal to ask on"
	}
	return "for commands, not for edits" if gate.accept_edits else "for every edit and command"
}
