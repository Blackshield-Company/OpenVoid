package mcp

import "base:runtime"
import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

import "../config"
import "../images"
import "../interrupt"
import "../permissions"
import "../provider"
import "../sandbox"
import "../textutil"
import "../tools"

PROTOCOL_VERSION :: "2025-06-18"
START_TIMEOUT    :: 15 * time.Second
CALL_TIMEOUT     :: 300 * time.Second
MAX_MESSAGE      :: 16 * 1024 * 1024
MAX_RESULT       :: 64 * 1024
MAX_DESCRIPTION  :: 4096
MAX_ERROR_TAIL   :: 4096
MAX_TOOL_PAGES   :: 50
PREFIX           :: "mcp__"

@(private)
INITIALIZE :: `{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"` + PROTOCOL_VERSION +
	`","capabilities":{},"clientInfo":{"name":"openvoid","version":"0"}}}`
@(private)
INITIALIZED :: `{"jsonrpc":"2.0","method":"notifications/initialized"}`

Server :: struct {
	using settings: Server_Config,
	process:        os.Process,
	input, output:  ^os.File, // our ends of its standard input and output
	errors:         ^os.File, // our end of its standard error
	buffer:         [dynamic]byte, // received, but not yet a whole line
	error_tail:     [dynamic]byte, // the last it wrote to standard error
	next_id:        int,
	alive:          bool,
	tool_count:     int,
	session:        string, // of a web service, on the heap
	version:        string, // of the protocol that a web service chose, on the heap
	refused:        bool,   // the last message, for want of access
}

// One offered tool. The strings are in the allocator given to `start`.
Tool :: struct {
	spec:   provider.Tool_Spec,
	server: ^Server,
	name:   string, // as the server calls it
	free:   bool,   // may run without asking
}

Hub :: struct {
	servers: []Server,
	tools:   [dynamic]Tool,
	prompts: []Prompt,
	gate:    ^permissions.Gate,
}

// Starts all servers and asks for their tools. One that fails is reported and
// left out. `allocator` must be an arena that lives as long as the hub.
start :: proc(hub: ^Hub, configured: []Server_Config, gate: ^permissions.Gate, warn: proc(data: rawptr, message: string), data: rawptr, allocator := context.allocator) {
	// Writing to a server that has died must not end this program. A handler
	// instead of SIG_IGN, because commands would inherit the latter.
	action: posix.sigaction_t
	action.sa_handler = proc "c" (_: posix.Signal) {}
	posix.sigaction(.SIGPIPE, &action, nil)

	hub.gate = gate
	servers := slice.filter(configured, proc(s: Server_Config) -> bool { return !s.disabled }, context.temp_allocator)
	hub.servers = make([]Server, len(servers), allocator)
	hub.tools = make([dynamic]Tool, allocator)
	prompts := make([dynamic]Prompt, allocator)
	// All at once: they get ready while the first ones answer.
	problems := make([]string, len(servers), context.temp_allocator)
	for settings, i in servers {
		server := &hub.servers[i]
		server.settings = settings
		if is_remote(server) {
			server.alive = true
			continue
		}
		problems[i] = launch(server)
		if problems[i] == "" {
			send(server, INITIALIZE, START_TIMEOUT)
		}
	}
	for &server, i in hub.servers {
		if problems[i] == "" {
			problems[i] = greet(hub, &server, &prompts, warn, data, allocator)
		}
		if problems[i] != "" {
			stop(&server)
			warn(data, fmt.tprintf("MCP server %s is not available: %s", server.name, problems[i]))
		}
	}
	hub.prompts = prompts[:]
	// A server may have failed after some of its tools were listed.
	#reverse for tool, i in hub.tools {
		if !tool.server.alive {
			ordered_remove(&hub.tools, i)
		}
	}
}

destroy :: proc(hub: ^Hub) {
	for &server in hub.servers {
		stop(&server)
	}
	hub^ = {}
}

specs :: proc(hub: ^Hub, allocator := context.allocator) -> []provider.Tool_Spec {
	result := make([]provider.Tool_Spec, len(hub.tools), allocator)
	for tool, i in hub.tools {
		result[i] = tool.spec
	}
	return result
}

@(private)
launch :: proc(server: ^Server) -> (problem: string) {
	// An own session: Ctrl-C at the prompt must not reach the server.
	setsid, found := sandbox.find_program("setsid", context.temp_allocator)
	if !found {
		return "setsid is not installed"
	}
	child_input, input, input_err := os.pipe()
	if input_err != nil {
		return "cannot create a pipe"
	}
	defer os.close(child_input)
	output, child_output, output_err := os.pipe()
	if output_err != nil {
		os.close(input)
		return "cannot create a pipe"
	}
	defer os.close(child_output)
	errors, child_errors, errors_err := os.pipe()
	if errors_err != nil {
		os.close(input)
		os.close(output)
		return "cannot create a pipe"
	}
	defer os.close(child_errors)

	command := make([dynamic]string, context.temp_allocator)
	append(&command, setsid)
	append(&command, ..server.command)
	env := make([dynamic]string, context.temp_allocator)
	inherited, _ := os.environ(context.temp_allocator)
	for entry in inherited {
		name, _, _ := strings.partition(entry, "=")
		if name != config.ENV_API_KEY && name != config.ENV_ANTHROPIC_API_KEY && !sets(server.env, name) {
			append(&env, entry)
		}
	}
	for pair in server.env {
		append(&env, fmt.tprintf("%s=%s", pair[0], pair[1]))
	}
	home := os.get_env("HOME", context.temp_allocator)
	process, err := os.process_start({
		working_dir = home, // not the workspace: a relative path must not lead there
		command     = command[:],
		env         = env[:],
		stdin       = child_input,
		stdout      = child_output,
		stderr      = child_errors,
	})
	if err != nil {
		os.close(input)
		os.close(output)
		os.close(errors)
		return fmt.tprintf("cannot start it: %s", os.error_string(err))
	}
	server.process, server.input, server.output, server.errors = process, input, output, errors
	server.buffer = make([dynamic]byte, runtime.heap_allocator())
	server.error_tail = make([dynamic]byte, runtime.heap_allocator())
	server.alive = true
	for file in ([]^os.File{input, output, errors}) {
		posix.fcntl(posix.FD(os.fd(file)), .SETFL, posix.O_Flags{.NONBLOCK})
	}
	return ""
}

@(private)
sets :: proc(env: [][2]string, name: string) -> bool {
	for pair in env {
		if pair[0] == name {
			return true
		}
	}
	return false
}

@(private)
stop :: proc(server: ^Server) {
	if is_remote(server) {
		leave(server)
		return
	}
	if server.input == nil {
		return
	}
	// The end of its input asks a server to leave.
	os.close(server.input)
	_, err := os.process_wait(server.process, 300 * time.Millisecond)
	posix.killpg(posix.pid_t(server.process.pid), .SIGKILL)
	if err != nil {
		_, _ = os.process_wait(server.process)
	}
	os.close(server.output)
	os.close(server.errors)
	delete(server.buffer)
	delete(server.error_tail)
	server.input, server.output, server.errors, server.alive = nil, nil, nil, false
}

@(private)
greet :: proc(hub: ^Hub, server: ^Server, prompts: ^[dynamic]Prompt, warn: proc(data: rawptr, message: string), data: rawptr, allocator: runtime.Allocator) -> (problem: string) {
	server.next_id = 1
	hello: json.Object
	if is_remote(server) {
		hello, problem = introduce(server)
	} else {
		hello, problem = receive(server, 0, START_TIMEOUT)
	}
	if problem != "" {
		return
	}
	if problem = send(server, INITIALIZED, START_TIMEOUT); problem != "" {
		return
	}

	abilities, _ := hello["capabilities"].(json.Object)
	// Some servers have tools and do not say so.
	if "tools" in abilities || !("prompts" in abilities) {
		entries: []json.Object
		entries, problem = list_all(server, "tools")
		if problem != "" {
			return
		}
		for entry in entries {
			if complaint := offer(hub, server, entry, allocator); complaint != "" {
				warn(data, fmt.tprintf("MCP server %s: %s", server.name, complaint))
			}
		}
	}
	if "prompts" in abilities {
		entries, prompts_problem := list_all(server, "prompts")
		if prompts_problem != "" {
			warn(data, fmt.tprintf("MCP server %s: no prompts: %s", server.name, prompts_problem))
		}
		for entry in entries {
			add_prompt(prompts, server, entry, allocator)
		}
	}
	for wanted in server.tools {
		if !slice.contains(names_of(hub, server), wanted) {
			warn(data, fmt.tprintf("MCP server %s has no tool named %q", server.name, wanted))
		}
	}
	return ""
}

// All pages of "tools" or "prompts", in the temp allocator.
@(private)
list_all :: proc(server: ^Server, what: string) -> (entries: []json.Object, problem: string) {
	found := make([dynamic]json.Object, context.temp_allocator)
	cursor := ""
	for _ in 0 ..< MAX_TOOL_PAGES {
		parameters := "{}"
		if cursor != "" {
			parameters = fmt.tprintf(`{{"cursor":%s}}`, quoted(cursor))
		}
		result: json.Object
		result, problem = request(server, fmt.tprintf("%s/list", what), parameters, START_TIMEOUT)
		if problem != "" {
			return
		}
		list, _ := result[what].(json.Array)
		for value in list {
			entry, _ := value.(json.Object)
			append(&found, entry)
		}
		more: bool
		cursor, more = textutil.string_field(result, "nextCursor")
		if !more || cursor == "" {
			break
		}
	}
	return found[:], ""
}

@(private)
names_of :: proc(hub: ^Hub, server: ^Server) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	for tool in hub.tools {
		if tool.server == server {
			append(&names, tool.name)
		}
	}
	return names[:]
}

@(private)
offer :: proc(hub: ^Hub, server: ^Server, entry: json.Object, allocator: runtime.Allocator) -> (complaint: string) {
	name, has_name := textutil.string_field(entry, "name")
	if !has_name {
		return "offers a tool without a name"
	}
	if server.tools != nil && !slice.contains(server.tools, name) {
		return ""
	}
	// Model APIs accept only such names, and at most 64 characters.
	full := strings.concatenate({PREFIX, server.name, "__", name}, allocator)
	if !is_plain_name(name) || len(full) > 64 {
		return fmt.tprintf("the name of its tool %q is too long or has special characters", name)
	}
	for tool in hub.tools {
		if tool.spec.name == full {
			return fmt.tprintf("offers the tool %q twice", name)
		}
	}
	_, has_schema := entry["inputSchema"].(json.Object)
	parameters := `{"type":"object","properties":{}}`
	if has_schema {
		parameters = to_text(entry["inputSchema"], allocator)
		// Such as a number that no float can hold. No request could be made with it.
		if _, valid := textutil.parse_object(parameters, context.temp_allocator); !valid {
			return fmt.tprintf("the parameters of its tool %q cannot be sent to a model", name)
		}
	}
	description, _ := textutil.string_field(entry, "description")
	append(&hub.tools, Tool {
		spec   = {full, strings.clone(textutil.cut_text(description, MAX_DESCRIPTION), allocator), parameters},
		server = server,
		name   = strings.clone(name, allocator),
		free   = slice.contains(server.allow, name),
	})
	server.tool_count += 1
	return ""
}

// Runs a tool of a server. For `tools.External`, with the hub as data.
call :: proc(data: rawptr, name, arguments: string, allocator: runtime.Allocator) -> tools.Result {
	hub := (^Hub)(data)
	tool: ^Tool
	for &each in hub.tools {
		if each.spec.name == name {
			tool = &each
		}
	}
	if tool == nil {
		return failed(allocator, fmt.tprintf("unknown tool %q", name))
	}
	if _, ok := textutil.parse_object(arguments, context.temp_allocator); !ok {
		return failed(allocator, "arguments are not a valid JSON object")
	}
	effect := permissions.judge(hub.gate, name, arguments)
	if hub.gate.read_only || !tool.free || effect == .Ask || effect == .Deny {
		place := "It runs outside the sandbox."
		if is_remote(tool.server) {
			place = fmt.tprintf("This goes to %s.", host_of(tool.server.url))
		}
		question := fmt.tprintf("Call %s of the MCP server %s? %s\n%s", tool.name, tool.server.name, place, arguments)
		if denied, allowed := tools.approve(hub.gate, name, arguments, question, allocator); !allowed {
			return denied
		}
	}
	if !tool.server.alive {
		return failed(allocator, "the MCP server has stopped")
	}
	parameters := fmt.tprintf(`{{"name":%s,"arguments":%s}}`, quoted(tool.name), arguments)
	result, problem := request(tool.server, "tools/call", parameters, CALL_TIMEOUT)
	if problem != "" {
		return failed(allocator, without_login(tool.server, problem))
	}
	text, pictures := result_text(result, allocator)
	text = without_login(tool.server, text)
	is_error, _ := result["isError"].(json.Boolean)
	shown := textutil.cut_text(text, MAX_RESULT)
	if len(shown) < len(text) {
		return {fmt.aprintf("%s\n[truncated: first %d of %d bytes]", shown, len(shown), len(text), allocator = allocator), is_error, pictures}
	}
	return {strings.clone(text, allocator), is_error, pictures}
}

// The session knows only the tokens that it started with.
@(private)
without_login :: proc(server: ^Server, text: string) -> string {
	if server.login.access == "" {
		return text
	}
	return textutil.redact(text, {server.login.access, server.login.refresh}, context.temp_allocator)
}

@(private)
result_text :: proc(result: json.Object, allocator: runtime.Allocator) -> (output: string, pictures: []provider.Image) {
	MAX_PICTURES :: 5
	seen := make([dynamic]provider.Image, allocator)
	b := strings.builder_make(context.temp_allocator)
	content, _ := result["content"].(json.Array)
	for value in content {
		item, _ := value.(json.Object)
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '\n')
		}
		type, _ := textutil.string_field(item, "type")
		text, has_text := textutil.string_field(item, "text")
		resource, _ := item["resource"].(json.Object)
		resource_text, has_resource := textutil.string_field(resource, "text")
		switch {
		case has_text:     strings.write_string(&b, text)
		case has_resource: strings.write_string(&b, resource_text)
		case type == "image" && len(seen) < MAX_PICTURES:
			data, _ := textutil.string_field(item, "data")
			image, problem := images.decode(data, allocator)
			if problem == "" {
				append(&seen, image)
				strings.write_string(&b, images.describe(image))
			} else {
				fmt.sbprintf(&b, "[%s]", problem)
			}
		case:              fmt.sbprintf(&b, "[%s content is not supported]", type)
		}
	}
	if structured, has := result["structuredContent"]; has && strings.builder_len(b) == 0 {
		return to_text(structured, context.temp_allocator), nil
	}
	if strings.builder_len(b) == 0 {
		return "(no output)", nil
	}
	return strings.to_string(b), seen[:]
}

// Sends a request and waits for its answer. In the temp allocator.
@(private)
request :: proc(server: ^Server, method, parameters: string, timeout: time.Duration) -> (result: json.Object, problem: string) {
	id := server.next_id
	server.next_id += 1
	message := fmt.tprintf(`{{"jsonrpc":"2.0","id":%d,"method":"%s","params":%s}}`, id, method, parameters)
	if is_remote(server) {
		return ask(server, message, id, timeout)
	}
	problem = send(server, message, timeout)
	if problem != "" {
		return
	}
	return receive(server, id, timeout)
}

// Writes one line. `message` must not contain line breaks outside strings,
// where JSON does not allow them anyway.
@(private)
send :: proc(server: ^Server, message: string, timeout: time.Duration) -> (problem: string) {
	if is_remote(server) {
		_, problem, _ = post(server, message, NO_ANSWER, timeout)
		return
	}
	flat, _ := strings.replace_all(message, "\n", " ", context.temp_allocator)
	flat, _ = strings.replace_all(flat, "\r", " ", context.temp_allocator)
	line := transmute([]byte)strings.concatenate({flat, "\n"}, context.temp_allocator)
	start := time.tick_now()
	for len(line) > 0 {
		count, err := linux.write(linux.Fd(os.fd(server.input)), line)
		switch {
		case err == .NONE:
			line = line[count:]
		case err == .EINTR:
		case err == .EAGAIN:
			wait_for(server, server.input, {.OUT})
			// It may itself wait until somebody reads what it writes.
			if _, problem = pull(server); problem != "" {
				return
			}
		case:
			return stopped(server)
		}
		// After a partial message the server cannot be used any more.
		if len(line) > 0 && (interrupt.requested() || time.tick_since(start) > timeout) {
			server.alive = false
			return "the MCP server does not read its input"
		}
	}
	return ""
}

// Waits for the answer to a request. Answers what the server asks meanwhile.
@(private)
receive :: proc(server: ^Server, id: int, timeout: time.Duration) -> (result: json.Object, problem: string) {
	start := time.tick_now()
	searched := 0
	for {
		for {
			end := bytes.index_byte(server.buffer[searched:], '\n')
			if end < 0 {
				searched = len(server.buffer)
				break
			}
			end += searched
			line := strings.clone(string(server.buffer[:end]), context.temp_allocator)
			rest := len(server.buffer) - end - 1
			copy(server.buffer[:], server.buffer[end + 1:])
			resize(&server.buffer, rest)
			searched = 0
			answered: bool
			result, problem, answered = handle(server, line, id)
			if answered {
				return
			}
		}

		if interrupt.requested() || time.tick_since(start) > timeout {
			send(server, fmt.tprintf(`{{"jsonrpc":"2.0","method":"notifications/cancelled","params":{{"requestId":%d}}}}`, id), time.Second)
			return nil, "cancelled by the user" if interrupt.requested() else fmt.tprintf("no answer within %v", timeout)
		}
		empty: bool
		if empty, problem = pull(server); problem != "" {
			return
		}
		if empty {
			wait_for(server, server.output, {.IN})
		}
	}
}

// Adds what the server has written to the buffer. `empty` if there is nothing.
@(private)
pull :: proc(server: ^Server) -> (empty: bool, problem: string) {
	block: [16 * 1024]byte
	count, err := linux.read(linux.Fd(os.fd(server.output)), block[:])
	switch {
	case err == .EAGAIN:
		return true, ""
	case err == .EINTR:
	case err != .NONE || count == 0:
		return false, stopped(server)
	case:
		append(&server.buffer, ..block[:count])
		if len(server.buffer) > MAX_MESSAGE {
			server.alive = false
			return false, "the MCP server sent a message that is too large"
		}
	}
	return
}

// One message. `answered` if it is the answer to request `id`.
@(private)
handle :: proc(server: ^Server, line: string, id: int) -> (result: json.Object, problem: string, answered: bool) {
	message, ok := textutil.parse_object(strings.trim_space(line), context.temp_allocator)
	if !ok {
		return // some servers print other things as well
	}
	if method, is_request := textutil.string_field(message, "method"); is_request {
		if asked, has_id := message["id"]; has_id {
			text := to_text(asked, context.temp_allocator)
			if method == "ping" {
				send(server, fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":{{}}}}`, text), time.Second)
			} else {
				send(server, fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":-32601,"message":"not supported"}}}}`, text), time.Second)
			}
		}
		return
	}
	number, has_number := message["id"].(json.Float)
	if !has_number || number != f64(id) {
		return // late answer to a request that was given up
	}
	if error, failed := message["error"].(json.Object); failed {
		text, _ := textutil.string_field(error, "message")
		return nil, fmt.tprintf("the MCP server reports: %s", text if text != "" else "an error without details"), true
	}
	object, has_result := message["result"].(json.Object)
	if !has_result {
		return nil, "the MCP server sent an invalid answer", true
	}
	return object, "", true
}

// Returns early enough to notice Ctrl-C.
@(private)
wait_for :: proc(server: ^Server, file: ^os.File, events: linux.Fd_Poll_Events) {
	poll := [2]linux.Poll_Fd{
		{fd = linux.Fd(os.fd(file)), events = events},
		{fd = linux.Fd(os.fd(server.errors)), events = {.IN}},
	}
	linux.poll(poll[:], 50)
	if poll[1].revents != {} && !drain_errors(server) {
		// It closed its standard error, which makes poll return at once.
		linux.poll(poll[:1], 50)
	}
}

// Reads what the server wrote to its standard error, so that it never has to
// wait for us, and keeps the end of it. False when nothing more can come.
@(private)
drain_errors :: proc(server: ^Server) -> (open: bool) {
	for _ in 0 ..< 64 {
		block: [4096]byte
		count, err := linux.read(linux.Fd(os.fd(server.errors)), block[:])
		if err != .NONE || count == 0 {
			return err == .EAGAIN || err == .EINTR
		}
		append(&server.error_tail, ..block[:count])
		if extra := len(server.error_tail) - MAX_ERROR_TAIL; extra > 0 {
			remove_range(&server.error_tail, 0, extra)
		}
	}
	return true
}

// Says why, as far as the server told on its standard error.
@(private)
stopped :: proc(server: ^Server) -> (problem: string) {
	server.alive = false
	drain_errors(server)
	text := strings.trim_space(string(server.error_tail[:]))
	last := text[strings.last_index_byte(text, '\n') + 1:]
	if last == "" {
		return "the MCP server has stopped"
	}
	last = strings.to_valid_utf8(last, "\ufffd", context.temp_allocator)
	return fmt.tprintf("the MCP server has stopped: %s", textutil.printable(textutil.cut_text(last, 500), context.temp_allocator))
}

@(private)
to_text :: proc(value: json.Value, allocator: runtime.Allocator) -> string {
	text, _ := json.marshal(textutil.whole_numbers(value), {sort_maps_by_key = true}, allocator)
	return string(text)
}

@(private)
quoted :: proc(text: string) -> string {
	data, _ := json.marshal(strings.to_valid_utf8(text, "\ufffd", context.temp_allocator), {}, context.temp_allocator)
	return string(data)
}

@(private)
failed :: proc(allocator: runtime.Allocator, text: string) -> tools.Result {
	return {output = strings.clone(text, allocator), failed = true}
}
