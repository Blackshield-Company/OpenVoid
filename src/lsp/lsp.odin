package lsp

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

import "../interrupt"
import "../permissions"
import "../sandbox"
import "../textutil"
import "../tools"

START_TIMEOUT :: 15 * time.Second
CHECK_TIMEOUT :: 10 * time.Second
// Servers that do not say which text they mean may send a first, empty answer.
SETTLE_TIME   :: 500 * time.Millisecond
MAX_MESSAGE   :: 16 * 1024 * 1024
MAX_ERRORS    :: 10

// All servers of a session. They start when they are first needed.
Servers :: struct {
	gate: ^permissions.Gate,
	list: []Server,
	warn: proc(data: rawptr, message: string),
	data: rawptr,
}

@(private)
Server :: struct {
	using settings: Server_Config,
	state:   enum {
		Waiting,
		Running,
		Failed, // is not tried again
	},
	process:  os.Process,
	input:    ^os.File,
	output:   ^os.File,
	received: [dynamic]byte, // not yet a whole message
	next_id:  int,
	path:     string, // the file that is open in it
	version:  int,
	// The latest news about that file, in the temp allocator.
	news:     json.Array,
	has_news: bool,
	exact:    bool, // it is about the version sent last
}

// `configs` must outlive the servers; so must the gate.
init :: proc(s: ^Servers, configs: []Server_Config, gate: ^permissions.Gate, warn: proc(data: rawptr, message: string), data: rawptr, allocator := context.allocator) {
	s^ = {gate = gate, warn = warn, data = data}
	s.list = make([]Server, len(configs), allocator)
	for config, i in configs {
		s.list[i].settings = config
	}
}

destroy :: proc(s: ^Servers) {
	for &server in s.list {
		stop(&server)
	}
	s^ = {}
}

// What the servers think is wrong with a file, "" if nothing or if none knows.
// `path` is canonical. In the temp allocator.
check :: proc(s: ^Servers, path, content: string) -> string {
	// Without a sandbox, every command needs a question.
	if s == nil || s.gate.isolation == .Unavailable || !is_text(content) {
		return ""
	}
	b := strings.builder_make(context.temp_allocator)
	for &server in s.list {
		if !knows(&server, path) || server.state == .Failed {
			continue
		}
		problem := ""
		if server.state == .Waiting {
			found: bool
			if found, problem = start(&server, s.gate); !found {
				server.state = .Failed // not installed: nothing to report
				continue
			}
		}
		if problem == "" {
			problem = ask(&server, path, content)
		}
		if problem != "" {
			stop(&server)
			if interrupt.requested() {
				break // it may start again later
			}
			server.state = .Failed
			if s.warn != nil {
				s.warn(s.data, fmt.tprintf("the language server %s is not used any more: %s", server.command[0], problem))
			}
			continue
		}
		write_errors(&b, &server)
	}
	return strings.to_string(b)
}

@(private)
is_text :: proc(content: string) -> bool {
	return strings.index_byte(content, 0) < 0 && strings.to_valid_utf8(content, "", context.temp_allocator) == content
}

@(private)
knows :: proc(server: ^Server, path: string) -> bool {
	for end in server.files {
		if strings.has_suffix(path, end) {
			return true
		}
	}
	return false
}

// `found` is false if the program is not there.
@(private)
start :: proc(server: ^Server, gate: ^permissions.Gate) -> (found: bool, problem: string) {
	program := server.command[0]
	if !strings.contains(program, "/") {
		if program, found = sandbox.find_program(program, context.temp_allocator); !found {
			return
		}
	} else if !os.is_file(program) {
		return false, ""
	}
	// A session of its own, so that Ctrl-C does not reach it.
	setsid, has_setsid := sandbox.find_program("setsid", context.temp_allocator)
	if !has_setsid {
		return false, ""
	}

	command := make([dynamic]string, context.temp_allocator)
	append(&command, setsid)
	if gate.isolation == .Sandboxed {
		append(&command, ..permissions.wrapper(gate))
	}
	append(&command, program)
	append(&command, ..server.command[1:])

	// Writing to a server that has died must not end this program.
	action: posix.sigaction_t
	action.sa_handler = proc "c" (_: posix.Signal) {}
	posix.sigaction(.SIGPIPE, &action, nil)

	child_input, input, input_err := os.pipe()
	if input_err != nil {
		return true, "cannot create a pipe"
	}
	defer os.close(child_input)
	output, child_output, output_err := os.pipe()
	if output_err != nil {
		os.close(input)
		return true, "cannot create a pipe"
	}
	defer os.close(child_output)
	process, err := os.process_start({
		working_dir = gate.root,
		command     = command[:],
		env         = tools.child_environment(gate.isolation, context.temp_allocator),
		stdin       = child_input,
		stdout      = child_output,
	})
	if err != nil {
		os.close(input)
		os.close(output)
		return true, os.error_string(err)
	}
	server.process, server.input, server.output, server.state = process, input, output, .Running
	server.received = make([dynamic]byte, runtime.heap_allocator())
	for file in ([]^os.File{input, output}) {
		posix.fcntl(posix.FD(os.fd(file)), .SETFL, posix.O_Flags{.NONBLOCK})
	}

	folder := quoted(to_uri(gate.root))
	server.next_id = 1
	if problem = send(server, fmt.tprintf(
		`{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"processId":null,"rootUri":%s,"workspaceFolders":[{{"uri":%s,"name":"workspace"}}],` +
		`"capabilities":{{"textDocument":{{"synchronization":{{}},"publishDiagnostics":{{"versionSupport":true}}}},"workspace":{{"configuration":true,"workspaceFolders":true}}}}}}}}`,
		folder, folder,
	)); problem != "" {
		return true, problem
	}
	begin := time.tick_now()
	for {
		answered, wrong := receive(server, begin, START_TIMEOUT)
		if wrong != "" {
			return true, wrong
		}
		if answered {
			break
		}
	}
	return true, send(server, `{"jsonrpc":"2.0","method":"initialized","params":{}}`)
}

@(private)
stop :: proc(server: ^Server) {
	if server.state != .Running {
		return
	}
	os.close(server.input)
	posix.killpg(posix.pid_t(server.process.pid), .SIGKILL)
	// Before setsid has run there is no group yet.
	posix.kill(posix.pid_t(server.process.pid), .SIGKILL)
	_, _ = os.process_wait(server.process)
	os.close(server.output)
	delete(server.received)
	delete(server.path, runtime.heap_allocator())
	settings := server.settings
	server^ = {settings = settings}
}

// Shows the server the text and waits for what it says.
@(private)
ask :: proc(server: ^Server, path, content: string) -> (problem: string) {
	// What it still wanted to say about earlier texts.
	for {
		more: bool
		if more, problem = pump(server); problem != "" {
			return
		}
		_, handled := next_message(server)
		if !more && !handled {
			break
		}
	}
	uri := quoted(to_uri(path))
	server.version += 1
	if server.path == path {
		problem = send(server, fmt.tprintf(
			`{{"jsonrpc":"2.0","method":"textDocument/didChange","params":{{"textDocument":{{"uri":%s,"version":%d}},"contentChanges":[{{"text":%s}}]}}}}`,
			uri, server.version, quoted(content),
		))
	} else {
		// Only one is open at a time: commands may change the others on disk.
		if server.path != "" {
			problem = send(server, fmt.tprintf(`{{"jsonrpc":"2.0","method":"textDocument/didClose","params":{{"textDocument":{{"uri":%s}}}}}}`, quoted(to_uri(server.path))))
			if problem != "" {
				return
			}
			delete(server.path, runtime.heap_allocator())
		}
		server.path = strings.clone(path, runtime.heap_allocator())
		problem = send(server, fmt.tprintf(
			`{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":%s,"languageId":%s,"version":%d,"text":%s}}}}}}`,
			uri, quoted(language_id(path)), server.version, quoted(content),
		))
	}
	if problem != "" {
		return
	}
	// Some only check what is saved.
	problem = send(server, fmt.tprintf(`{{"jsonrpc":"2.0","method":"textDocument/didSave","params":{{"textDocument":{{"uri":%s}}}}}}`, uri))
	if problem != "" {
		return
	}

	server.news, server.has_news, server.exact = nil, false, false
	begin := time.tick_now()
	limit := CHECK_TIMEOUT
	for !server.exact {
		had := server.has_news
		_, wrong := receive(server, begin, limit)
		if wrong == TIMED_OUT {
			break // slow, or it has nothing to say
		}
		if wrong != "" {
			return wrong
		}
		if server.has_news && !had {
			limit = min(CHECK_TIMEOUT, time.tick_since(begin) + SETTLE_TIME)
		}
	}
	return ""
}

@(private)
write_errors :: proc(b: ^strings.Builder, server: ^Server) {
	ERROR :: 1
	count := 0
	for value in server.news {
		entry, _ := value.(json.Object)
		severity, given := entry["severity"].(json.Float)
		if given && severity != ERROR {
			continue
		}
		count += 1
		if count > MAX_ERRORS {
			continue
		}
		if count == 1 {
			fmt.sbprintf(b, "\n\n[%s finds errors in this file]\n", server.command[0])
		}
		range, _ := entry["range"].(json.Object)
		first, _ := range["start"].(json.Object)
		line, _ := first["line"].(json.Float)
		message, _ := textutil.string_field(entry, "message")
		message, _ = strings.replace_all(textutil.printable(message, context.temp_allocator), "\n", " ", context.temp_allocator)
		fmt.sbprintfln(b, "line %d: %s", int(line) + 1, textutil.cut_text(message, 500))
	}
	if count > MAX_ERRORS {
		fmt.sbprintfln(b, "and %d more", count - MAX_ERRORS)
	}
}

@(private)
TIMED_OUT :: "no answer in time"

// Waits for one message and deals with it. `answered` if it was the answer to
// `initialize`, the only request there is.
@(private)
receive :: proc(server: ^Server, begin: time.Tick, limit: time.Duration) -> (answered: bool, problem: string) {
	for {
		handled: bool
		if answered, handled = next_message(server); handled {
			return
		}
		if interrupt.requested() {
			return false, "stopped by the user"
		}
		if time.tick_since(begin) > limit {
			return false, TIMED_OUT
		}
		more: bool
		if more, problem = pump(server); problem != "" {
			return
		}
		if !more {
			poll := [1]linux.Poll_Fd{{fd = linux.Fd(os.fd(server.output)), events = {.IN}}}
			linux.poll(poll[:], 50)
		}
	}
}

// Takes what has arrived, without waiting.
@(private)
pump :: proc(server: ^Server) -> (more: bool, problem: string) {
	block: [16 * 1024]byte
	count, err := linux.read(linux.Fd(os.fd(server.output)), block[:])
	switch {
	case err == .EAGAIN, err == .EINTR:
		return false, ""
	case err != .NONE || count == 0:
		return false, "it has stopped"
	}
	append(&server.received, ..block[:count])
	if len(server.received) > MAX_MESSAGE {
		return false, "it sent a message that is too large"
	}
	return true, ""
}

// A header with the length, an empty line, and JSON.
@(private)
next_message :: proc(server: ^Server) -> (answered, handled: bool) {
	text := string(server.received[:])
	end := strings.index(text, "\r\n\r\n")
	if end < 0 {
		return
	}
	length := 0
	header := text[:end]
	for line in strings.split_lines_iterator(&header) {
		name, _, value := strings.partition(line, ":")
		if strings.equal_fold(name, "Content-Length") {
			length, _ = strconv.parse_int(strings.trim_space(value), 10)
		}
	}
	length = clamp(length, 0, MAX_MESSAGE)
	if len(text) < end + 4 + length {
		return
	}
	message, _ := textutil.parse_object(strings.clone(text[end + 4:][:length], context.temp_allocator), context.temp_allocator)
	remove_range(&server.received, 0, end + 4 + length)

	method, has_method := textutil.string_field(message, "method")
	id, has_id := message["id"]
	parameters, _ := message["params"].(json.Object)
	switch {
	case !has_method:
		number, _ := id.(json.Float)
		return number == 1, true
	case has_id:
		// It asks something. There are no settings, and nothing else to do.
		answer := "null"
		if items, has_items := parameters["items"].(json.Array); has_items && method == "workspace/configuration" {
			nulls := strings.repeat("null,", len(items), context.temp_allocator)
			answer = fmt.tprintf("[%s]", strings.trim_suffix(nulls, ","))
		}
		text_id, _ := json.marshal(textutil.whole_numbers(id), {}, context.temp_allocator)
		send(server, fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, string(text_id), answer))
	case method == "textDocument/publishDiagnostics":
		uri, _ := textutil.string_field(parameters, "uri")
		version, has_version := parameters["version"].(json.Float)
		if from_uri(uri) == server.path && (!has_version || int(version) == server.version) {
			server.news, _ = parameters["diagnostics"].(json.Array)
			server.has_news, server.exact = true, has_version
		}
	}
	return false, true
}

@(private)
send :: proc(server: ^Server, message: string) -> (problem: string) {
	rest := transmute([]byte)fmt.tprintf("Content-Length: %d\r\n\r\n%s", len(message), message)
	begin := time.tick_now()
	for len(rest) > 0 {
		count, err := linux.write(linux.Fd(os.fd(server.input)), rest)
		switch {
		case err == .NONE:
			rest = rest[count:]
		case err == .EINTR:
		case err == .EAGAIN:
			// It may be waiting for us to read.
			if _, problem = pump(server); problem != "" {
				return
			}
			poll := [1]linux.Poll_Fd{{fd = linux.Fd(os.fd(server.input)), events = {.OUT}}}
			linux.poll(poll[:], 20)
		case:
			return "it has stopped"
		}
		if len(rest) > 0 && (interrupt.requested() || time.tick_since(begin) > CHECK_TIMEOUT) {
			return "it does not read its input"
		}
	}
	return ""
}

@(private)
to_uri :: proc(path: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "file://")
	for c in transmute([]byte)path {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '_', '.', '~':
			strings.write_byte(&b, c)
		case:
			fmt.sbprintf(&b, "%%%02X", c)
		}
	}
	return strings.to_string(b)
}

// Servers may write the same path in another way.
@(private)
from_uri :: proc(uri: string) -> string {
	path, _ := net.percent_decode(strings.trim_prefix(uri, "file://"), context.temp_allocator)
	return path
}

@(private)
quoted :: proc(text: string) -> string {
	data, _ := json.marshal(text, {}, context.temp_allocator)
	return string(data)
}
