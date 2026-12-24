// The Agent Client Protocol: editors and apps have conversations with OpenVoid.
// Each session is an `openvoid stdio` process in its folder. See
// docs/editors.md and https://agentclientprotocol.com.
package acp

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../client"
import "../permissions"
import "../session"
import "../textutil"

LIST_LIMIT :: 100

INVALID_REQUEST  :: -32600
NOT_FOUND        :: -32601
INVALID_PARAMS   :: -32602
INTERNAL         :: -32603
UNKNOWN_SESSION  :: -32002

// What all connections share. It must stay where it is.
Hub :: struct {
	program:   string, // openvoid itself
	options:   []string, // for each session
	version:   string,
	home:      string,
	patient:   bool, // work goes on without a connection, and its questions wait for one
	mutex:     sync.Mutex, // for everything below, the sessions, and writing to connections
	sessions:  [dynamic]^Session,
	running:   int, // processes
	asked:     int, // the number of the last question
}

// One editor or app.
Connection :: struct {
	hub:     ^Hub,
	write:   proc(data: rawptr, message: string),
	data:    rawptr,
	greeted: bool,
	types:   bool, // its user can type an answer, see docs/apps.md
}

@(private)
Session :: struct {
	hub:        ^Hub,
	connection: ^Connection, // nil: nobody listens
	child:      client.Client,
	id:         string, // for the editor
	real_id:    string, // of the transcript, "" until it starts
	known:      string, // the name of the transcript that the app was told, "" if it was told none
	folder:     string,
	opening:    string, // id of the request that opened it, as JSON; "" when it is answered
	fresh:      bool, // opened with session/new
	started:    bool,
	ended:      bool, // taken from the list
	work:       [dynamic]Work, // the first one is with the process
	calls:      [dynamic]Call, // tool calls without a result
	question:   Question,
	early:      strings.Builder, // said before there was a prompt
	saying:     [Saying]strings.Builder, // the message that is not complete yet
	state:      State,
	full:       bool, // it started with full access, so it can come back to that
	commands:   string, // the update, as JSON
	configuring: string, // id of a request for a setting that has been made, as JSON
}

@(private)
Saying :: enum {
	Thought,
	Answer,
}

// Something for the process that ends with a result.
@(private)
Work :: struct {
	request: string, // its id as JSON, or "" if nobody waits
	line:    client.Line,
	config:  bool, // the answer is the list of settings
	title:   string,
	quiet:   bool, // what the process says is not for the conversation
}

@(private)
Call :: struct {
	id, name: string,
}

@(private)
Question :: struct {
	number:  int, // 0: there is none
	held:    bool, // until there is a prompt
	text:    string,
	always:  string,
	options: []string,
	open:    bool,
}

@(private)
State :: struct {
	mode, model, effort: string,
	models:              []string,
}

// ---------------------------------------------------------------- messages out

// As JSON, in the temp allocator.
quoted :: proc(text: string) -> string {
	data, _ := json.marshal(strings.to_valid_utf8(text, "\ufffd", context.temp_allocator), {}, context.temp_allocator)
	return string(data)
}

@(private)
put :: proc(c: ^Connection, format: string, args: ..any) {
	if c != nil {
		c.write(c.data, fmt.tprintf(format, ..args))
	}
}

@(private)
respond :: proc(c: ^Connection, request, result: string) {
	if request != "" {
		put(c, `{{"jsonrpc":"2.0","id":%s,"result":%s}}`, request, result)
	}
}

@(private)
fail :: proc(c: ^Connection, request: string, code: int, message: string) {
	if request != "" {
		put(c, `{{"jsonrpc":"2.0","id":%s,"error":{{"code":%d,"message":%s}}}}`, request, code, quoted(message))
	}
}

// `body` starts with the kind: "agent_message_chunk","content":...
@(private)
update :: proc(s: ^Session, body: string) {
	put(s.connection, `{{"jsonrpc":"2.0","method":"session/update","params":{{"sessionId":%s,"update":{{"sessionUpdate":%s}}}}}}`, quoted(s.id), body)
}

@(private)
chunk :: proc(s: ^Session, kind, text: string) {
	if text != "" {
		update(s, fmt.tprintf(`"%s","content":{{"type":"text","text":%s}}`, kind, quoted(text)))
	}
}

// -------------------------------------------------------------------- requests

// One message of the editor.
receive :: proc(c: ^Connection, text: string) {
	message, ok := textutil.parse_object(text, context.temp_allocator)
	sync.guard(&c.hub.mutex)
	if !ok {
		put(c, `{{"jsonrpc":"2.0","id":null,"error":{{"code":-32700,"message":"this is not a JSON object"}}}}`)
		return
	}
	id := ""
	if value, has := message["id"]; has {
		data, _ := json.marshal(textutil.whole_numbers(value), {}, context.temp_allocator)
		id = string(data)
	}
	method, is_request := textutil.string_field(message, "method")
	if !is_request {
		number, _ := message["id"].(json.Float)
		result, _ := message["result"].(json.Object)
		answered(c, int(number), result)
		return
	}
	params, _ := message["params"].(json.Object)
	if method == "initialize" {
		c.greeted = true
		abilities, _ := params["clientCapabilities"].(json.Object)
		more, _ := abilities["_meta"].(json.Object)
		types, _ := more["openvoid/typing"].(json.Boolean)
		c.types = bool(types)
		respond(c, id, fmt.tprintf(
			`{{"protocolVersion":1,"agentInfo":{{"name":"openvoid","title":"OpenVoid","version":%s}},"authMethods":[],` +
			`"agentCapabilities":{{"loadSession":true,"promptCapabilities":{{"image":true,"audio":false,"embeddedContext":true}},` +
			`"mcpCapabilities":{{"http":true,"sse":false}},"sessionCapabilities":{{"list":{{}},"resume":{{}},"close":{{}},"title":{{}}}}}}}}`,
			quoted(c.hub.version),
		))
		return
	}
	if !c.greeted {
		fail(c, id, INVALID_REQUEST, "initialize comes first")
		return
	}
	switch method {
	case "session/new", "session/load", "session/resume":
		open_session(c, id, method, params)
		return
	case "session/list":
		list_sessions(c, id, params)
		return
	case "$/cancel_request":
		data, _ := json.marshal(textutil.whole_numbers(params["requestId"]), {}, context.temp_allocator)
		for s in c.hub.sessions {
			for work, i in s.work {
				if s.connection == c && work.request == string(data) {
					cancel(s, i)
					return
				}
			}
		}
		return
	}
	switch method {
	case "session/prompt", "session/cancel", "session/close", "session/set_mode", "session/set_config_option", "session/set_title":
	case:
		fail(c, id, NOT_FOUND, "there is no such method")
		return
	}
	name, _ := textutil.string_field(params, "sessionId")
	s := find(c, name)
	if s == nil {
		if method == "session/close" {
			respond(c, id, "{}")
		} else {
			fail(c, id, UNKNOWN_SESSION, "there is no such session")
		}
		return
	}
	switch method {
	case "session/prompt":
		line := prompt_line(s, params)
		if line.text == "" && len(line.images) == 0 && line.ctx == "" {
			fail(c, id, INVALID_PARAMS, "the prompt is empty")
			return
		}
		add(s, {request = id, line = line})
		ask_now(s)
	case "session/cancel":
		cancel(s, -1)
	case "session/close":
		more, _ := params["_meta"].(json.Object)
		if only_idle, _ := more["openvoid/idle"].(json.Boolean); bool(only_idle) && len(s.work) > 0 {
			respond(c, id, `{"_meta":{"openvoid/working":true}}`)
			return
		}
		cancel(s, -1)
		end(s)
		respond(c, id, "{}")
	case "session/set_mode":
		mode, _ := textutil.string_field(params, "modeId")
		if !s.started || !allows(s, mode) {
			fail(c, id, INVALID_PARAMS, "there is no such mode")
			return
		}
		client.send(&s.child, {type = "mode", text = mode})
		respond(c, id, "{}")
	case "session/set_config_option":
		config, _ := textutil.string_field(params, "configId")
		value, _ := textutil.string_field(params, "value")
		if !s.started || value == "" || strings.contains_any(value, "\n\r") {
			fail(c, id, INVALID_PARAMS, "there is no such setting")
			return
		}
		switch config {
		case "mode":
			if !allows(s, value) {
				fail(c, id, INVALID_PARAMS, "there is no such mode")
				return
			}
			client.send(&s.child, {type = "mode", text = value})
			set(&s.state.mode, value)
			respond(c, id, fmt.tprintf(`{{"configOptions":%s}}`, settings(s)))
		case "model", "effort":
			known := config == "effort" && strings.contains(EFFORTS, fmt.tprintf(" %s ", value))
			for each in s.state.models {
				known ||= config == "model" && each == value
			}
			if !known {
				fail(c, id, INVALID_PARAMS, "there is no such value")
				return
			}
			add(s, {request = id, config = true, quiet = true, line = {type = "prompt", text = fmt.tprintf("/%s %s", config, value)}})
		case:
			fail(c, id, INVALID_PARAMS, "there is no such setting")
		}
	case "session/set_title":
		title, _ := textutil.string_field(params, "title")
		title = textutil.printable_line(strings.trim_space(title), context.temp_allocator)
		if title == "" {
			fail(c, id, INVALID_PARAMS, "the title is empty")
			return
		}
		add(s, {request = id, title = title, quiet = true, line = {type = "prompt", text = fmt.tprintf("/name %s", title)}})
	}
}

@(private)
EFFORTS :: " default low medium high xhigh max "

// Nobody listens to this connection any more, and it can be freed then. Work that
// has begun is finished. A question waits for somebody else, or is refused.
hang_up :: proc(c: ^Connection) {
	sync.guard(&c.hub.mutex)
	#reverse for s in c.hub.sessions {
		if s.connection == c {
			leave(s)
			if len(s.work) == 0 {
				end(s)
			} else if s.question.number > 0 {
				s.question.held = true
				if !c.hub.patient {
					reply(s, "n")
				}
			}
		}
	}
}

// Ends all sessions and waits until they are gone.
shut_down :: proc(hub: ^Hub) {
	for {
		{
			sync.guard(&hub.mutex)
			#reverse for s in hub.sessions {
				end(s)
			}
			if hub.running == 0 {
				break
			}
		}
		time.sleep(20 * time.Millisecond)
	}
	delete(hub.sessions)
}

// The numbers of requests mean nothing to the next connection.
@(private)
leave :: proc(s: ^Session) {
	s.connection = nil
	set(&s.opening, "")
	set(&s.configuring, "")
	for &work in s.work {
		set(&work.request, "")
	}
}

@(private)
find :: proc(c: ^Connection, id: string) -> ^Session {
	s := find_any(c.hub, id)
	return s if s != nil && s.connection == c else nil
}

@(private)
find_any :: proc(hub: ^Hub, id: string) -> ^Session {
	for s in hub.sessions {
		if id != "" && (s.id == id || s.real_id == id) {
			return s
		}
	}
	return nil
}

// The session with this transcript. One that has gone on to another, with /fork
// or /resume, keeps its first name for the app but is not meant.
@(private)
find_transcript :: proc(hub: ^Hub, id: string) -> ^Session {
	for s in hub.sessions {
		if id != "" && (s.real_id if s.real_id != "" else s.id) == id {
			return s
		}
	}
	return nil
}

@(private)
open_session :: proc(c: ^Connection, id, method: string, params: json.Object) {
	folder, _ := textutil.string_field(params, "cwd")
	root, exists := permissions.canonical(folder, context.temp_allocator)
	if !strings.has_prefix(folder, "/") || !exists || !permissions.is_directory(root) {
		fail(c, id, INVALID_PARAMS, "\"cwd\" must be the absolute path of a folder")
		return
	}
	servers, problem := convert_servers(params)
	if problem != "" {
		fail(c, id, INVALID_PARAMS, problem)
		return
	}
	command := make([dynamic]string, context.temp_allocator)
	hub := c.hub
	append(&command, hub.program)
	append(&command, ..hub.options)
	wanted := ""
	if method != "session/new" {
		wanted, _ = textutil.string_field(params, "sessionId")
		old := find_transcript(hub, wanted)
		if old == nil && strings.has_prefix(wanted, "new-") {
			old = find_any(hub, wanted) // no transcript has such a name
		}
		if old != nil && old.folder == root {
			if len(old.work) > 0 {
				take_over(c, old, wanted, id, method == "session/load")
				return
			}
			if old.real_id != "" {
				wanted = strings.clone(old.real_id, context.temp_allocator)
			}
			if old.connection != c {
				taken(old)
			}
			end(old)
		}
		found := false
		for each in session.list(hub.home, root, max(int), context.temp_allocator) {
			found ||= each.id == wanted
		}
		if !found {
			fail(c, id, UNKNOWN_SESSION, "there is no such session in this folder")
			return
		}
		if other := find_any(hub, wanted); other != nil && other.real_id != "" {
			set(&other.id, other.real_id) // it went on to another transcript
		}
		append(&command, "--resume", wanted)
	}
	append(&command, "stdio", "--setup")
	child, err := client.start(command[:], root)
	if err != nil {
		fail(c, id, INTERNAL, "OpenVoid cannot start")
		return
	}
	s := new(Session)
	s.hub, s.connection, s.child, s.folder = hub, c, child, strings.clone(root)
	s.opening, s.fresh = strings.clone(id), method == "session/new"
	// Never used again, also not after a restart: an app may still have the old one.
	s.id = strings.clone(wanted if wanted != "" else fmt.tprintf("new-%d", time.to_unix_nanoseconds(time.now())))
	append(&hub.sessions, s)
	hub.running += 1
	client.send(&s.child, {type = "setup", servers = servers, history = method == "session/load"})
	thread.create_and_start_with_data(s, listen, self_cleanup = true)
}

// Tells the app that has a session that another one opened it.
@(private)
taken :: proc(s: ^Session) {
	if s.connection != nil {
		update(s, `"session_info_update","_meta":{"openvoid/taken":true}`)
	}
}

// Gives a session that is at work to this connection.
@(private)
take_over :: proc(c: ^Connection, s: ^Session, wanted, id: string, history: bool) {
	if s.connection != nil && s.connection != c {
		for work in s.work {
			fail(s.connection, work.request, INTERNAL, "this session is open somewhere else now")
		}
		taken(s)
		leave(s)
	}
	s.connection = c
	set(&s.id, wanted) // the name this connection knows
	set(&s.known, "")
	if s.question.number > 0 {
		s.question.held = true
	}
	if history {
		if s.started {
			_, _, messages, _ := session.read(s.hub.home, s.real_id, s.folder, context.temp_allocator)
			replay(s, messages)
		}
		for work, i in s.work { // the first one is in the transcript when it has begun
			if !work.quiet && (i > 0 || !s.started) {
				chunk(s, "user_message_chunk", work.line.text)
			}
		}
	}
	respond(c, id, fmt.tprintf(
		`{{"modes":%s,"configOptions":%s,"_meta":{{"openvoid/working":true,"openvoid/count":%d}}}}`,
		modes(s) if s.started else "null", settings(s) if s.started else "null", len(s.work),
	))
	tell_name(s)
	if s.commands != "" {
		update(s, s.commands)
	}
	ask_now(s)
}

// To the form of mcp.json.
@(private)
convert_servers :: proc(params: json.Object) -> (servers: json.Object, problem: string) {
	servers = make(json.Object, context.temp_allocator)
	pairs :: proc(value: json.Value) -> json.Object {
		result := make(json.Object, context.temp_allocator)
		list, _ := value.(json.Array)
		for each in list {
			entry, _ := each.(json.Object)
			name, _ := textutil.string_field(entry, "name")
			result[name] = entry["value"]
		}
		return result
	}
	list, _ := params["mcpServers"].(json.Array)
	for each in list {
		entry, _ := each.(json.Object)
		given, _ := textutil.string_field(entry, "name")
		type, _ := textutil.string_field(entry, "type")
		b := strings.builder_make(context.temp_allocator)
		for char in given {
			switch char {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_': strings.write_rune(&b, char)
			case:                                                 strings.write_byte(&b, '_')
			}
		}
		name := strings.to_string(b)
		name = name[:min(len(name), 24)]
		server := make(json.Object, context.temp_allocator)
		switch type {
		case "", "stdio":
			command := make(json.Array, context.temp_allocator)
			append(&command, entry["command"])
			arguments, _ := entry["args"].(json.Array)
			append(&command, ..arguments[:])
			server["command"], server["env"] = command, pairs(entry["env"])
		case "http":
			server["url"], server["headers"] = entry["url"], pairs(entry["headers"])
		case:
			return nil, fmt.tprintf("the MCP server %s uses %q, which is not supported", name, type)
		}
		if name == "" || name in servers {
			return nil, "each MCP server needs a name of its own"
		}
		servers[name] = server
	}
	return
}

@(private)
list_sessions :: proc(c: ^Connection, id: string, params: json.Object) {
	folder, only := textutil.string_field(params, "cwd")
	if only {
		folder = permissions.canonical(folder, context.temp_allocator) or_else folder
	}
	b := strings.builder_make(context.temp_allocator)
	known := session.list(c.hub.home, folder, LIST_LIMIT, context.temp_allocator)
	// Those that have no transcript yet, such as one that asks about its folder.
	#reverse for s in c.hub.sessions {
		if len(s.work) == 0 || only && s.folder != folder {
			continue
		}
		listed := false
		for each in known {
			listed ||= each.id == s.real_id
		}
		if !listed {
			now, _ := time.time_to_rfc3339(time.now(), allocator = context.temp_allocator)
			title := strings.cut(first_line(s.work[0].line.text), 0, 100)
			fmt.sbprintf(&b, `{{"sessionId":%s,"cwd":%s,"title":%s,"updatedAt":%s,"_meta":{{"openvoid/working":true,"openvoid/asks":%t}}}},`, quoted(s.id), quoted(s.folder), quoted(title), quoted(now), s.question.number > 0)
		}
	}
	for each in known {
		title, _ := strings.replace_all(each.name if each.name != "" else each.title, "\n", " ", context.temp_allocator)
		if strings.rune_count(title) > 100 {
			title = strings.cut(title, 0, 100)
		}
		at_work := find_transcript(c.hub, each.id)
		working := at_work != nil && len(at_work.work) > 0
		updated, _ := time.time_to_rfc3339(each.updated, allocator = context.temp_allocator)
		fmt.sbprintf(&b, `{{"sessionId":%s,"cwd":%s,"title":%s,"updatedAt":%s,"_meta":{{"openvoid/working":%t,"openvoid/asks":%t}}}},`, quoted(each.id), quoted(each.workspace), quoted(title), quoted(updated), working, working && at_work.question.number > 0)
	}
	respond(c, id, fmt.tprintf(`{{"sessions":[%s]}}`, strings.trim_suffix(strings.to_string(b), ",")))
}

// ------------------------------------------------------------------------ work

@(private)
add :: proc(s: ^Session, work: Work) {
	kept := work
	kept.request, kept.title = strings.clone(work.request), strings.clone(work.title)
	kept.line.text, kept.line.ctx = strings.clone(work.line.text), strings.clone(work.line.ctx)
	kept.line.images = make([]string, len(work.line.images))
	for image, i in work.line.images {
		kept.line.images[i] = strings.clone(image)
	}
	append(&s.work, kept)
	if len(s.work) == 1 && s.started {
		begin(s)
	}
}

@(private)
destroy_work :: proc(work: Work) {
	delete(work.request)
	delete(work.title)
	delete(work.line.text)
	delete(work.line.ctx)
	for image in work.line.images {
		delete(image)
	}
	delete(work.line.images)
}

// Hands the first piece of work to the process. The next one follows after the
// result, so it is always clear what a result belongs to.
@(private)
begin :: proc(s: ^Session) {
	if !s.work[0].quiet && strings.builder_len(s.early) > 0 {
		chunk(s, "agent_message_chunk", strings.to_string(s.early))
		strings.builder_reset(&s.early)
	}
	client.send(&s.child, s.work[0].line)
}

// All prompts, or only one.
@(private)
cancel :: proc(s: ^Session, only: int) {
	// A question about the folder comes before the first prompt begins.
	#reverse for work, i in s.work {
		if work.quiet || only >= 0 && i != only {
			continue
		}
		if i == 0 && s.started {
			client.send(&s.child, {type = "stop"}) // the result follows
		} else {
			respond(s.connection, work.request, `{"stopReason":"cancelled"}`)
			destroy_work(work)
			ordered_remove(&s.work, i)
		}
	}
	if s.question.number > 0 && !s.started {
		reply(s, "n")
	}
}

// The process ends by itself then, and its thread frees the session.
@(private)
end :: proc(s: ^Session) {
	if s.ended {
		return
	}
	s.ended = true
	for each, i in s.hub.sessions {
		if each == s {
			ordered_remove(&s.hub.sessions, i)
			break
		}
	}
	fail(s.connection, s.configuring, INTERNAL, "the session is closed")
	if s.opening != "" {
		fail(s.connection, s.opening, INTERNAL, "the session is closed")
		set(&s.opening, "")
	}
	for work in s.work {
		if work.quiet {
			fail(s.connection, work.request, INTERNAL, "the session is closed")
		} else {
			respond(s.connection, work.request, `{"stopReason":"cancelled"}`)
		}
		destroy_work(work)
	}
	clear(&s.work)
	client.finish(&s.child)
}

// What the user wrote, and what the editor adds to it. That is kept apart,
// because "@" in it names no file.
@(private)
prompt_line :: proc(s: ^Session, params: json.Object) -> (line: client.Line) {
	text, added := strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator)
	pictures := make([dynamic]string, context.temp_allocator)
	after_path := false
	join :: proc(b: ^strings.Builder, after_path: ^bool, part: string, is_path: bool) {
		if after_path^ && part != "" && !strings.contains_rune(" \t\n.,;:!?)]'\"", rune(part[0])) {
			strings.write_byte(b, ' ')
		}
		strings.write_string(b, part)
		after_path^ = is_path
	}
	blocks, _ := params["prompt"].(json.Array)
	for value in blocks {
		block, _ := value.(json.Object)
		type, _ := textutil.string_field(block, "type")
		switch type {
		case "text":
			part, _ := textutil.string_field(block, "text")
			join(&text, &after_path, part, false)
		case "image":
			data, _ := textutil.string_field(block, "data")
			append(&pictures, data)
		case "resource_link":
			uri, _ := textutil.string_field(block, "uri")
			join(&text, &after_path, mention(s, uri), true)
		case "resource":
			resource, _ := block["resource"].(json.Object)
			uri, _ := textutil.string_field(resource, "uri")
			content, has_text := textutil.string_field(resource, "text")
			place := plain_path(s, uri)
			join(&text, &after_path, place, true)
			if has_text {
				fmt.sbprintf(&added, "(The user's editor shows %s:\n%s)\n\n", place, content)
			}
		}
	}
	return {type = "prompt", text = strings.trim_space(strings.to_string(text)), ctx = strings.trim_space(strings.to_string(added)), images = pictures[:]}
}

// A file of the workspace becomes "@path", which adds it to the prompt.
@(private)
mention :: proc(s: ^Session, uri: string) -> string {
	path := plain_path(s, uri)
	if strings.has_prefix(uri, "file://") && !strings.has_prefix(path, "/") && !strings.contains_any(path, " \t#") {
		return fmt.tprintf("@%s", path)
	}
	return path
}

// Relative to the workspace, if it is in there.
@(private)
plain_path :: proc(s: ^Session, uri: string) -> string {
	if !strings.has_prefix(uri, "file://") {
		return uri
	}
	b := strings.builder_make(context.temp_allocator)
	rest := uri[len("file://"):]
	for i := 0; i < len(rest); i += 1 {
		if rest[i] == '%' && i + 2 < len(rest) {
			high, low := hex(rest[i + 1]), hex(rest[i + 2])
			if high >= 0 && low >= 0 {
				strings.write_byte(&b, byte(high * 16 + low))
				i += 2
				continue
			}
		}
		strings.write_byte(&b, rest[i])
	}
	path := strings.to_string(b)
	if inside := strings.concatenate({s.folder, "/"}, context.temp_allocator); strings.has_prefix(path, inside) {
		return path[len(inside):]
	}
	return path
}

@(private)
hex :: proc(c: byte) -> int {
	switch c {
	case '0' ..= '9': return int(c - '0')
	case 'a' ..= 'f': return int(c - 'a') + 10
	case 'A' ..= 'F': return int(c - 'A') + 10
	}
	return -1
}

@(private)
set :: proc(text: ^string, value: string) {
	fresh := strings.clone(value)
	delete(text^)
	text^ = fresh
}
