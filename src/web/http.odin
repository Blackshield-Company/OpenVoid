// HTTP requests and WebSockets for the services that OpenVoid talks to, apart
// from the models and the pages that a model reads.
package web

import "base:runtime"
import "core:c"
import "core:strings"
import "core:time"
import "vendor:curl"

import "../interrupt"

MAX_BODY :: 32 * 1024 * 1024

// `status` is 0 if there was no answer; then `problem` says why. In the temp
// allocator.
Reply :: struct {
	status:      int,
	body:        string,
	problem:     string,
	retry_after: time.Duration, // 0 if the server did not say
	type:        string, // of the content, without parameters, in lower case
	header:      string, // the value of the header that the caller asked for
	challenge:   string, // what a refusal says about access (WWW-Authenticate)
}

// Looks at everything received so far, each time more came. True when that is
// enough: the rest is not waited for.
Watch :: proc(data: rawptr, body: string) -> (enough: bool)

@(private)
Collected :: struct {
	ctx:   runtime.Context,
	body:  [dynamic]byte,
	large: bool,
	watch: Watch,
	data:  rawptr,
	done:  bool, // the watcher has seen enough
}

// Does not follow redirects, so headers with a token only go to that host. Ends
// early after Ctrl-C, unless it is `final`: a last word to a server.
request :: proc(
	method, url: string, headers: []string = {}, body := "", timeout := 30 * time.Second,
	header: cstring = nil, watch: Watch = nil, data: rawptr = nil, final := false,
) -> (reply: Reply) {
	handle := curl.easy_init()
	if handle == nil {
		reply.problem = "cannot initialise libcurl"
		return
	}
	defer curl.easy_cleanup(handle)
	list := header_list(headers)
	defer curl.slist_free_all(list)

	collected := Collected{ctx = context, body = make([dynamic]byte, context.temp_allocator), watch = watch, data = data}
	error_buffer: [curl.ERROR_SIZE]byte
	curl.easy_setopt(handle, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(handle, .PROTOCOLS_STR, cstring("http,https"))
	if strings.has_prefix(url, "http://127.0.0.1:") {
		curl.easy_setopt(handle, .NOPROXY, cstring("*"))
	}
	curl.easy_setopt(handle, .HTTPHEADER, list)
	if method != "GET" {
		curl.easy_setopt(handle, .CUSTOMREQUEST, strings.clone_to_cstring(method, context.temp_allocator))
		curl.easy_setopt(handle, .POSTFIELDS, strings.clone_to_cstring(body, context.temp_allocator))
		curl.easy_setopt(handle, .POSTFIELDSIZE, c.long(len(body)))
	}
	curl.easy_setopt(handle, .CONNECTTIMEOUT, c.long(15))
	curl.easy_setopt(handle, .TIMEOUT_MS, c.long(time.duration_milliseconds(timeout)))
	curl.easy_setopt(handle, .NOSIGNAL, c.long(1)) // several threads
	curl.easy_setopt(handle, .ERRORBUFFER, &error_buffer[0])
	curl.easy_setopt(handle, .WRITEFUNCTION, curl.write_callback(on_body))
	curl.easy_setopt(handle, .WRITEDATA, &collected)
	if !final {
		curl.easy_setopt(handle, .NOPROGRESS, c.long(0))
		curl.easy_setopt(handle, .XFERINFOFUNCTION, curl.xferinfo_callback(on_progress))
	}

	code := curl.easy_perform(handle)
	if code != .E_OK && !collected.done {
		reply.problem = "the answer is too large" if collected.large else explain(code, &error_buffer)
		return
	}
	status: c.long
	curl.easy_getinfo(handle, .RESPONSE_CODE, &status)
	seconds: curl.off_t
	curl.easy_getinfo(handle, .RETRY_AFTER, &seconds)
	reply.status, reply.body = int(status), string(collected.body[:])
	reply.retry_after = time.Duration(max(seconds, 0)) * time.Second
	type: cstring
	curl.easy_getinfo(handle, .CONTENT_TYPE, &type)
	plain, _, _ := strings.partition(string(type), ";")
	reply.type = strings.to_lower(strings.trim_space(plain), context.temp_allocator)
	if header != nil {
		found: ^curl.header
		if curl.easy_header(handle, header, 0, transmute(c.uint)curl.H_HEADER, -1, &found) == .E_OK {
			reply.header = strings.clone(string(found.value), context.temp_allocator)
		}
	}
	if status == 401 || status == 403 {
		found: ^curl.header
		for i := 0; curl.easy_header(handle, "WWW-Authenticate", c.size_t(i), transmute(c.uint)curl.H_HEADER, -1, &found) == .E_OK; i += 1 {
			reply.challenge = strings.concatenate({reply.challenge, ", " if i > 0 else "", string(found.value)}, context.temp_allocator)
		}
	}
	return
}

@(private)
header_list :: proc(headers: []string) -> (list: ^curl.slist) {
	for header in headers {
		list = curl.slist_append(list, strings.clone_to_cstring(header, context.temp_allocator))
	}
	return
}

@(private)
explain :: proc(code: curl.code, buffer: ^[curl.ERROR_SIZE]byte) -> string {
	detail := string(cstring(&buffer[0]))
	return strings.clone(detail if detail != "" else string(curl.easy_strerror(code)), context.temp_allocator)
}

@(private)
on_body :: proc "c" (buffer: [^]byte, size, count: c.size_t, user: rawptr) -> c.size_t {
	collected := (^Collected)(user)
	context = collected.ctx
	if len(collected.body) + int(size * count) > MAX_BODY {
		collected.large = true
		return c.size_t(curl.WRITEFUNC_ERROR)
	}
	append(&collected.body, ..buffer[:size * count])
	if collected.watch != nil && collected.watch(collected.data, string(collected.body[:])) {
		collected.done = true
		return c.size_t(curl.WRITEFUNC_ERROR)
	}
	return size * count
}

@(private)
on_progress :: proc "c" (_: rawptr, _, _, _, _: curl.off_t) -> c.int {
	return 1 if interrupt.requested() else 0
}

// Such as "a b" to "a%20b", for one part of an address. In the temp allocator.
encode :: proc(text: string) -> string {
	HEX := "0123456789ABCDEF"
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(text) {
		switch text[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', '~':
			strings.write_byte(&b, text[i])
		case:
			strings.write_byte(&b, '%')
			strings.write_byte(&b, HEX[text[i] >> 4])
			strings.write_byte(&b, HEX[text[i] & 15])
		}
	}
	return strings.to_string(b)
}
