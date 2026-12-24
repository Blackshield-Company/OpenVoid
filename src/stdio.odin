package main

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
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
}

Piped_Prompt :: struct {
	text:   string,
	images: []string, // files in base64
}

@(private = "file")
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
			prompt := Piped_Prompt{text = strings.clone(strings.trim_space(text))}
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
			for prompt in p.prompts {
				destroy_prompt(prompt)
			}
			clear(&p.prompts)
			if p.busy {
				interrupt.request()
			}
		case:
			ok = false
		}
	}
	if !ok {
		emit({type = "error", text = `this line is no {"type": "prompt", "answer" or "stop", "text": ...}`})
		return
	}
	sync.cond_broadcast(&p.changed)
}

// Waits for the answer to a question. In the temp allocator.
pipe_ask :: proc(p: ^Pipe, question, offer: string, open := false) -> (answer: string, ok: bool) {
	sync.lock(&p.mutex)
	p.asking, p.answered = true, false
	sync.unlock(&p.mutex)
	emit_question(question, offer, open)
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

@(private = "file")
destroy_prompt :: proc(prompt: Piped_Prompt) {
	delete(prompt.text)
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
serve_stdio :: proc(s: ^Interactive) -> int {
	a := s.agent
	id := session.id(a.session) if a.session != nil else ""
	emit({type = "start", session = id, workspace = a.gate.root, model = models.current(s.models).model})
	for {
		free_all(context.temp_allocator)
		given, ok := next_prompt(s.ui.pipe)
		if !ok {
			return 0
		}
		defer destroy_prompt(given)
		line := given.text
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
emit_question :: proc(question, offer: string, open: bool) {
	Question :: struct {
		type:   string,
		text:   string,
		always: string `json:"always,omitempty"`, // what the answer "a" allows
		open:   bool `json:"open,omitempty"`, // any text is an answer
	}
	print_json(Question{"question", strings.to_valid_utf8(question, "\ufffd", context.temp_allocator), offer, open})
}

// The answer to a question of the permission gate.
pipe_permission :: proc(p: ^Pipe, question, offer: string) -> permissions.Answer {
	answer, ok := pipe_ask(p, question, offer)
	return permissions.read_answer(answer, offer) if ok else .No
}
