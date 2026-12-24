package web

import "core:c"
import "core:strings"
import "core:sys/linux"
import "core:time"
import "vendor:curl"

import "../interrupt"

// libcurl has WebSockets by default since 8.11. Older ones were rarely built with them.
NO_WEBSOCKETS :: "the libcurl of this system was built without WebSockets, which Discord and Slack need; version 8.11 or newer has them"

// A WebSocket for text messages. One thread uses it.
Socket :: struct {
	handle: ^curl.CURL,
	buffer: [dynamic]byte, // the start of a message
}

Received :: enum {
	Message,
	Nothing, // in that time, or after Ctrl-C
	Closed,
}

socket_open :: proc(url: string, allocator := context.allocator) -> (s: Socket, problem: string) {
	handle := curl.easy_init()
	if handle == nil {
		return {}, "cannot initialise libcurl"
	}
	error_buffer: [curl.ERROR_SIZE]byte
	curl.easy_setopt(handle, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(handle, .PROTOCOLS_STR, cstring("ws,wss"))
	curl.easy_setopt(handle, .CONNECT_ONLY, c.long(2)) // the handshake too
	curl.easy_setopt(handle, .TIMEOUT_MS, c.long(20_000))
	curl.easy_setopt(handle, .NOSIGNAL, c.long(1))
	curl.easy_setopt(handle, .NOPROGRESS, c.long(0))
	curl.easy_setopt(handle, .XFERINFOFUNCTION, curl.xferinfo_callback(on_progress))
	curl.easy_setopt(handle, .ERRORBUFFER, &error_buffer[0])
	code := curl.easy_perform(handle)
	curl.easy_setopt(handle, .ERRORBUFFER, rawptr(nil)) // it is on the stack
	if code != .E_OK {
		problem = explain(code, &error_buffer)
		if code == .E_UNSUPPORTED_PROTOCOL {
			problem = NO_WEBSOCKETS
		}
		curl.easy_cleanup(handle)
		return
	}
	return {handle, make([dynamic]byte, allocator)}, ""
}

socket_close :: proc(s: ^Socket) {
	if s.handle != nil {
		sent: c.size_t
		code := [2]byte{0x03, 0xe8} // 1000: everything is fine
		curl.ws_send(s.handle, &code[0], 2, &sent, 0, curl.WS_CLOSE)
		curl.easy_cleanup(s.handle)
	}
	delete(s.buffer)
	s^ = {}
}

// The message is valid until the next call.
socket_receive :: proc(s: ^Socket, wait: time.Duration) -> (text: string, result: Received) {
	if s.handle == nil {
		return "", .Closed
	}
	start := time.tick_now()
	block: [16 * 1024]byte
	if len(s.buffer) > 0 && s.buffer[len(s.buffer) - 1] == 0 { // the last one is done
		clear(&s.buffer)
	}
	for !interrupt.requested() {
		count: c.size_t
		frame: ^curl.ws_frame
		#partial switch curl.ws_recv(s.handle, &block[0], len(block), &count, &frame) {
		case .E_OK:
			if .CLOSE in frame.flags {
				return "", .Closed
			}
			if .PING in frame.flags || .PONG in frame.flags {
				continue // curl answers a ping
			}
			if len(s.buffer) + int(count) > MAX_BODY {
				return "", .Closed
			}
			append(&s.buffer, ..block[:count])
			if frame.bytesleft == 0 && .CONT not_in frame.flags {
				append(&s.buffer, 0) // marks a message that was handed out
				return string(s.buffer[:len(s.buffer) - 1]), .Message
			}
		case .E_AGAIN:
			left := wait - time.tick_since(start)
			if left <= 0 {
				return "", .Nothing
			}
			wait_for(s, .IN, min(left, 500 * time.Millisecond))
		case:
			return "", .Closed
		}
	}
	return "", .Nothing
}

socket_send :: proc(s: ^Socket, text: string) -> bool {
	rest := transmute([]byte)text
	start := time.tick_now()
	for len(rest) > 0 && s.handle != nil {
		sent: c.size_t
		#partial switch curl.ws_send(s.handle, raw_data(rest), len(rest), &sent, 0, curl.WS_TEXT) {
		case .E_OK:
			rest = rest[sent:]
		case .E_AGAIN:
			rest = rest[sent:]
			if time.tick_since(start) > 20 * time.Second {
				return false
			}
			wait_for(s, .OUT, 200 * time.Millisecond)
		case:
			return false
		}
	}
	return len(rest) == 0
}

@(private)
wait_for :: proc(s: ^Socket, event: linux.Fd_Poll_Events_Bits, duration: time.Duration) {
	fd: curl.socket_t
	if curl.easy_getinfo(s.handle, .ACTIVESOCKET, &fd) != .E_OK {
		time.sleep(50 * time.Millisecond)
		return
	}
	poll := [1]linux.Poll_Fd{{fd = linux.Fd(fd), events = {.IN} if event == .IN else {.OUT}}}
	linux.poll(poll[:], i32(max(time.duration_milliseconds(duration), 1)))
}
