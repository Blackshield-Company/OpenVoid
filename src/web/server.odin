package web

import "core:crypto/hash"
import "core:encoding/base64"
import "core:net"
import "core:strings"
import "core:sys/linux"
import "core:time"
import "core:unicode/utf8"

// The other side of a WebSocket: a program connects to OpenVoid.

MAX_HEAD  :: 16 * 1024
HEAD_TIME :: 10 * time.Second

// The start of an HTTP request. In the temp allocator.
Head :: struct {
	method, path: string,
	lines:        string, // the headers
	rest:         []byte, // what came after it already
}

read_head :: proc(socket: net.TCP_Socket) -> (head: Head, ok: bool) {
	net.set_option(socket, .Receive_Timeout, HEAD_TIME)
	data := make([dynamic]byte, context.temp_allocator)
	start := time.tick_now()
	for len(data) < MAX_HEAD && time.tick_since(start) < HEAD_TIME {
		block: [2048]byte
		count, err := net.recv_tcp(socket, block[:])
		if err != nil || count == 0 {
			return
		}
		append(&data, ..block[:count])
		end := strings.index(string(data[:]), "\r\n\r\n")
		if end < 0 {
			continue
		}
		first, _, lines := strings.partition(string(data[:end]), "\r\n")
		words := strings.split(first, " ", context.temp_allocator)
		if len(words) != 3 || !strings.has_prefix(words[2], "HTTP/1.") {
			return
		}
		return {words[0], words[1], lines, data[end + 4:]}, true
	}
	return
}

// "" if it is missing.
head_value :: proc(head: Head, name: string) -> string {
	lines := head.lines
	for line in strings.split_lines_iterator(&lines) {
		key, colon, value := strings.partition(line, ":")
		if colon != "" && strings.equal_fold(key, name) {
			return strings.trim_space(value)
		}
	}
	return ""
}

// For a value such as "keep-alive, Upgrade".
has_word :: proc(value, word: string) -> bool {
	for part in strings.split(value, ",", context.temp_allocator) {
		if strings.equal_fold(strings.trim_space(part), word) {
			return true
		}
	}
	return false
}

// Agrees to the WebSocket that the head asks for. `protocol` is one that the
// client offered, or "".
accept_socket :: proc(socket: net.TCP_Socket, head: Head, protocol := "") -> bool {
	key := head_value(head, "Sec-WebSocket-Key")
	if head.method != "GET" || !has_word(head_value(head, "Upgrade"), "websocket") || !has_word(head_value(head, "Connection"), "upgrade") ||
	   head_value(head, "Sec-WebSocket-Version") != "13" || key == "" {
		return false
	}
	digest := hash.hash_string(.Insecure_SHA1, strings.concatenate({key, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"}, context.temp_allocator), context.temp_allocator)
	answer, _ := base64.encode(digest, allocator = context.temp_allocator)
	chosen := strings.concatenate({"Sec-WebSocket-Protocol: ", protocol, "\r\n"}, context.temp_allocator) if protocol != "" else ""
	return send_all(socket, transmute([]byte)strings.concatenate({
		"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ", answer, "\r\n", chosen, "\r\n",
	}, context.temp_allocator))
}

Frame_Kind :: enum u8 {
	Continuation = 0,
	Text         = 1,
	Binary       = 2,
	Close        = 8,
	Ping         = 9,
	Pong         = 10,
}

// Frames of a server are not masked. The caller sends one at a time.
send_frame :: proc(socket: net.TCP_Socket, kind: Frame_Kind, data: []byte) -> bool {
	head: [10]byte
	head[0] = 0x80 | u8(kind)
	size := 2
	switch {
	case len(data) < 126:
		head[1] = u8(len(data))
	case len(data) < 1 << 16:
		head[1], head[2], head[3] = 126, u8(len(data) >> 8), u8(len(data))
		size = 4
	case:
		head[1] = 127
		for i in 0 ..< 8 {
			head[2 + i] = u8(u64(len(data)) >> uint(56 - 8 * i))
		}
		size = 10
	}
	return send_all(socket, head[:size]) && send_all(socket, data)
}

send_all :: proc(socket: net.TCP_Socket, data: []byte) -> bool {
	rest := data
	for len(rest) > 0 {
		// Not `net.send_tcp`: a connection that is gone must not raise a signal.
		count, err := linux.send(linux.Fd(socket), rest, {.NOSIGNAL})
		if err == .EINTR {
			continue
		}
		if err != .NONE || count <= 0 {
			return false
		}
		rest = rest[count:]
	}
	return true
}

// Reads messages of a client.
Listener :: struct {
	socket:  net.TCP_Socket,
	buffer:  [dynamic]byte, // received
	message: [dynamic]byte, // the parts so far
	inside:  bool, // a message that has more parts
	limit:   int,
}

listener_destroy :: proc(l: ^Listener) {
	delete(l.buffer)
	delete(l.message)
}

// The next message, ping or close. The data is valid until the next call. Not
// `ok` when the connection is gone or breaks the rules.
listen :: proc(l: ^Listener) -> (kind: Frame_Kind, data: []byte, ok: bool) {
	if !l.inside {
		clear(&l.message)
	}
	for {
		fill(l, 2) or_return
		final, given := l.buffer[0] & 0x80 != 0, l.buffer[0] & 0x0f
		length := u64(l.buffer[1] & 0x7f)
		if l.buffer[0] & 0x70 != 0 || l.buffer[1] & 0x80 == 0 { // no extensions, and clients must mask
			return
		}
		at := 2
		switch length {
		case 126:
			fill(l, 4) or_return
			length, at = u64(l.buffer[2]) << 8 | u64(l.buffer[3]), 4
		case 127:
			fill(l, 10) or_return
			length, at = 0, 10
			for i in 2 ..< 10 {
				length = length << 8 | u64(l.buffer[i])
			}
		}
		if length > u64(l.limit) || len(l.message) + int(length) > l.limit {
			return
		}
		fill(l, at + 4 + int(length)) or_return
		mask := [4]byte{l.buffer[at], l.buffer[at + 1], l.buffer[at + 2], l.buffer[at + 3]}
		body := l.buffer[at + 4:][:length]
		for &each, i in body {
			each ~= mask[i & 3]
		}
		switch given {
		case 8, 9, 10:
			if !final || length > 125 {
				return
			}
			control := make([]byte, length, context.temp_allocator)
			copy(control, body)
			remove_range(&l.buffer, 0, at + 4 + int(length))
			return Frame_Kind(given), control, true
		case 0, 1:
			if (given == 0) != l.inside {
				return
			}
			append(&l.message, ..body)
			remove_range(&l.buffer, 0, at + 4 + int(length))
			l.inside = !final
			if final {
				return .Text, l.message[:], utf8.valid_string(string(l.message[:]))
			}
		case:
			return // binary
		}
	}
}

@(private)
fill :: proc(l: ^Listener, wanted: int) -> bool {
	block: [16 * 1024]byte
	for len(l.buffer) < wanted {
		count, err := linux.recv(linux.Fd(l.socket), block[:], {})
		if err == .EINTR {
			continue
		}
		if err != .NONE || count <= 0 {
			return false
		}
		append(&l.buffer, ..block[:count])
	}
	return true
}
