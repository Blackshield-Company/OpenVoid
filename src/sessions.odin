package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

import "agent"
import "models"
import "permissions"
import "provider"
import "session"
import "textutil"
import "undo"

LIST_LIMIT :: 20

// The files as they were before a prompt, for /rewind.
Mark :: struct {
	generation: int, // of the history
	at:         int, // index of the prompt in the history
	prompt:     int, // of the undo journal
}

// Sends a prompt to the model and remembers what it takes to go back.
ask_model :: proc(s: ^Interactive, prompt, typed: string) -> provider.Error {
	undo.begin_prompt(s.journal)
	err := agent.run(s.agent, prompt, typed, s.images)
	s.images = nil
	if s.agent.prompt_at > 0 {
		append(&s.marks, Mark{s.agent.generation, s.agent.prompt_at, s.journal.prompt})
	}
	return err
}

// For a list: one line, not too long.
@(private = "file")
short_line :: proc(text: string) -> string {
	line := textutil.printable_line(strings.trim_space(text), context.temp_allocator)
	if strings.rune_count(line) > 70 {
		line = strings.concatenate({strings.cut(line, 0, 70), "..."}, context.temp_allocator)
	}
	return line
}

session_line :: proc(each: session.Summary) -> string {
	if each.name != "" {
		return fmt.tprintf("[%s] %s", textutil.printable_line(each.name, context.temp_allocator), short_line(each.title))
	}
	return short_line(each.title)
}

resume_command :: proc(s: ^Interactive, argument: string) -> string {
	a := s.agent
	if a.session == nil {
		return "This session has no transcript, so OpenVoid cannot switch."
	}
	sessions := session.list(s.home, a.gate.root, LIST_LIMIT, context.temp_allocator)
	current := session.id(a.session)
	if argument == "" {
		b := strings.builder_make(context.temp_allocator)
		for id in s.listed {
			delete(id)
		}
		clear(&s.listed)
		for each, i in sessions {
			append(&s.listed, strings.clone(each.id))
			fmt.sbprintfln(&b, "%d  %s%s", i + 1, session_line(each), "  (this one)" if each.id == current else "")
		}
		if len(sessions) == 0 {
			return "There are no earlier sessions in this folder."
		}
		strings.write_string(&b, "/resume NUMBER goes on with one of them; a name or an id works too.")
		return strings.to_string(b)
	}
	id: string
	number, is_number := strconv.parse_int(argument, 10)
	if is_number && number >= 1 && number <= len(s.listed) {
		id = s.listed[number - 1] // the order may have changed since the user saw it
	} else if is_number && number >= 1 && number <= len(sessions) && len(s.listed) == 0 {
		id = sessions[number - 1].id
	} else {
		id = session.find(s.home, a.gate.root, argument)
	}
	if id == current {
		return "That is this session."
	}
	next, messages, problem := session.resume(s.home, id, a.gate.root, a.secrets, context.temp_allocator)
	if problem != "" {
		return problem
	}
	if session.write_start(&next, VERSION, models.current(s.models).model, a.gate.root) != nil || agent.replace_history(a, messages) != nil {
		session.close(&next)
		return "Cannot switch to that session."
	}
	session.close(a.session)
	a.session^ = next
	a.session_failed = false
	s.reshow = true
	return fmt.tprintf("Continuing %s, %d messages. Files stay as they are.", id, len(messages))
}

fork_command :: proc(s: ^Interactive) -> string {
	a := s.agent
	if a.session == nil {
		return "This session has no transcript to copy."
	}
	old := strings.clone(session.id(a.session), context.temp_allocator)
	if err := session.fork(a.session, s.home, VERSION, models.current(s.models).model, a.gate.root, a.history[1:]); err != nil {
		return fmt.tprintf("Cannot copy the session: %s", os.error_string(err))
	}
	a.session_failed = false
	return fmt.tprintf("This is a copy now. The original stays as it is: /resume %s", old)
}

name_command :: proc(s: ^Interactive, argument: string) -> string {
	if s.agent.session == nil {
		return "This session has no transcript to name."
	}
	if argument == "" {
		return "/name TEXT gives this session a name, for /resume and --resume."
	}
	if problem := session.set_name(s.agent.session, argument); problem != "" {
		return problem
	}
	return "Named."
}

// Goes back to before an earlier prompt, in the conversation and, if the user
// wants, in the files.
rewind_command :: proc(s: ^Interactive, argument: string) -> string {
	a := s.agent
	prompts := make([dynamic]int, context.temp_allocator)
	for message, i in a.history {
		if message.role == .User && !message.automatic {
			append(&prompts, i)
		}
	}
	if len(prompts) == 0 {
		return "There is no prompt to go back to."
	}
	b := strings.builder_make(context.temp_allocator)
	if argument == "" {
		for at, i in prompts[max(len(prompts) - LIST_LIMIT, 0):] {
			fmt.sbprintfln(&b, "%d  %s", max(len(prompts) - LIST_LIMIT, 0) + i + 1, short_line(agent.typed_part(a.history[at])))
		}
		strings.write_string(&b, "/rewind NUMBER goes back to before that prompt.")
		return strings.to_string(b)
	}
	number, is_number := strconv.parse_int(argument, 10)
	if !is_number || number < 1 || number > len(prompts) {
		return "There is no such prompt; /rewind lists them."
	}
	at := prompts[number - 1]

	// Edits before the first prompt of this run are not known.
	since := 0
	for mark in s.marks {
		if mark.generation == a.generation && mark.at >= at && (since == 0 || mark.prompt < since) {
			since = mark.prompt
		}
	}
	restore := false
	if since > 0 && undo.has_changes_since(s.journal, since) && a.gate.interactive && a.gate.choose != nil {
		KEEP :: "only the conversation"
		answer, answered := a.gate.choose(a.gate.ask_data, "What should go back?", {"the conversation and the files", KEEP})
		if !answered {
			return "Nothing is changed."
		}
		restore = answer != KEEP
		if restore && answer != "the conversation and the files" {
			return "Nothing is changed. The answer was neither 1 nor 2."
		}
	}
	if restore {
		show_outcomes(&b, undo.undo_since(s.journal, since))
	}
	s.draft = strings.clone(agent.typed_part(a.history[at]), context.temp_allocator)
	agent.rewind(a, at)
	// What is taken back must not count for a later prompt in the same place.
	for i := len(s.marks) - 1; i >= 0; i -= 1 {
		if s.marks[i].generation == a.generation && s.marks[i].at >= at {
			ordered_remove(&s.marks, i)
		}
	}
	if !restore {
		agent.tell(a, "(The user went back to this point of the conversation. Files may have changed since.)")
	}
	s.reshow = true
	strings.write_string(&b, "Back to before that prompt.")
	if !restore {
		strings.write_string(&b, " Files stay as they are.")
	}
	return strings.to_string(b)
}

show_outcomes :: proc(out: ^strings.Builder, outcomes: []undo.Outcome) {
	for outcome in outcomes {
		name := textutil.printable_line(outcome.path, context.temp_allocator)
		if outcome.problem == "" {
			fmt.sbprintfln(out, "Restored %s", name)
		} else {
			fmt.sbprintfln(out, "Left alone: %s %s", name, outcome.problem)
		}
	}
}

export_command :: proc(s: ^Interactive, argument: string) -> string {
	a := s.agent
	if len(a.history) < 2 {
		return "There is nothing to export yet."
	}
	name := argument
	if name == "" {
		name = "openvoid-session.md"
		if a.session != nil {
			name = fmt.tprintf("openvoid-%s.md", session.id(a.session))
		}
	}
	path, err := permissions.resolve(a.gate, name, context.temp_allocator)
	if err != .None {
		return "The file must be in the workspace, in a folder that exists."
	}
	text := textutil.redact(session.to_markdown(a.history[1:], context.temp_allocator), a.secrets, context.temp_allocator)
	file, open_err := os.open(path, {.Write, .Create, .Excl}, os.perm(0o600))
	if open_err == .Exist {
		return "That file exists already; /export NAME takes another one."
	}
	if open_err == nil {
		_, open_err = os.write_string(file, text)
		os.close(file)
	}
	if open_err != nil {
		return fmt.tprintf("Cannot write the file: %s", os.error_string(open_err))
	}
	return fmt.tprintf("Written to %s", textutil.printable_line(name, context.temp_allocator))
}

usage_command :: proc(s: ^Interactive) -> string {
	if len(s.ui.tally) == 0 {
		return "The servers have reported no tokens yet."
	}
	b := strings.builder_make(context.temp_allocator)
	for each in s.ui.tally {
		fmt.sbprintfln(&b, "%s: %d requests, input %d (%d from cache, %d written to cache), output %d",
			textutil.printable_line(each.model, context.temp_allocator), each.requests,
			each.usage.input, each.usage.cache_read, each.usage.cache_write, each.usage.output)
	}
	strings.write_string(&b, "Since OpenVoid started, as the servers count.")
	return strings.to_string(b)
}

// `openvoid sessions`. Only names what is in the user's own transcripts, so it
// needs no trust.
show_sessions :: proc(home, root: string) -> int {
	sessions := session.list(home, root, LIST_LIMIT, context.temp_allocator)
	if len(sessions) == 0 {
		fmt.eprintln("There are no earlier sessions in this folder.")
	}
	for each in sessions {
		fmt.printfln("%s  %s", each.id, session_line(each))
	}
	return 0
}

// `openvoid export`: prints a session as Markdown.
export_session :: proc(home, root, wanted: string) -> int {
	id := wanted
	if id == "" {
		latest := session.list(home, root, 1, context.temp_allocator)
		if len(latest) == 0 {
			fmt.eprintln("openvoid: there is no earlier session in this folder")
			return EXIT_FAILURE
		}
		id = latest[0].id
	}
	_, _, messages, problem := session.read(home, session.find(home, root, id), root, context.temp_allocator)
	if problem != "" {
		fmt.eprintfln("openvoid: %s", textutil.printable(problem, context.temp_allocator))
		return EXIT_FAILURE
	}
	state: textutil.Strip_State
	fmt.print(textutil.strip_controls(&state, session.to_markdown(messages, context.temp_allocator), context.temp_allocator))
	return 0
}
