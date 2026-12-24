package main

import "core:crypto"
import "core:crypto/hmac"
import "core:encoding/hex"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import "acp"
import "textutil"
import "web"

// How the page of the app logs in: both sides prove that they know the token, and
// neither sends it. So another program that gets hold of the port, while the page is
// open, learns nothing. The first time the page gets the token for a code, or the
// user types it.

APP_CODE_TIME   :: 2 * time.Minute
PHONE_CODE_TIME :: 10 * time.Minute

@(private)
Codes :: struct {
	mutex: sync.Mutex,
	used:  map[string]i64, // until when they would be valid
}

// In the temp allocator.
@(private)
sign :: proc(token: string, format: string, args: ..any) -> string {
	code: [32]byte
	hmac.sum(.SHA256, code[:], transmute([]byte)fmt.tprintf(format, ..args), transmute([]byte)token)
	return string(hex.encode(code[:], context.temp_allocator))
}

@(private)
random_hex :: proc($N: int) -> string {
	bytes: [N]byte
	crypto.rand_bytes(bytes[:])
	return string(hex.encode(bytes[:], context.temp_allocator))
}

@(private)
same :: proc(a, b: string) -> bool {
	return crypto.compare_constant_time(transmute([]byte)a, transmute([]byte)b) == 1
}

// For a link: works once, and only for a while. In the temp allocator.
make_code :: proc(token: string, valid: time.Duration) -> string {
	until := time.to_unix_seconds(time.time_add(time.now(), valid))
	id := random_hex(8)
	return fmt.tprintf("%d.%s.%s", until, id, sign(token, "openvoid code %d %s", until, id))
}

@(private)
use_code :: proc(codes: ^Codes, token, code: string) -> bool {
	parts := strings.split(code, ".", context.temp_allocator)
	if len(parts) != 3 {
		return false
	}
	until, is_number := strconv.parse_i64(parts[0], 10)
	now := time.to_unix_seconds(time.now())
	if !is_number || until < now || !same(parts[2], sign(token, "openvoid code %d %s", until, parts[1])) {
		return false
	}
	sync.guard(&codes.mutex)
	if parts[1] in codes.used {
		return false
	}
	old := make([dynamic]string, context.temp_allocator)
	for id, end in codes.used {
		if end < now {
			append(&old, id)
		}
	}
	for id in old {
		delete_key(&codes.used, id)
		delete(id)
	}
	codes.used[strings.clone(parts[1])] = until
	return true
}

// Whether the page may see this server under that address. One on this computer must
// name the port of the server: a program on another port could only pass messages on.
@(private)
is_own_host :: proc(host: string, port: int) -> bool {
	name, _, given := strings.partition(host, ":")
	switch name {
	case "127.0.0.1", "localhost": return given == fmt.tprintf("%d", port)
	}
	return host != "" && !strings.has_prefix(host, "[")
}

// The first messages on the connection of a page. True when it is logged in.
app_login :: proc(codes: ^Codes, token: string, port: int, listener: ^web.Listener) -> bool {
	say :: proc(l: ^web.Listener, format: string, args: ..any) -> bool {
		return web.send_frame(l.socket, .Text, transmute([]byte)fmt.tprintf(format, ..args))
	}
	server_nonce := random_hex(32)
	say(listener, `{{"nonce":"%s"}}`, server_nonce) or_return
	kind, message := web.listen(listener) or_return
	for kind == .Ping {
		web.send_frame(listener.socket, .Pong, message) or_return
		kind, message = web.listen(listener) or_return
	}
	if kind != .Text {
		return false
	}
	answer := textutil.parse_object(string(message), context.temp_allocator) or_return
	if code, has_code := textutil.string_field(answer, "code"); has_code {
		if use_code(codes, token, code) {
			say(listener, `{{"token":%s}}`, acp.quoted(token))
		} else {
			say(listener, `{{"error":"This code was used already or is too old."}}`)
		}
		return false // the page comes back with the token
	}
	nonce, _ := textutil.string_field(answer, "nonce")
	host, _ := textutil.string_field(answer, "host")
	proof, _ := textutil.string_field(answer, "proof")
	if len(nonce) != 64 || !same(proof, sign(token, "openvoid client %s %s %s", server_nonce, nonce, host)) {
		say(listener, `{{"error":"OpenVoid did not accept this token.","forget":true}}`)
		return false
	}
	if !is_own_host(host, port) {
		say(listener, `{{"error":"On this computer the address must have the port of the server: %d."}}`, port)
		return false
	}
	return say(listener, `{{"proof":"%s"}}`, sign(token, "openvoid server %s %s %s", server_nonce, nonce, host))
}
