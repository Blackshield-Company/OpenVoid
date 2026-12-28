package mcp

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

import "../interrupt"
import "../textutil"
import "../web"

// Servers behind a URL ("Streamable HTTP"): each message is a POST of its own,
// and the answer is JSON or a stream of events.

@(private)
NO_ANSWER :: -1 // for messages that get none

@(private)
is_remote :: proc(server: ^Server) -> bool {
	return server.url != ""
}

// One message on its way, and what came back.
@(private)
Exchange :: struct {
	server:   ^Server,
	id:       int,
	position: int, // of the first line of the stream that was not looked at
	event:    strings.Builder,
	result:   json.Object,
	problem:  string,
	answered: bool,
}

// The first message of a session.
@(private)
introduce :: proc(server: ^Server) -> (hello: json.Object, problem: string) {
	forget(server)
	hello, problem, _ = post(server, INITIALIZE, 0, START_TIMEOUT)
	if problem == "" {
		version, _ := textutil.string_field(hello, "protocolVersion")
		if version == "" || len(version) > 40 || !is_one_line(version) {
			version = PROTOCOL_VERSION
		}
		server.version = strings.clone(version, runtime.heap_allocator())
	}
	return
}

@(private)
reopen :: proc(server: ^Server) -> (problem: string) {
	_, problem = introduce(server)
	if problem != "" {
		return
	}
	problem = send(server, INITIALIZED, START_TIMEOUT)
	if problem != "" {
		forget(server)
	}
	return
}

// Like `request`. A server may forget a session at any time; then a new one is
// started, once.
@(private)
ask :: proc(server: ^Server, message: string, id: int, timeout: time.Duration) -> (result: json.Object, problem: string) {
	if server.version == "" {
		if problem = reopen(server); problem != "" {
			return
		}
	}
	lost: bool
	result, problem, lost = post(server, message, id, timeout)
	if !lost {
		return
	}
	if problem = reopen(server); problem != "" {
		return
	}
	result, problem, _ = post(server, message, id, timeout)
	return
}

// Gets a new token when the old one has ended.
@(private)
post :: proc(server: ^Server, message: string, id: int, timeout: time.Duration) -> (result: json.Object, problem: string, lost: bool) {
	renewed := server.login.access != "" && is_old(server.login) && renew(server)
	result, problem, lost = post_once(server, message, id, timeout)
	if server.refused && server.login.access != "" && !renewed && renew(server) {
		result, problem, lost = post_once(server, message, id, timeout)
	}
	return
}

@(private)
post_once :: proc(server: ^Server, message: string, id: int, timeout: time.Duration) -> (result: json.Object, problem: string, lost: bool) {
	server.refused = false
	exchange := Exchange{server = server, id = id, event = strings.builder_make(context.temp_allocator)}
	reply := web.request(
		"POST", server.url, headers_for(server), message, timeout,
		header = "Mcp-Session-Id", watch = read_events if id != NO_ANSWER else nil, data = &exchange,
	)
	if exchange.answered {
		remember(server, reply.header, id)
		return exchange.result, exchange.problem, false
	}
	if reply.status == 0 {
		if interrupt.requested() {
			if id > 0 {
				web.request("POST", server.url, headers_for(server), fmt.tprintf(`{{"jsonrpc":"2.0","method":"notifications/cancelled","params":{{"requestId":%d}}}}`, id), time.Second, final = true)
			}
			return nil, "cancelled by the user", false
		}
		return nil, fmt.tprintf("cannot reach the MCP server: %s", reply.problem), false
	}
	server.refused = reply.status == 401
	forgotten := reply.status == 404 && server.session != "" // then the body does not matter
	if id != NO_ANSWER && !server.refused && !forgotten && reply.type != "text/event-stream" {
		// Also with a status that says that something is wrong.
		if result, problem, exchange.answered = handle(server, reply.body, id); exchange.answered {
			remember(server, reply.header, id)
			return
		}
	}
	switch reply.status {
	case 200 ..< 300:
		if id != NO_ANSWER {
			problem = "the MCP server sent no answer"
		}
	case 401, 403:
		problem = refusal(server, reply)
	case 404:
		problem = "the MCP server has nothing at this address (status 404)"
		lost = forgotten
	case 300 ..< 400:
		problem = fmt.tprintf("the MCP server has moved (status %d); put its new address in mcp.json", reply.status)
	case:
		line, _, _ := strings.partition(strings.trim_space(reply.body), "\n")
		line = strings.to_valid_utf8(textutil.cut_text(line, 300), "\ufffd", context.temp_allocator)
		problem = strings.trim_right(fmt.tprintf("the MCP server answered with status %d: %s", reply.status, textutil.printable(line, context.temp_allocator)), ": ")
	}
	return
}

@(private)
refusal :: proc(server: ^Server, reply: web.Reply) -> string {
	advice: string
	switch {
	case names_header(server.headers, "Authorization"):
		advice = "the token in \"headers\" may be wrong"
	case reply.status == 403 && challenge_value(reply.challenge, "error") == "insufficient_scope":
		scope := challenge_value(reply.challenge, "scope")
		for i in 0 ..< len(scope) {
			switch scope[i] {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', ' ', ':', '/', '.', '_', '-':
			case:
				scope = "" // the user may paste this into a shell
			}
			if scope == "" || len(scope) > 500 {
				scope = ""
				break
			}
		}
		advice = strings.trim_right(fmt.tprintf("it wants more rights; run: openvoid mcp login %s %s", server.name, scope), " ")
	case:
		advice = fmt.tprintf("to log in, run: openvoid mcp login %s", server.name)
	}
	return fmt.tprintf("the MCP server refused the access (status %d); %s", reply.status, advice)
}

@(private)
headers_for :: proc(server: ^Server) -> []string {
	headers := make([dynamic]string, context.temp_allocator)
	append(&headers, "Content-Type: application/json", "Accept: application/json, text/event-stream")
	append(&headers, ..server.headers)
	if server.login.access != "" {
		append(&headers, fmt.tprintf("Authorization: Bearer %s", server.login.access))
	}
	if server.session != "" {
		append(&headers, fmt.tprintf("Mcp-Session-Id: %s", server.session))
	}
	if server.version != "" {
		append(&headers, fmt.tprintf("MCP-Protocol-Version: %s", server.version))
	}
	return headers[:]
}

// The answer to the first message may name a session.
@(private)
remember :: proc(server: ^Server, session: string, id: int) {
	if id == 0 && session != "" && len(session) <= 1024 && is_one_line(session) {
		delete(server.session, runtime.heap_allocator())
		server.session = strings.clone(session, runtime.heap_allocator())
	}
}

@(private)
forget :: proc(server: ^Server) {
	delete(server.session, runtime.heap_allocator())
	delete(server.version, runtime.heap_allocator())
	server.session, server.version = "", ""
}

// Handles each event as soon as it is complete, because the server may want
// something itself before it answers. Finds nothing in a body that is JSON.
@(private)
read_events :: proc(data: rawptr, body: string) -> (enough: bool) {
	e := (^Exchange)(data)
	for !e.answered {
		end := strings.index_byte(body[e.position:], '\n')
		if end < 0 {
			break
		}
		line := strings.trim_suffix(body[e.position:][:end], "\r")
		e.position += end + 1
		switch {
		case strings.has_prefix(line, "data:"):
			if strings.builder_len(e.event) > 0 {
				strings.write_byte(&e.event, '\n')
			}
			strings.write_string(&e.event, strings.trim_prefix(line[len("data:"):], " "))
		case line == "" && strings.builder_len(e.event) > 0:
			e.result, e.problem, e.answered = handle(e.server, strings.clone(strings.to_string(e.event), context.temp_allocator), e.id)
			strings.builder_reset(&e.event)
		}
	}
	return e.answered
}

// Ends the session. Not every server lets a client do that, so the answer does
// not matter.
@(private)
leave :: proc(server: ^Server) {
	if server.session != "" {
		web.request("DELETE", server.url, headers_for(server), timeout = time.Second, final = true)
	}
	forget(server)
	server.alive = false
}
