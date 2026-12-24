package main

import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"

import "acp"
import "app"
import "client"
import "interrupt"
import "sandbox"
import "userfile"
import "web"

SERVE_PORT      :: 4747
MAX_CONNECTIONS :: 16 // that are logged in
MAX_STRANGERS   :: 32 // that are not; then the oldest one has to go

@(private = "file")
Server :: struct {
	hub:     acp.Hub,
	token:   string,
	port:    int,
	codes:   Codes,
	mutex:   sync.Mutex, // for `guests`
	guests:  [dynamic]Guest, // the oldest first
}

@(private = "file")
Guest :: struct {
	socket: net.TCP_Socket,
	known:  bool, // logged in
}

@(private = "file")
Visitor :: struct {
	server: ^Server,
	socket: net.TCP_Socket,
	broken: bool, // under the mutex of the hub
}

// `openvoid serve`: apps on this computer have sessions over a WebSocket, with
// the messages of `openvoid acp`. `openvoid app` also opens the page, or only that if
// the server runs already. See docs/apps.md.
serve_command :: proc(home, port_text: string, full_access, show: bool) -> int {
	port, is_number := SERVE_PORT, true
	if port_text != "" {
		port, is_number = strconv.parse_int(port_text, 10)
	}
	if !is_number || port < 0 || port > 65535 {
		fmt.eprintln("openvoid: --port needs a number up to 65535")
		return EXIT_USAGE
	}
	program, program_err := os.get_executable_path(context.allocator)
	if program_err != nil {
		fmt.eprintln("openvoid: cannot find its own program")
		return EXIT_FAILURE
	}
	token, problem := server_token(home)
	if problem != "" {
		fmt.eprintfln("openvoid: %s", problem)
		return EXIT_FAILURE
	}
	if !sandbox.seal_inherited_files() {
		fmt.eprintln("openvoid: cannot list the open files in /proc/self/fd")
		return EXIT_FAILURE
	}
	listener, err := net.listen_tcp({net.IP4_Loopback, port})
	if err != nil && show && app_is_ours(token, port) {
		if problem = open_app(home, token, port); problem != "" {
			fmt.eprintfln("openvoid: %s", problem)
			return EXIT_FAILURE
		}
		fmt.printfln("OpenVoid runs already on port %d, with the options it was started with.", port)
		return 0
	}
	if err != nil {
		fmt.eprintfln("openvoid: cannot listen on port %d; is it in use? --port takes another one", port)
		return EXIT_FAILURE
	}
	defer net.close(listener)
	endpoint, _ := net.bound_endpoint(listener)
	interrupt.install(terminate = true)
	client.ignore_broken_pipes()

	s := new(Server)
	options := make([dynamic]string)
	if !full_access {
		append(&options, "--no-full-access") // whatever config.json says for the terminal
	}
	given := session_options("app" if show else "serve")
	for i := 0; i < len(given); i += 1 {
		if given[i] == "--port" {
			i += 1
		} else if !strings.has_prefix(given[i], "--port=") {
			append(&options, given[i])
		}
	}
	s.hub = {program = program, version = VERSION, home = home, options = options[:], patient = true}
	s.token, s.port = token, endpoint.port
	fmt.printfln("OpenVoid listens on http://127.0.0.1:%d/. 'openvoid serve token' shows the token for apps.", endpoint.port)
	if full_access {
		fmt.println("Apps have FULL ACCESS to this computer.")
	}
	if show {
		if problem = open_app(home, token, endpoint.port); problem != "" {
			fmt.eprintfln("openvoid: %s", problem)
		}
		fmt.println("OpenVoid works as long as this runs. Ctrl-C ends it.")
	}

	for !interrupt.requested() {
		free_all(context.temp_allocator)
		poll := [1]linux.Poll_Fd{{fd = linux.Fd(listener), events = {.IN}}}
		if count, _ := linux.poll(poll[:], 200); count <= 0 {
			continue
		}
		socket, _, accept_err := net.accept_tcp(listener)
		if accept_err != nil {
			continue
		}
		posix.fcntl(posix.FD(socket), .SETFD, posix.FD_CLOEXEC) // not for the sessions
		sync.guard(&s.mutex)
		strangers := 0
		for guest in s.guests {
			strangers += int(!guest.known)
		}
		if strangers >= 2 * MAX_STRANGERS { // they do not go
			net.close(socket)
			continue
		}
		if strangers >= MAX_STRANGERS {
			skip := strangers - MAX_STRANGERS
			for guest in s.guests {
				if !guest.known {
					if skip == 0 {
						net.shutdown(guest.socket, .Both) // its thread does the rest
						break
					}
					skip -= 1
				}
			}
		}
		append(&s.guests, Guest{socket = socket})
		visitor := new(Visitor)
		visitor^ = {server = s, socket = socket}
		thread.create_and_start_with_data(visitor, visit, self_cleanup = true)
	}
	{
		sync.guard(&s.mutex)
		for guest in s.guests {
			net.shutdown(guest.socket, .Both)
		}
	}
	for {
		{
			sync.guard(&s.mutex)
			if len(s.guests) == 0 {
				break
			}
		}
		time.sleep(20 * time.Millisecond)
	}
	acp.shut_down(&s.hub)
	return 0
}

@(private = "file")
visit :: proc(data: rawptr) {
	v := (^Visitor)(data)
	s := v.server
	converse(v)
	free_all(context.temp_allocator)
	sync.guard(&s.mutex)
	for guest, i in s.guests {
		if guest.socket == v.socket {
			ordered_remove(&s.guests, i)
			break
		}
	}
	net.close(v.socket)
	free(v)
}

// False if there are too many already.
@(private = "file")
admit :: proc(v: ^Visitor) -> bool {
	sync.guard(&v.server.mutex)
	count := 0
	for guest in v.server.guests {
		count += int(guest.known)
	}
	if count >= MAX_CONNECTIONS {
		return false
	}
	for &guest in v.server.guests {
		if guest.socket == v.socket {
			guest.known = true
		}
	}
	return true
}

@(private = "file")
converse :: proc(v: ^Visitor) {
	refuse :: proc(socket: net.TCP_Socket, status: string) {
		web.send_all(socket, transmute([]byte)fmt.tprintf("HTTP/1.1 %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", status))
	}
	net.set_option(v.socket, .Send_Timeout, 5 * time.Second) // others wait for a slow one
	head, ok := web.read_head(v.socket)
	if !ok {
		return
	}
	// The app itself is no secret. Everything it does needs the token.
	if web.head_value(head, "Upgrade") == "" {
		if file, found := app.find(head.path); found && head.method == "GET" {
			web.send_all(v.socket, transmute([]byte)fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %d\r\n%sConnection: close\r\n\r\n", file.type, len(file.data), app.HEADERS))
			web.send_all(v.socket, transmute([]byte)file.data)
			return
		}
		if proof, asked := app_proof(v.server.token, head.path, v.server.port); asked && head.method == "GET" {
			web.send_all(v.socket, transmute([]byte)fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\n%sConnection: close\r\n\r\n%s", len(proof), app.HEADERS, proof))
			return
		}
	}
	// Browsers cannot set a header, so they say in the protocols how they log in: the
	// page of the app with its first messages, others with the token.
	OFFER :: "openvoid.token."
	token := strings.trim_prefix(web.head_value(head, "Authorization"), "Bearer ")
	protocol := ""
	first_message := false
	for each in strings.split(web.head_value(head, "Sec-WebSocket-Protocol"), ",", context.temp_allocator) {
		word := strings.trim_space(each)
		switch {
		case word == "openvoid":              protocol = word
		case word == "openvoid.login":        first_message = true
		case strings.has_prefix(word, OFFER): token = word[len(OFFER):]
		}
	}
	first_message &&= token == "" && protocol != ""
	if !first_message && !same(token, v.server.token) {
		refuse(v.socket, "401 Unauthorized")
		return
	}
	if head.path != "/acp" {
		refuse(v.socket, "404 Not Found")
		return
	}
	if !first_message && !admit(v) {
		refuse(v.socket, "503 Service Unavailable")
		return
	}
	if !web.accept_socket(v.socket, head, protocol) {
		refuse(v.socket, "400 Bad Request")
		return
	}
	listener := web.Listener{socket = v.socket, limit = 4096 if first_message else MAX_INPUT_LINE}
	defer web.listener_destroy(&listener)
	append(&listener.buffer, ..head.rest)
	if first_message {
		if !app_login(&v.server.codes, v.server.token, v.server.port, &listener) || !admit(v) {
			web.send_frame(v.socket, .Close, nil)
			return
		}
		listener.limit = MAX_INPUT_LINE
	}
	net.set_option(v.socket, .Receive_Timeout, time.Duration(0))
	c := acp.Connection{hub = &v.server.hub, data = v, write = proc(data: rawptr, message: string) {
		visitor := (^Visitor)(data)
		if !visitor.broken && !web.send_frame(visitor.socket, .Text, transmute([]byte)message) {
			visitor.broken = true
			net.shutdown(visitor.socket, .Both) // the thread that reads ends the rest
		}
	}}
	defer acp.hang_up(&c)
	for {
		free_all(context.temp_allocator)
		kind, message := web.listen(&listener) or_break
		#partial switch kind {
		case .Text:
			acp.receive(&c, string(message))
		case .Ping:
			sync.guard(&v.server.hub.mutex)
			web.send_frame(v.socket, .Pong, message)
		case .Close:
			sync.guard(&v.server.hub.mutex)
			web.send_frame(v.socket, .Close, message)
			return
		}
	}
}

@(private = "file")
token_path :: proc(home: string) -> string {
	return fmt.tprintf("%s/.config/openvoid/server-token", home)
}

// Made at the first start.
server_token :: proc(home: string) -> (token, problem: string) {
	path := token_path(home)
	data, err := os.read_entire_file(path, context.allocator)
	if err == .Not_Exist {
		bytes: [32]byte
		crypto.rand_bytes(bytes[:])
		fresh := string(hex.encode(bytes[:]))
		if userfile.store(path, transmute([]byte)fresh) != nil {
			return "", fmt.tprintf("cannot write %s", path)
		}
		return fresh, ""
	}
	token = strings.trim_space(string(data))
	info, stat_err := os.stat(path, context.temp_allocator)
	switch {
	case err != nil || stat_err != nil:
		return "", fmt.tprintf("cannot read %s", path)
	case info.mode & os.perm(0o077) != {}:
		return "", fmt.tprintf("others can read %s; run: chmod 600 %s", path, path)
	case len(token) < 32:
		return "", fmt.tprintf("%s is too short; delete it to get a new one", path)
	}
	return
}
