package tests

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

// An HTTP server on 127.0.0.1 that sends fixed replies and records requests.
// It allocates from the heap, because it runs on its own thread.
Fake_Server :: struct {
	socket:   net.TCP_Socket,
	url:      string,
	replies:  []string, // whole HTTP responses; further requests get a 500
	piece:    int,      // bytes per send; 0 sends everything at once
	hold:     string,   // sent again and again after a reply that ends with it
	requests: [dynamic]string,
	thread:   ^thread.Thread,
}

// Must not be moved while it runs.
server_start :: proc(t: ^testing.T, s: ^Fake_Server, replies: []string, piece := 0, hold := "") {
	socket, err := net.listen_tcp({net.IP4_Loopback, 0})
	if err != nil {
		testing.fail_now(t, "cannot listen on 127.0.0.1")
	}
	endpoint, _ := net.bound_endpoint(socket)
	s^ = {
		socket   = socket,
		url      = fmt.tprintf("http://127.0.0.1:%d", endpoint.port),
		replies  = replies,
		piece    = piece,
		hold     = hold,
		requests = make([dynamic]string, runtime.heap_allocator()),
	}
	s.thread = thread.create_and_start_with_poly_data(s, serve)
}

// Stops the server and returns the requests it got, in the temp allocator.
server_stop :: proc(s: ^Fake_Server) -> []string {
	net.shutdown(s.socket, .Both) // wakes accept
	thread.join(s.thread)
	thread.destroy(s.thread)
	net.close(s.socket)

	requests := make([]string, len(s.requests), context.temp_allocator)
	for request, i in s.requests {
		requests[i] = strings.clone(request, context.temp_allocator)
		delete(request, runtime.heap_allocator())
	}
	delete(s.requests)
	return requests
}

@(private = "file")
serve :: proc(s: ^Fake_Server) {
	context.allocator = runtime.heap_allocator()
	for {
		client, _, err := net.accept_tcp(s.socket)
		if err != nil {
			return
		}
		defer net.close(client)
		append(&s.requests, receive(client))

		reply := "HTTP/1.1 500 Unexpected\r\nConnection: close\r\n\r\n"
		if len(s.requests) <= len(s.replies) {
			reply = s.replies[len(s.requests) - 1]
		}
		piece := s.piece if s.piece > 0 else len(reply)
		for start := 0; start < len(reply); start += piece {
			part := reply[start:min(start + piece, len(reply))]
			if _, send_err := net.send_tcp(client, transmute([]byte)part); send_err != nil {
				break
			}
			if s.piece > 0 {
				time.sleep(100 * time.Microsecond)
			}
		}
		if s.hold != "" && strings.has_suffix(reply, s.hold) {
			// Until the client gives up, but never for long.
			for _ in 0 ..< 200 {
				if _, send_err := net.send_tcp(client, transmute([]byte)s.hold); send_err != nil {
					break
				}
				time.sleep(50 * time.Millisecond)
			}
		}
	}
}

@(private = "file")
receive :: proc(client: net.TCP_Socket) -> string {
	b := strings.builder_make()
	block: [4096]byte
	for {
		text := strings.to_string(b)
		if end := strings.index(text, "\r\n\r\n"); end >= 0 {
			length, _ := strconv.parse_int(header_value(text, "Content-Length"))
			if len(text) >= end + 4 + length {
				return text
			}
		}
		count, err := net.recv_tcp(client, block[:])
		if err != nil || count == 0 {
			return strings.to_string(b)
		}
		strings.write_bytes(&b, block[:count])
	}
}

// The value of a header, or "" if it is missing.
header_value :: proc(request, name: string) -> string {
	head, _, _ := strings.partition(request, "\r\n\r\n")
	for line in strings.split_lines_iterator(&head) {
		key, _, value := strings.partition(line, ":")
		if strings.equal_fold(key, name) {
			return strings.trim_space(value)
		}
	}
	return ""
}

request_body :: proc(request: string) -> string {
	_, _, body := strings.partition(request, "\r\n\r\n")
	return body
}

// A 200 response with one server-sent event per JSON text.
event_stream :: proc(events: ..string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
	for event in events {
		fmt.sbprintf(&b, "event: named\ndata: %s\n\n", event)
	}
	return strings.to_string(b)
}

error_reply :: proc(status: int, body: string, headers := "") -> string {
	return fmt.tprintf("HTTP/1.1 %d Error\r\n%sContent-Length: %d\r\nConnection: close\r\n\r\n%s", status, headers, len(body), body)
}
