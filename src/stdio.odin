package main

import "base:intrinsics"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:thread"
import "core:time"

import "agent"
import "images"
import "interrupt"
import "models"
import "permissions"
import "provider"
import "session"
import "textutil"

// `openvoid stdio`: another program has the conversation. It writes one JSON
// object per line and reads the same. A thread reads, so that an answer or a
// stop arrives while the agent works.
Pipe :: struct {
	mutex:    sync.Mutex,
	changed:  sync.Cond,
	prompts:  [dynamic]Piped_Prompt, // owned, on the heap
	closed:   bool, // the other program is gone or wants to end
	busy:     bool,
	asking:   bool,
	answered: bool,
	answer:   string, // owned, on the heap
	gate:     ^permissions.Gate, // nil before the session starts
	ready:    bool, // `setup` came
	servers:  string, // of the setup: JSON as in mcp.json; owned, on the heap
	history:  bool, // of the setup: tell the conversation so far
}

Piped_Prompt :: struct {
	text:    string,
	ctx:     string,   // what the model sees as well, as it is
	images:  []string, // files in base64
	stopped: bool, // before its turn came
}

MAX_INPUT_LINE :: 64 * 1024 * 1024

pipe_start :: proc(p: ^Pipe) {
	// It waits in a read until the process ends, so nothing joins it.
	thread.create_and_start_with_data(p, pipe_read, self_cleanup = true)
}

@(private = "file")
pipe_read :: proc(data: rawptr) {
	p := (^Pipe)(data)
	line: [dynamic]byte
	defer delete(line)
	block: [16 * 1024]byte
	reading: for {
		count, err := linux.read(linux.Fd(0), block[:])
		if err == .EINTR {
			continue
		}
		if err != .NONE || count <= 0 {
			break
		}
		for c in block[:count] {
			if c == '\n' {
				pipe_line(p, string(line[:]))
				clear(&line)
				free_all(context.temp_allocator)
			} else if len(line) >= MAX_INPUT_LINE {
				break reading
			} else {
				append(&line, c)
			}
		}
	}
	sync.lock(&p.mutex)
	p.closed = true
	if p.busy {
		interrupt.request()
	}
	sync.unlock(&p.mutex)
	sync.cond_broadcast(&p.changed)
}

@(private = "file")
pipe_line :: proc(p: ^Pipe, line: string) {
	if strings.trim_space(line) == "" {
		return
	}
	object, ok := textutil.parse_object(line, context.temp_allocator)
	type, _ := textutil.string_field(object, "type")
	text, _ := textutil.string_field(object, "text")
	{
		sync.guard(&p.mutex)
		switch type {
		case "prompt":
			added, _ := textutil.string_field(object, "context")
			prompt := Piped_Prompt{text = strings.clone(strings.trim_space(text)), ctx = strings.clone(added)}
			if list, has := object["images"].(json.Array); has {
				prompt.images = make([]string, len(list))
				for each, i in list {
					data, _ := each.(json.String)
					prompt.images[i] = strings.clone(data)
				}
			}
			append(&p.prompts, prompt)
		case "answer":
			// One that comes too early was not meant for the next question.
			if p.asking && !p.answered {
				delete(p.answer)
				p.answer, p.answered = strings.clone(strings.trim_space(text)), true
			}
		case "stop":
			for &prompt in p.prompts {
				prompt.stopped = true
			}
			if p.busy {
				interrupt.request()
			}
		case "setup":
			servers := make(json.Object, context.temp_allocator)
			servers["servers"] = object["servers"] or_else make(json.Object, context.temp_allocator)
			textutil.whole_numbers(servers)
			data, _ := json.marshal(servers, allocator = context.temp_allocator)
			delete(p.servers)
			p.servers, p.ready = strings.clone(string(data)), true
			p.history, _ = object["history"].(json.Boolean)
		case "mode":
			// At once, also while the agent works.
			ok = p.gate != nil && set_mode(p.gate, text)
			if ok {
				emit({type = "mode", mode = mode_name(p.gate)})
			}
		case:
			ok = false
		}
	}
	if !ok {
		emit({type = "error", text = `this line is no {"type": "prompt", "answer", "stop" or "mode", "text": ...}`})
		return
	}
	sync.cond_broadcast(&p.changed)
}

// Waits for the answer to a question. In the temp allocator.
pipe_ask :: proc(p: ^Pipe, question, offer: string, open := false, options: []string = nil) -> (answer: string, ok: bool) {
	sync.lock(&p.mutex)
	p.asking, p.answered = true, false
	sync.unlock(&p.mutex)
	emit_question(question, offer, open, options)
	sync.guard(&p.mutex)
	defer p.asking = false
	for !p.answered && !p.closed && !interrupt.requested() {
		sync.cond_wait_with_timeout(&p.changed, &p.mutex, 100 * time.Millisecond)
	}
	if !p.answered || interrupt.requested() {
		return "", false
	}
	return strings.clone(p.answer, context.temp_allocator), true
}

// Waits for the first line of a program that has more to say than prompts, for
// `--setup`. Returns the text of its mcp.json.
pipe_setup :: proc(p: ^Pipe) -> (servers: string, ok: bool) {
	sync.guard(&p.mutex)
	for !p.ready && !p.closed {
		sync.cond_wait(&p.changed, &p.mutex)
	}
	return p.servers, p.ready
}

mode_name :: proc(gate: ^permissions.Gate) -> string {
	switch {
	case gate.read_only:    return "plan"
	case gate.full_access:  return "full"
	case gate.assume_yes:   return "auto"
	case gate.accept_edits: return "edits"
	}
	return "ask"
}

@(private = "file")
set_mode :: proc(gate: ^permissions.Gate, name: string) -> bool {
	switch name {
	case "ask", "edits", "auto":
		if gate.full_access {
			return false
		}
		intrinsics.atomic_store(&gate.accept_edits, name == "edits")
		intrinsics.atomic_store(&gate.assume_yes, name == "auto")
	case "full":
		if !gate.full_access {
			return false // that is only for the start
		}
	case "plan":
		// Whoever chooses from a list wants this one alone, not auto mode after it.
		intrinsics.atomic_store(&gate.accept_edits, false)
		intrinsics.atomic_store(&gate.assume_yes, false)
	case:
		return false
	}
	intrinsics.atomic_store(&gate.read_only, name == "plan")
	return true
}

@(private = "file")
destroy_prompt :: proc(prompt: Piped_Prompt) {
	delete(prompt.text)
	delete(prompt.ctx)
	for image in prompt.images {
		delete(image)
	}
	delete(prompt.images)
}

@(private = "file")
next_prompt :: proc(p: ^Pipe) -> (prompt: Piped_Prompt, ok: bool) {
	sync.guard(&p.mutex)
	p.busy = false
	for len(p.prompts) == 0 && !p.closed {
		sync.cond_wait(&p.changed, &p.mutex)
	}
	if p.closed {
		return {}, false
	}
	prompt = p.prompts[0]
	ordered_remove(&p.prompts, 0)
	interrupt.reset()
	p.busy = true
	return prompt, true
}

// Answers prompts and commands until the other side closes the pipe. Each one
// ends with exactly one result.
serve_stdio :: proc(s: ^Interactive, restored: []provider.Message) -> int {
	a := s.agent
	id := session.id(a.session) if a.session != nil else ""
	emit({type = "start", session = id, workspace = a.gate.root, model = models.current(s.models).model})
	if s.ui.pipe.history {
		emit_history(restored)
	}
	emit_commands(s)
	{
		sync.guard(&s.ui.pipe.mutex)
		s.ui.pipe.gate = a.gate
	}
	for {
		free_all(context.temp_allocator)
		emit_state(s)
		given, ok := next_prompt(s.ui.pipe)
		if !ok {
			return 0
		}
		defer destroy_prompt(given)
		if given.stopped {
			emit_result(s.ui, a, {.Interrupted, "interrupted"}, EXIT_INTERRUPTED, 0)
			continue
		}
		line := given.text
		if given.ctx != "" {
			agent.tell(a, given.ctx)
		}
		for text in given.images {
			data, err := base64.decode(text, allocator = context.temp_allocator)
			image: provider.Image
			problem := "it is not base64"
			if err == nil {
				image, problem = images.encode(data, context.temp_allocator)
			}
			if problem != "" {
				emit({type = "error", text = fmt.tprintf("a picture was left out: %s", problem)})
				continue
			}
			agent.show(a, image)
		}
		if line == "" && len(given.images) > 0 {
			line = "What is in this picture?"
		}
		started := time.tick_now()
		command, _, _ := strings.partition(line, " ")
		switch command {
		case "/copy", "/theme", "/paste": // they are about a terminal or desktop here
			emit({type = "info", text = "This command works only in a terminal."})
			emit_result(s.ui, a, {}, 0, time.tick_since(started), silent = true)
			continue
		case "":
			emit_result(s.ui, a, {}, 0, time.tick_since(started), silent = true)
			continue
		}
		action, said, prompt := run_line(s, line)
		if said != "" {
			emit({type = "info", text = said})
		}
		if s.draft != "" {
			emit({type = "draft", text = s.draft})
		}
		s.draft, s.reshow = "", false
		if a.session != nil && session.id(a.session) != id {
			id = strings.clone(session.id(a.session), context.allocator) // /resume, /fork
			emit({type = "session", session = id})
		}
		switch action {
		case .Exit:
			emit_result(s.ui, a, {}, 0, time.tick_since(started), silent = true)
			return 0
		case .Done:
			emit_result(s.ui, a, {}, 0, time.tick_since(started), silent = true)
		case .Prompt:
			err := ask_model(s, prompt, line)
			code := 0
			switch err.kind {
			case .None:
			case .Interrupted: code = EXIT_INTERRUPTED
			case .Failed:      code = EXIT_FAILURE
			}
			emit_result(s.ui, a, err, code, time.tick_since(started))
		}
	}
}

@(private = "file")
emit_question :: proc(question, offer: string, open: bool, options: []string) {
	Question :: struct {
		type:   string,
		text:   string,
		always: string `json:"always,omitempty"`, // what the answer "a" allows
		open:   bool `json:"open,omitempty"`, // any text is an answer
		options: []string `json:"options,omitempty"`, // their numbers, from 1, are answers too
	}
	print_json(Question{"question", strings.to_valid_utf8(question, "\ufffd", context.temp_allocator), offer, open, options})
}

// The answer to a question of the permission gate.
pipe_permission :: proc(p: ^Pipe, question, offer: string) -> permissions.Answer {
	answer, ok := pipe_ask(p, question, offer)
	return permissions.read_answer(answer, offer) if ok else .No
}

// The conversation of an earlier session, with the events of a new one.
@(private = "file")
emit_history :: proc(messages: []provider.Message) {
	for message in messages {
		#partial switch message.role {
		case .User:
			if !message.automatic {
				emit({type = "prompt", text = message.typed if message.typed != "" else message.content})
			}
		case .Assistant:
			if message.reasoning != "" {
				emit({type = "thought", text = message.reasoning})
			}
			if message.content != "" {
				emit({type = "text", text = message.content})
			}
			for call in message.tool_calls {
				emit({type = "tool_call", id = call.id, name = call.name, arguments = call.arguments})
			}
		case .Tool:
			emit({type = "tool_result", id = message.tool_call_id, text = message.content, failed = message.failed})
		}
		free_all(context.temp_allocator)
	}
}

// What can stand after "/".
@(private = "file")
emit_commands :: proc(s: ^Interactive) {
	Command :: struct {
		name, description: string,
	}
	Commands :: struct {
		type:     string,
		commands: []Command,
	}
	list := make([dynamic]Command, context.temp_allocator)
	for item in builtin_commands() {
		switch item.name {
		case "/copy", "/theme", "/paste", "/exit", "/loop", "/help":
		case:
			append(&list, Command{item.name[1:], item.about})
		}
	}
	for command in s.library.commands {
		append(&list, Command{command.name, command.description})
	}
	for skill in s.library.skills {
		append(&list, Command{skill.name, skill.description})
	}
	for prompt in s.hub.prompts {
		append(&list, Command{prompt.command, prompt.description})
	}
	for &command in list {
		command.description = textutil.printable_line(strings.to_valid_utf8(command.description, "\ufffd", context.temp_allocator), context.temp_allocator)
	}
	print_json(Commands{"commands", list[:]})
}

// Before each prompt: what a program shows next to the conversation.
@(private = "file")
emit_state :: proc(s: ^Interactive) {
	State :: struct {
		type, mode, model, effort: string,
		models:                    []string, // names for /model
		context_used:              int,
		context_limit:             int,
	}
	names := make([dynamic]string, context.temp_allocator)
	now := models.current(s.models)
	current := now.name if now.name != "" else now.model
	append(&names, current)
	for choice in s.models.choices {
		if choice.name != "" && choice.name != current {
			append(&names, choice.name)
		}
	}
	slice.sort(names[:])
	print_json(State{"state", mode_name(s.agent.gate), current, now.effort, names[:], agent.context_used(s.agent), agent.context_limit(s.agent)})
}
