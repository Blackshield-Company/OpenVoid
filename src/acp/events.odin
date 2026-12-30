package acp

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"

import "../client"
import "../provider"
import "../textutil"

// The thread of a session: hears its process until that ends.
@(private)
listen :: proc(data: rawptr) {
	s := (^Session)(data)
	hub := s.hub
	client.listen(&s.child, s, hear)

	sync.guard(&hub.mutex)
	c := s.connection
	if !s.ended { // nobody asked for that
		if s.opening != "" {
			fail(c, s.opening, INTERNAL, "OpenVoid could not start here; its messages on standard error say why")
		}
		for &work in s.work {
			fail(c, work.request, INTERNAL, "OpenVoid ended unexpectedly")
			set(&work.request, "")
		}
		end(s)
	}
	for call in s.calls {
		delete(call.id)
		delete(call.name)
	}
	delete(s.calls)
	drop_question(s)
	strings.builder_destroy(&s.early)
	for &text in s.saying {
		strings.builder_destroy(&text)
	}
	for name in s.state.models {
		delete(name)
	}
	delete(s.state.models)
	for text in ([]string{s.id, s.real_id, s.known, s.folder, s.opening, s.state.mode, s.state.model, s.state.effort, s.commands, s.configuring}) {
		delete(text)
	}
	delete(s.work)
	free(s)
	hub.running -= 1
}

@(private)
hear :: proc(data: rawptr, event: json.Object) {
	s := (^Session)(data)
	sync.guard(&s.hub.mutex)
	if s.ended {
		return
	}
	type, _ := textutil.string_field(event, "type")
	text, _ := textutil.string_field(event, "text")
	quiet := len(s.work) > 0 && s.work[0].quiet
	switch type {
	case "start", "session":
		id, _ := textutil.string_field(event, "session")
		set(&s.real_id, id)
		if s.opening != "" && s.fresh && id != "" && find_any(s.hub, id) == s {
			set(&s.id, id)
		}
		tell_name(s)
	case "prompt": // of an earlier session
		chunk(s, "user_message_chunk", text)
	case "text":
		strings.write_string(&s.saying[.Answer], text)
		chunk(s, "agent_message_chunk", text)
	case "thought":
		strings.write_string(&s.saying[.Thought], text)
		chunk(s, "agent_thought_chunk", text)
	case "tool_call":
		said(s)
		tool_call(s, event)
	case "tool_result":
		tool_result(s, event, text)
	case "commands":
		list, _ := event["commands"].(json.Array)
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `"available_commands_update","availableCommands":[`)
		for value, i in list {
			command, _ := value.(json.Object)
			name, _ := textutil.string_field(command, "name")
			about, _ := textutil.string_field(command, "description")
			fmt.sbprintf(&b, `%s{{"name":%s,"description":%s,"input":{{"hint":"arguments"}}}}`, "," if i > 0 else "", quoted(name), quoted(about if about != "" else name))
		}
		strings.write_string(&b, "]")
		set(&s.commands, strings.to_string(b))
	case "state":
		new_state(s, event)
	case "mode":
		mode, _ := textutil.string_field(event, "mode")
		set(&s.state.mode, mode)
		update(s, fmt.tprintf(`"current_mode_update","currentModeId":%s`, quoted(mode)))
	case "question":
		drop_question(s)
		s.hub.asked += 1
		always, _ := textutil.string_field(event, "always")
		open, _ := event["open"].(json.Boolean)
		list, _ := event["options"].(json.Array)
		options := make([]string, len(list))
		for value, i in list {
			option, _ := value.(json.String)
			options[i] = strings.clone(option)
		}
		s.question = {number = s.hub.asked, text = strings.clone(text), always = strings.clone(always), open = bool(open), options = options, held = true}
		if !s.started && s.fresh && s.opening != "" {
			// About the folder. The editor cannot show it before it knows the session.
			opened(s)
		}
		if s.started || !s.fresh || len(s.work) > 0 {
			ask_now(s)
		}
	case "warning", "error":
		if quiet {
			return
		}
		note := fmt.tprintf("%s: %s\n\n", "Warning" if type == "warning" else "Problem", text)
		if s.started && len(s.work) > 0 {
			chunk(s, "agent_message_chunk", note)
		} else if strings.builder_len(s.early) < 16 * 1024 {
			strings.write_string(&s.early, note)
		}
	case "info":
		if !quiet {
			chunk(s, "agent_message_chunk", text)
		}
	case "draft":
		if !quiet {
			chunk(s, "agent_message_chunk", fmt.tprintf("\n\nThe prompt was:\n\n%s", text))
		}
	case "result":
		result(s, event)
	}
}

// A session that begins with a question gets its name before it has a transcript.
// To come back to it, an app needs the one in the list.
@(private)
tell_name :: proc(s: ^Session) {
	if s.connection == nil || s.opening != "" || s.real_id == "" || s.real_id == (s.known if s.known != "" else s.id) {
		return
	}
	set(&s.known, s.real_id)
	update(s, fmt.tprintf(`"session_info_update","_meta":{{"openvoid/session":%s}}`, quoted(s.real_id)))
}

// Tells how things are now. The first one means that the session is ready.
@(private)
new_state :: proc(s: ^Session, event: json.Object) {
	mode, _ := textutil.string_field(event, "mode")
	model, _ := textutil.string_field(event, "model")
	effort, _ := textutil.string_field(event, "effort")
	changed := mode != s.state.mode || model != s.state.model || effort != s.state.effort
	set(&s.state.mode, mode)
	set(&s.state.model, model)
	set(&s.state.effort, effort)
	for name in s.state.models {
		delete(name)
	}
	delete(s.state.models)
	names, _ := event["models"].(json.Array)
	s.state.models = make([]string, len(names))
	for value, i in names {
		name, _ := value.(json.String)
		s.state.models[i] = strings.clone(name)
	}

	first := !s.started
	s.full ||= first && mode == "full"
	s.started = true
	told := s.opening == ""
	if !told {
		opened(s)
	}
	tell_name(s)
	if first {
		update(s, s.commands)
	}
	if told && changed {
		update(s, fmt.tprintf(`"config_option_update","configOptions":%s`, settings(s)))
		update(s, fmt.tprintf(`"current_mode_update","currentModeId":%s`, quoted(mode)))
	}
	if s.configuring != "" {
		respond(s.connection, s.configuring, fmt.tprintf(`{{"configOptions":%s}}`, settings(s)))
		set(&s.configuring, "")
	}
	used, _ := event["context_used"].(json.Float)
	limit, _ := event["context_limit"].(json.Float)
	update(s, fmt.tprintf(`"usage_update","used":%d,"size":%d`, int(used), int(limit)))
	if first && len(s.work) > 0 {
		begin(s)
	}
}

// Answers the request that opened the session.
@(private)
opened :: proc(s: ^Session) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '{')
	if s.fresh {
		fmt.sbprintf(&b, `"sessionId":%s,`, quoted(s.id))
	}
	if s.started {
		fmt.sbprintf(&b, `"modes":%s,"configOptions":%s}}`, modes(s), settings(s))
	} else {
		strings.write_string(&b, `"modes":null,"configOptions":null}`)
	}
	respond(s.connection, s.opening, strings.to_string(b))
	set(&s.opening, "")
}

@(private)
Mode :: struct {
	id, name, about: string,
}

@(rodata, private)
MODES := [?]Mode {
	{"ask", "Ask", "Asks before it changes files or runs commands"},
	{"edits", "Accept edits", "Changes files without asking, and asks before commands"},
	{"auto", "Auto", "Works without asking, except before risky actions"},
	{"plan", "Plan", "Looks and thinks, and changes nothing"},
	{"full", "Full access", "Any file and any command without asking, outside the sandbox"},
}

// Full access is chosen at the start or never.
@(private)
allows :: proc(s: ^Session, mode: string) -> bool {
	for each in MODES {
		if each.id == mode {
			return each.id == "plan" || (each.id == "full") == is_full(s)
		}
	}
	return false
}

@(private)
is_full :: proc(s: ^Session) -> bool {
	for option in s.hub.options {
		if option == "--full-access" {
			return true
		}
	}
	return s.full
}

@(private)
modes :: proc(s: ^Session) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"currentModeId":%s,"availableModes":[`, quoted(s.state.mode))
	first := true
	for each in MODES {
		if allows(s, each.id) {
			fmt.sbprintf(&b, `%s{{"id":"%s","name":"%s","description":"%s"}}`, "" if first else ",", each.id, each.name, each.about)
			first = false
		}
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

@(private)
settings :: proc(s: ^Session) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `[{{"id":"mode","name":"Mode","category":"mode","type":"select","currentValue":%s,"options":[`, quoted(s.state.mode))
	first := true
	for each in MODES {
		if allows(s, each.id) {
			fmt.sbprintf(&b, `%s{{"value":"%s","name":"%s","description":"%s"}}`, "" if first else ",", each.id, each.name, each.about)
			first = false
		}
	}
	fmt.sbprintf(&b, `]}},{{"id":"model","name":"Model","category":"model","type":"select","currentValue":%s,"options":[`, quoted(s.state.model))
	for name, i in s.state.models {
		fmt.sbprintf(&b, `%s{{"value":%s,"name":%s}}`, "," if i > 0 else "", quoted(name), quoted(name))
	}
	fmt.sbprintf(&b, `]}},{{"id":"effort","name":"Effort","category":"thought_level","type":"select","currentValue":%s,"options":[`, quoted(s.state.effort if s.state.effort != "" else "default"))
	for level, i in strings.fields(EFFORTS, context.temp_allocator) {
		fmt.sbprintf(&b, `%s{{"value":"%s","name":"%s"}}`, "," if i > 0 else "", level, level)
	}
	strings.write_string(&b, "]}]")
	return strings.to_string(b)
}

@(private)
result :: proc(s: ^Session, event: json.Object) {
	drop_question(s)
	said(s)
	if len(s.work) == 0 {
		return
	}
	c := s.connection
	work := s.work[0]
	ordered_remove(&s.work, 0)
	problem, _ := textutil.string_field(event, "error")
	switch {
	case work.config:
		set(&s.configuring, work.request) // the state follows, and says what it is now
	case work.title != "":
		respond(c, work.request, fmt.tprintf(`{{"title":%s}}`, quoted(work.title)))
	case problem == "interrupted":
		respond(c, work.request, `{"stopReason":"cancelled"}`)
	case problem != "":
		fail(c, work.request, INTERNAL, problem)
	case:
		respond(c, work.request, `{"stopReason":"end_turn"}`)
	}
	defer destroy_work(work)
	if work.request == "" && c != nil { // for one that took over
		update(s, fmt.tprintf(`"session_info_update","_meta":{{"openvoid/working":%t}}`, len(s.work) > 0))
	}
	if len(s.work) > 0 {
		begin(s)
	} else if c == nil {
		end(s)
	}
}

// ----------------------------------------------------------------- tool calls

// The message is complete, and so in the transcript.
@(private)
said :: proc(s: ^Session) {
	for &text in s.saying {
		strings.builder_reset(&text)
	}
}

// The conversation so far, for one who takes over a session at work.
@(private)
replay :: proc(s: ^Session, messages: []provider.Message) {
	is_open :: proc(s: ^Session, id: string) -> bool {
		for call in s.calls {
			if call.id == id {
				return true
			}
		}
		return false
	}
	event :: proc(id, name, arguments: string, failed: bool) -> json.Object {
		object := make(json.Object, context.temp_allocator)
		object["id"], object["name"], object["arguments"], object["failed"] = id, name, arguments, failed
		return object
	}
	for message in messages {
		#partial switch message.role {
		case .User:
			if !message.automatic {
				chunk(s, "user_message_chunk", message.typed if message.typed != "" else message.content)
			}
		case .Assistant:
			chunk(s, "agent_thought_chunk", message.reasoning)
			chunk(s, "agent_message_chunk", message.content)
			for call in message.tool_calls {
				open := is_open(s, call.id)
				tool_call(s, event(call.id, call.name, call.arguments, false))
				if open { // it was in the list already
					last := pop(&s.calls)
					delete(last.id)
					delete(last.name)
				}
			}
		case .Tool:
			if !is_open(s, message.tool_call_id) || !still_runs(s, messages, message.tool_call_id) {
				tool_result(s, event(message.tool_call_id, "", "", message.failed), message.content)
			}
		}
	}
	// What the model is saying now, without a message that has just got into the
	// transcript.
	thought, answer := strings.to_string(s.saying[.Thought]), strings.to_string(s.saying[.Answer])
	#reverse for message in messages {
		if message.role == .Assistant {
			thought = strings.trim_prefix(thought, message.reasoning)
			answer = strings.trim_prefix(answer, message.content)
			break
		}
	}
	chunk(s, "agent_thought_chunk", thought)
	chunk(s, "agent_message_chunk", answer)
}

// Whether the transcript has no result of its own for a call. Reading it adds one
// that says so, to the last calls.
@(private)
still_runs :: proc(s: ^Session, messages: []provider.Message, id: string) -> bool {
	#reverse for message in messages {
		if message.role == .Assistant {
			for call in message.tool_calls {
				if call.id == id {
					return true
				}
			}
			return false
		}
	}
	return false
}

@(private)
kind_of :: proc(name: string) -> string {
	switch name {
	case "read_file", "list_dir", "skill":                                   return "read"
	case "grep", "glob", "web_search":                                       return "search"
	case "edit_file", "write_file":                                          return "edit"
	case "run_command", "start_command", "read_command", "stop_command":     return "execute"
	case "web_fetch":                                                        return "fetch"
	case "explore", "agent":                                                 return "think"
	}
	return "other"
}

@(private)
tool_call :: proc(s: ^Session, event: json.Object) {
	id, _ := textutil.string_field(event, "id")
	name, _ := textutil.string_field(event, "name")
	given, _ := textutil.string_field(event, "arguments")
	arguments, valid := textutil.parse_object(given, context.temp_allocator)
	append(&s.calls, Call{strings.clone(id), strings.clone(name)})
	if name == "todo" {
		plan(s, arguments)
		return
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `"tool_call","toolCallId":%s,"title":%s,"name":%s,"kind":"%s","status":"in_progress"`, quoted(id), quoted(title_of(name, arguments)), quoted(name), kind_of(name))
	path, has_path := textutil.string_field(arguments, "path")
	full := path if strings.has_prefix(path, "/") else strings.concatenate({s.folder, "/", strings.trim_prefix(path, "./")}, context.temp_allocator)
	if has_path {
		fmt.sbprintf(&b, `,"locations":[{{"path":%s}}]`, quoted(full))
	}
	switch name {
	case "edit_file":
		old, _ := textutil.string_field(arguments, "old_text")
		new_text, _ := textutil.string_field(arguments, "new_text")
		fmt.sbprintf(&b, `,"content":[{{"type":"diff","path":%s,"oldText":%s,"newText":%s}}]`, quoted(full), quoted(old), quoted(new_text))
	case "write_file":
		content, _ := textutil.string_field(arguments, "content")
		fmt.sbprintf(&b, `,"content":[{{"type":"diff","path":%s,"oldText":null,"newText":%s}}]`, quoted(full), quoted(content))
	case:
		if valid {
			data, _ := json.marshal(textutil.whole_numbers(arguments), {sort_maps_by_key = true}, context.temp_allocator)
			fmt.sbprintf(&b, `,"rawInput":%s`, string(data))
		}
	}
	update(s, strings.to_string(b))
}

@(private)
title_of :: proc(name: string, arguments: json.Object) -> string {
	for key in ([]string{"command", "path", "pattern", "url", "name", "task", "question"}) {
		if value, ok := textutil.string_field(arguments, key); ok && value != "" {
			line := textutil.printable_line(value, context.temp_allocator)
			if strings.rune_count(line) > 100 {
				line = strings.concatenate({strings.cut(line, 0, 100), "..."}, context.temp_allocator)
			}
			return line if key == "command" else fmt.tprintf("%s %s", name, line)
		}
	}
	return name
}

@(private)
tool_result :: proc(s: ^Session, event: json.Object, text: string) {
	id, _ := textutil.string_field(event, "id")
	failed, _ := event["failed"].(json.Boolean)
	name := ""
	#reverse for call, i in s.calls {
		if call.id == id {
			name = strings.clone(call.name, context.temp_allocator)
			delete(call.id)
			delete(call.name)
			ordered_remove(&s.calls, i)
			break
		}
	}
	if name == "todo" {
		return
	}
	status := "failed" if failed else "completed"
	if !failed && (name == "edit_file" || name == "write_file") { // the diff says more
		update(s, fmt.tprintf(`"tool_call_update","toolCallId":%s,"status":"%s"`, quoted(id), status))
		return
	}
	update(s, fmt.tprintf(`"tool_call_update","toolCallId":%s,"status":"%s","content":[{{"type":"content","content":{{"type":"text","text":%s}}}}]`, quoted(id), status, quoted(text)))
}

@(private)
plan :: proc(s: ^Session, arguments: json.Object) {
	tasks, _ := arguments["tasks"].(json.Array)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `"plan","entries":[`)
	for value, i in tasks {
		task, _ := value.(json.Object)
		text, _ := textutil.string_field(task, "text")
		given, _ := textutil.string_field(task, "status")
		status := "pending"
		switch given {
		case "doing": status = "in_progress"
		case "done":  status = "completed"
		}
		fmt.sbprintf(&b, `%s{{"content":%s,"priority":"medium","status":"%s"}}`, "," if i > 0 else "", quoted(text), status)
	}
	strings.write_string(&b, "]")
	update(s, strings.to_string(b))
}

// ------------------------------------------------------------------- questions

@(private)
drop_question :: proc(s: ^Session) {
	delete(s.question.text)
	delete(s.question.always)
	for option in s.question.options {
		delete(option)
	}
	delete(s.question.options)
	s.question = {}
}

@(private)
reply :: proc(s: ^Session, text: string) {
	drop_question(s)
	client.send(&s.child, {type = "answer", text = text})
}

// Asks the editor, unless it was asked already.
@(private)
ask_now :: proc(s: ^Session) {
	q := &s.question
	if q.number == 0 || !q.held {
		return
	}
	if s.connection == nil {
		if !s.hub.patient {
			reply(s, "n")
		}
		return
	}
	q.held = false
	if q.open && len(q.options) == 0 && !s.connection.types {
		// There is no way to type an answer to a question of this protocol.
		reply(s, "(The user cannot type here. Put this question at the end of your reply and stop.)")
		return
	}
	b := strings.builder_make(context.temp_allocator)
	call := fmt.tprintf("question-%d", q.number)
	if s.started && len(s.calls) > 0 {
		call = s.calls[len(s.calls) - 1].id
	}
	fmt.sbprintf(&b, `{{"jsonrpc":"2.0","id":%d,"method":"session/request_permission","params":{{"sessionId":%s,"toolCall":{{"toolCallId":%s,"title":%s,"status":"pending"`, q.number, quoted(s.id), quoted(call), quoted(first_line(q.text)))
	if strings.contains(q.text, "\n") {
		fmt.sbprintf(&b, `,"content":[{{"type":"content","content":{{"type":"text","text":%s}}}}]`, quoted(q.text))
	}
	strings.write_string(&b, `},"options":[`)
	if q.open {
		for option, i in q.options {
			fmt.sbprintf(&b, `{{"optionId":"%d","name":%s,"kind":"allow_once"}},`, i + 1, quoted(option))
		}
		strings.write_string(&b, `{"optionId":"n","name":"None of these","kind":"reject_once"}`)
	} else {
		strings.write_string(&b, `{"optionId":"y","name":"Yes","kind":"allow_once"},`)
		if q.always != "" {
			fmt.sbprintf(&b, `{{"optionId":"a","name":%s,"kind":"allow_always"}},`, quoted(fmt.tprintf("Always: %s", q.always)))
		}
		strings.write_string(&b, `{"optionId":"n","name":"No","kind":"reject_once"}`)
	}
	strings.write_string(&b, `],"_meta":{"openvoid/typing":true}}}` if q.open && s.connection.types else "]}}")
	put(s.connection, "%s", strings.to_string(b))
}

@(private)
first_line :: proc(text: string) -> string {
	line, _, _ := strings.partition(text, "\n")
	return line
}

// The answer to a question. Everything unclear is a no.
@(private)
answered :: proc(c: ^Connection, number: int, response: json.Object) {
	for s in c.hub.sessions {
		if s.connection != c || number == 0 || s.question.number != number || s.question.held {
			continue
		}
		outcome, _ := response["outcome"].(json.Object)
		kind, _ := textutil.string_field(outcome, "outcome")
		option, _ := textutil.string_field(outcome, "optionId")
		choice := "n"
		more, _ := outcome["_meta"].(json.Object)
		typed, _ := textutil.string_field(more, "openvoid/text")
		typed = strings.trim_space(typed)
		if kind == "selected" && s.question.open && c.types && typed != "" {
			reply(s, typed)
			return
		}
		if kind == "selected" {
			if s.question.open {
				if at, is_number := strconv.parse_int(option, 10); is_number && at >= 1 && at <= len(s.question.options) {
					choice = option
				}
			} else if option == "y" || option == "a" && s.question.always != "" {
				choice = option
			}
		}
		if s.question.open && choice == "n" {
			choice = "" // no answer
		}
		reply(s, choice)
		return
	}
}
