package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"

import "agent"
import "banner"
import "interrupt"
import "models"
import "permissions"
import "provider"
import "tui"

// The full-screen interface has two threads. The worker owns the agent and
// everything it touches; this one owns the terminal and the view. They only
// meet in `Screen`, under its mutex.
Screen :: struct {
	session: ^Interactive, // of the worker
	mutex:   sync.Mutex,
	changed: sync.Cond, // for the worker: a line, an answer or `stop`
	events:  [dynamic]Event, // for the screen
	wake:    [2]posix.FD, // a pipe: something is in `events`
	line:    string, // for the worker; owned
	ready:   bool, // `line` is set
	stop:    bool,
	answered: bool,
	answer:   permissions.Answer,
	chosen:   string, // the answer to an open question; owned
}

Event_Kind :: enum {
	Text, // `block` says which
	Prompt, // an earlier one
	Draft, // for the editor, if it is empty
	Stream,
	Tool,
	Result,
	Question,
	Status,
	Clear,
	Idle,
	Exit,
}

// The strings are owned by the event.
Event :: struct {
	kind:   Event_Kind,
	block:  tui.Block_Kind,
	text:   string,
	more:   string,
	id:     string, // of a tool call
	failed: bool, // for Question: it is an open one
	status: Status,
}

Status :: struct {
	used, limit: int,
	plan, edits: bool,
	full:        bool, // full access
}

// A key within this time after a question was still meant for the text before.
ANSWER_PAUSE :: 400 * time.Millisecond
FRAME_TIME   :: 30 * time.Millisecond

@(private = "file")
COMMANDS := [?]string{"/clear", "/compact", "/edits", "/exit", "/export", "/effort", "/fork", "/help", "/init", "/jobs", "/mcp", "/model", "/name", "/notes", "/paste", "/plan", "/resume", "/rewind", "/skills", "/status", "/undo", "/usage"}

@(private = "file")
KEYS :: `Enter sends, Alt-Enter or \ and Enter starts a new line
Esc or Ctrl-C stops the reply, Ctrl-D quits
Shift-Tab goes from asking to accepting edits to plan mode, Tab completes a command or an @path
Ctrl-O shows everything: thoughts, whole results and changes
Page Up, Page Down and the wheel scroll; hold Shift to select text
Up and Down go through earlier prompts`

can_use_full_screen :: proc(ui: ^UI) -> bool {
	kind := os.get_env("TERM", context.temp_allocator)
	return ui.can_ask && os.is_tty(os.stdout) && kind != "" && kind != "dumb"
}

// What the worker tells the screen. Copies the strings.
screen_push :: proc(s: ^Screen, event: Event) {
	event := event
	event.text, event.more, event.id = strings.clone(event.text), strings.clone(event.more), strings.clone(event.id)
	{
		sync.guard(&s.mutex)
		append(&s.events, event)
	}
	byte := [1]u8{1}
	posix.write(s.wake[1], &byte[0], 1) // full: it is awake anyway
}

screen_status :: proc(s: ^Screen) {
	a := s.session.agent
	screen_push(s, {kind = .Status, text = models.label(models.current(s.session.models)), status = {agent.context_used(a), agent.context_limit(a), a.gate.read_only, a.gate.accept_edits, a.gate.full_access}})
}

// Called by the worker. Waits for the person.
screen_ask :: proc(s: ^Screen, question, offer: string) -> permissions.Answer {
	{
		sync.guard(&s.mutex)
		s.answered, s.answer = false, .No
	}
	screen_push(s, {kind = .Question, text = question, more = offer})
	sync.guard(&s.mutex)
	for !s.answered && !s.stop && !interrupt.requested() {
		sync.cond_wait_with_timeout(&s.changed, &s.mutex, 100 * time.Millisecond)
	}
	return s.answer if s.answered && !s.stop && !interrupt.requested() else .No
}

// Like `screen_ask`, for a question that any text answers.
screen_choose :: proc(s: ^Screen, question: string) -> (answer: string, ok: bool) {
	{
		sync.guard(&s.mutex)
		s.answered, s.answer = false, .No
		delete(s.chosen)
		s.chosen = ""
	}
	screen_push(s, {kind = .Question, text = question, failed = true})
	sync.guard(&s.mutex)
	for !s.answered && !s.stop && !interrupt.requested() {
		sync.cond_wait_with_timeout(&s.changed, &s.mutex, 100 * time.Millisecond)
	}
	if !s.answered || s.stop || interrupt.requested() {
		return "", false
	}
	return strings.clone(s.chosen, context.temp_allocator), true
}

// Shows a conversation again.
@(private = "file")
screen_history :: proc(s: ^Screen, messages: []provider.Message) {
	for message in messages {
		switch message.role {
		case .System:
		case .User:
			if !message.automatic {
				screen_push(s, {kind = .Prompt, text = agent.typed_part(message)})
			}
		case .Assistant:
			if strings.trim_space(message.content) != "" {
				screen_push(s, {kind = .Text, block = .Answer, text = message.content})
			}
			for call in message.tool_calls {
				screen_push(s, {kind = .Tool, id = call.id, text = call.name, more = call.arguments})
			}
		case .Tool:
			screen_push(s, {kind = .Result, id = message.tool_call_id, text = message.content, failed = message.failed})
		}
	}
}

@(private = "file")
work :: proc(data: rawptr) {
	s := (^Screen)(data)
	for {
		free_all(context.temp_allocator)
		line: string
		{
			sync.guard(&s.mutex)
			for !s.ready && !s.stop {
				sync.cond_wait(&s.changed, &s.mutex)
			}
			if s.stop {
				return
			}
			line, s.line, s.ready = s.line, "", false
		}
		defer delete(line)

		action, said, prompt := run_line(s.session, line)
		if s.session.reshow {
			screen_push(s, {kind = .Clear})
			screen_history(s, s.session.agent.history[1:])
		}
		if s.session.draft != "" {
			screen_push(s, {kind = .Draft, text = s.session.draft})
		}
		s.session.draft, s.session.reshow = "", false
		if said != "" {
			screen_push(s, {kind = .Text, block = .Info, text = said})
		}
		if line == "/help" {
			screen_push(s, {kind = .Text, block = .Info, text = KEYS})
		}
		switch action {
		case .Done:
		case .Exit:
			screen_push(s, {kind = .Exit})
		case .Prompt:
			err := ask_model(s.session, prompt, line)
			switch err.kind {
			case .None:
			case .Interrupted: screen_push(s, {kind = .Text, block = .Info, text = "stopped"})
			case .Failed:      screen_push(s, {kind = .Text, block = .Error, text = err.message})
			}
		}
		screen_status(s)
		screen_push(s, {kind = .Idle})
	}
}

// What only the thread of the terminal knows.
@(private = "file")
Desk :: struct {
	using screen: ^Screen,
	view:         tui.View,
	status:       Status,
	model:        string, // owned
	busy:         bool,
	since:        time.Tick, // busy
	queue:        [dynamic]string,
	quit:         bool,
	mode:         bool, // Shift-Tab was pressed
	armed:        bool, // the question may be answered
	touched:      time.Tick, // last key before that
	offer:        string, // what "always" means for the question; owned
	note:         string, // literal, until the next key
}

full_screen :: proc(session: ^Interactive, restored: []provider.Message) -> int {
	s := Screen{session = session}
	if posix.pipe(&s.wake) != .OK {
		fmt.eprintln("openvoid: cannot create a pipe")
		return EXIT_FAILURE
	}
	for end in s.wake {
		posix.fcntl(end, .SETFL, posix.O_Flags{.NONBLOCK})
		posix.fcntl(end, .SETFD, c.int(posix.FD_CLOEXEC))
	}
	terminal: tui.Terminal
	if !tui.terminal_enter(&terminal) {
		fmt.eprintln("openvoid: cannot switch the terminal")
		return EXIT_FAILURE
	}
	session.ui.screen = &s

	d := Desk{screen = &s}
	welcome(&d, restored)
	worker := thread.create_and_start_with_data(&s, work)

	code := 0
	decoder: tui.Decoder
	drawn: time.Tick
	dirty := true
	rows, columns := tui.terminal_size()
	for !d.quit {
		free_all(context.temp_allocator)
		pause := 250 * time.Millisecond
		if d.busy || d.view.asking {
			pause = 100 * time.Millisecond
		}
		if len(decoder.buffer) > 0 {
			pause = FRAME_TIME
		}
		if dirty {
			pause = clamp(FRAME_TIME - time.tick_since(drawn), 0, pause)
		}
		typed, closed := tui.wait_for_input(&decoder, linux.Fd(s.wake[0]), int(time.duration_milliseconds(pause)))
		if closed {
			code = EXIT_FAILURE
			break
		}
		for {
			key := tui.next_key(&decoder, !typed) or_break
			if key.kind == .Suspend {
				tui.suspend(&terminal)
			} else if key.kind == .Redraw {
				tui.forget(&terminal)
			} else {
				handle_key(&d, key)
			}
			dirty = true
		}
		dirty |= take_events(&d)
		if d.view.asking && !d.armed && time.tick_since(d.touched) > ANSWER_PAUSE {
			d.armed = true
		}
		next(&d)

		new_rows, new_columns := tui.terminal_size()
		dirty |= new_rows != rows || new_columns != columns || d.busy
		rows, columns = new_rows, new_columns
		if dirty && time.tick_since(drawn) >= FRAME_TIME {
			show_state(&d)
			tui.draw(&terminal, tui.render(&d.view, rows, columns), rows, columns)
			drawn, dirty = time.tick_now(), false
		}
	}

	tui.terminal_leave(&terminal)
	{
		sync.guard(&s.mutex)
		s.stop = true
	}
	interrupt.request()
	sync.cond_broadcast(&s.changed)
	thread.join(worker)
	thread.destroy(worker)
	interrupt.reset()
	session.ui.screen = nil

	for event in s.events {
		delete(event.text)
		delete(event.more)
		delete(event.id)
	}
	delete(s.events)
	delete(s.line)
	delete(s.chosen)
	for line in d.queue {
		delete(line)
	}
	delete(d.queue)
	delete(d.offer)
	delete(d.model)
	tui.decoder_destroy(&decoder)
	tui.view_destroy(&d.view)
	posix.close(s.wake[0])
	posix.close(s.wake[1])
	return code
}

@(private = "file")
welcome :: proc(d: ^Desk, restored: []provider.Message) {
	a := d.session.agent
	d.model = strings.clone(models.label(models.current(d.session.models)))
	d.status = {agent.context_used(a), agent.context_limit(a), a.gate.read_only, a.gate.accept_edits, a.gate.full_access}
	no_color := os.get_env("NO_COLOR", context.temp_allocator)
	d.view.color = no_color == ""
	_, columns := tui.terminal_size()
	colors := banner.choose_colors(no_color, os.get_env("COLORTERM", context.temp_allocator), os.get_env("TERM", context.temp_allocator))
	tui.add_banner(&d.view, banner.render(columns - 1, colors, context.temp_allocator))
	tui.add_text(&d.view, .Info, fmt.tprintf("OpenVoid %s, model %s, workspace %s\n/help lists the commands and keys", VERSION, d.model, a.gate.root))

	screen_history(d.screen, restored)
	take_events(d)
	tui.finish_tools(&d.view)
}

@(private = "file")
take_events :: proc(d: ^Desk) -> (any: bool) {
	events: [dynamic]Event
	{
		sync.guard(&d.mutex)
		events, d.events = d.events, {}
	}
	defer delete(events)
	for event in events {
		switch event.kind {
		case .Text:     tui.add_text(&d.view, event.block, event.text)
		case .Prompt:
			tui.add_text(&d.view, .User, event.text)
			tui.editor_remember(&d.view.editor, event.text)
		case .Draft:
			if len(d.view.editor.text) == 0 {
				tui.editor_set(&d.view.editor, event.text)
			}
		case .Stream:   tui.stream_text(&d.view, event.block, event.text)
		case .Tool:     tui.add_tool(&d.view, event.text, event.more, event.id)
		case .Result:   tui.end_tool(&d.view, event.text, event.failed, event.id)
		case .Status:
			d.status = event.status
			delete(d.model)
			d.model = strings.clone(event.text)
		case .Clear:    tui.clear_blocks(&d.view)
		case .Exit:     d.quit = true
		case .Question:
			text := event.text
			if event.more != "" {
				text = fmt.tprintf("%s\na: %s", text, event.more)
			}
			tui.add_text(&d.view, .Question, text)
			delete(d.offer)
			d.offer = strings.clone(event.more)
			d.view.asking, d.view.open_question, d.view.offer, d.view.scroll = true, event.failed, event.more != "", 0
			d.armed, d.touched = false, time.tick_now()
			tui.editor_set(&d.view.answer, "")
		case .Idle:
			if d.view.asking { // stopped just before the question came
				tui.remove_question(&d.view)
			}
			tui.finish_tools(&d.view)
			d.busy, d.view.asking = false, false
			interrupt.reset()
		}
		delete(event.text)
		delete(event.more)
		delete(event.id)
	}
	return len(events) > 0
}

// Gives the worker the next line that waits.
@(private = "file")
next :: proc(d: ^Desk) {
	if d.busy || len(d.queue) == 0 && !d.mode || d.quit {
		return
	}
	line: string
	if d.mode { // shows in the status line only
		line, d.mode = strings.clone("/mode"), false
	} else {
		line = d.queue[0]
		ordered_remove(&d.queue, 0)
		tui.add_text(&d.view, .User, line)
	}
	d.busy, d.since = true, time.tick_now()
	{
		sync.guard(&d.mutex)
		d.line, d.ready = line, true
	}
	sync.cond_broadcast(&d.changed)
}

@(private = "file")
submit :: proc(d: ^Desk, line: string) {
	append(&d.queue, strings.clone(line))
	d.view.scroll = 0
}

@(private = "file")
stop_reply :: proc(d: ^Desk) {
	interrupt.request()
	reply(d, .No)
	// Whoever stops the model wants to say something else first.
	if len(d.queue) > 0 {
		waiting := strings.join(d.queue[:], "\n", context.temp_allocator)
		draft := tui.editor_text(&d.view.editor)
		tui.editor_set(&d.view.editor, fmt.tprintf("%s\n%s", waiting, draft) if draft != "" else waiting)
		for line in d.queue {
			delete(line)
		}
		clear(&d.queue)
	}
}

@(private = "file")
reply :: proc(d: ^Desk, answer: permissions.Answer) {
	if !d.view.asking {
		return
	}
	d.view.asking = false
	tui.remove_question(&d.view) // the tool above says what it was about
	if answer == .No {
		tui.add_text(&d.view, .Info, "not allowed")
	}
	sync.lock(&d.mutex)
	d.answer, d.answered = answer, true
	sync.unlock(&d.mutex)
	sync.cond_broadcast(&d.changed)
}

@(private = "file")
handle_key :: proc(d: ^Desk, key: tui.Key) {
	view := &d.view
	d.note = ""
	#partial switch key.kind {
	case .Page_Up:    tui.scroll_by(view, max(view.page - 2, 1)); return
	case .Page_Down:  tui.scroll_by(view, -max(view.page - 2, 1)); return
	case .Wheel_Up:   tui.scroll_by(view, 3); return
	case .Wheel_Down: tui.scroll_by(view, -3); return
	case .Details:    view.details = !view.details; return
	case .Interrupt, .Escape:
		if d.busy {
			stop_reply(d)
		} else if key.kind == .Interrupt {
			if len(view.editor.text) == 0 {
				d.note = "Ctrl-D quits"
			}
			tui.editor_remember(&view.editor, strings.trim_space(tui.editor_text(&view.editor)))
			tui.editor_set(&view.editor, "")
		}
		return
	}

	if view.asking {
		if !d.armed {
			d.touched = time.tick_now() // still typing something else
			return
		}
		if key.kind == .Enter && view.open_question {
			text := strings.trim_space(tui.editor_text(&view.answer))
			if text == "" {
				return
			}
			sync.lock(&d.mutex)
			d.chosen = strings.clone(text)
			sync.unlock(&d.mutex)
			reply(d, .Yes)
		} else if view.open_question {
			tui.editor_key(&view.answer, key)
		} else if key.kind == .Enter {
			reply(d, permissions.read_answer(strings.trim_space(tui.editor_text(&view.answer)), d.offer))
		} else if key.kind != .Newline && key.kind != .Paste {
			tui.editor_key(&view.answer, key)
		}
		return
	}

	editor := &view.editor
	#partial switch key.kind {
	case .Enter:
		text := tui.editor_text(editor)
		if strings.has_suffix(text, "\\") && editor.cursor == len(text) {
			tui.editor_key(editor, {kind = .Backspace})
			tui.editor_key(editor, {kind = .Newline})
			return
		}
		line := strings.clone(strings.trim_space(text), context.temp_allocator)
		if line == "" {
			return
		}
		tui.editor_remember(editor, line)
		tui.editor_set(editor, "")
		if line == "/exit" || line == "/quit" {
			d.quit = true
			return
		}
		submit(d, line)
	case .End_Of_Input:
		if len(editor.text) == 0 {
			d.quit = true
		} else {
			tui.editor_key(editor, {kind = .Delete})
		}
	case .Back_Tab:
		if d.busy {
			d.note = "not while it works"
		} else {
			d.mode = true
		}
	case .Tab:
		complete(d)
	case .Paste_Image:
		submit(d, "/paste")
	case:
		tui.editor_key(editor, key)
	}
}

// Completes a command or the name of a skill as far as it is clear.
@(private = "file")
complete :: proc(d: ^Desk) {
	text := strings.clone(tui.editor_text(&d.view.editor), context.temp_allocator)
	if !strings.has_prefix(text, "/") || strings.contains_any(text, " \n") {
		// The gate's folders never change, so this thread may read them.
		if d.view.editor.cursor == len(text) {
			completed, matches := agent.complete_path(d.session.agent.gate, text, context.temp_allocator)
			tui.editor_set(&d.view.editor, completed)
			if matches > 1 {
				d.note = "several match"
			}
		}
		return
	}
	found, count := "", 0
	consider :: proc(text, name: string, found: ^string, count: ^int) {
		if strings.has_prefix(name, text) {
			found^ = name if count^ == 0 else strings.common_prefix(found^, name)
			count^ += 1
		}
	}
	for name in COMMANDS {
		consider(text, name, &found, &count)
	}
	for skill in d.session.library.skills { // never changes
		consider(text, fmt.tprintf("/%s", skill.name), &found, &count)
	}
	for command in d.session.library.commands {
		consider(text, fmt.tprintf("/%s", command.name), &found, &count)
	}
	if count > 0 {
		tui.editor_set(&d.view.editor, found)
	}
	if count > 1 {
		d.note = "several match"
	}
}

@(private = "file")
show_state :: proc(d: ^Desk) {
	WHEEL := [?]string{"\u280b", "\u2819", "\u2839", "\u2838", "\u283c", "\u2834", "\u2826", "\u2827", "\u2807", "\u280f"}
	b := strings.builder_make(context.temp_allocator)
	hint := "/help"
	if d.view.asking {
		strings.write_string(&b, "needs your answer")
		hint = "y or a and Enter allows, Esc stops" if d.view.offer else "y and Enter allows, Esc stops"
		if d.view.open_question {
			hint = "a number or your own words, Esc stops"
		}
	} else if d.busy {
		passed := time.tick_since(d.since)
		fmt.sbprintf(&b, "%s working %ds", WHEEL[int(passed / (100 * time.Millisecond)) % len(WHEEL)], int(time.duration_seconds(passed)))
		hint = "Esc stops"
	} else {
		strings.write_string(&b, "ready")
	}
	fmt.sbprintf(&b, "  %s  context %d%%", d.model, d.status.used * 100 / max(d.status.limit, 1))
	if d.status.plan {
		strings.write_string(&b, "  PLAN MODE")
	} else if d.status.full {
		strings.write_string(&b, "  FULL ACCESS")
	} else if d.status.edits {
		strings.write_string(&b, "  ACCEPTS EDITS")
	}
	d.view.queued = len(d.queue)
	tui.set_status(&d.view, strings.to_string(b), d.note if d.note != "" else hint)
}
