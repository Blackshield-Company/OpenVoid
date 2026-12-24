package provider

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:time"
import "vendor:curl"

import "../interrupt"

CONNECT_TIMEOUT_SECONDS :: 10
// So long a request may go without news from the model. Be patient: llama-swap may
// load a model first, and some servers send a long tool call only when it is whole.
MAX_SILENCE :: 600 * time.Second
// After so long the user hears that OpenVoid is waiting.
SILENCE_NOTICE :: 60 * time.Second
MAX_ERROR_BODY :: 4096

// How a request ended. Strings are in the temp allocator.
@(private)
Http_Reply :: struct {
	status:       int,           // 0 if there was no response
	problem:      string,        // set when the transfer failed or was stopped
	body:         string,        // start of the body when the status is not 200
	retry_after:  time.Duration, // 0 if the server did not say
	should_retry: Maybe(bool),   // the x-should-retry header
	silent:       bool,          // stopped after `Watch.limit`
}

// Notices a model that says nothing. Bytes are not enough to tell: servers send
// comments or empty events to keep a connection open, for ever if need be.
@(private)
Watch :: struct {
	limit: time.Duration,
	sink:  Sink,
	news:  time.Tick, // when the model last said something
	told:  bool,      // the user knows about this silence
	over:  bool,
}

@(private)
watch_news :: proc(w: ^Watch) {
	w.news, w.told = time.tick_now(), false
}

@(private)
Transfer :: struct {
	ctx:        runtime.Context,
	handle:     ^curl.CURL,
	parser:     SSE_Parser,
	user:       rawptr,
	handler:    SSE_Handler,
	error_body: [dynamic]byte,
	watch:      ^Watch,
}

// Sends JSON and passes the events of a 200 response to `handler`. Redirects
// are not followed, so headers with a key only go to the host in `url`. The handler
// calls `watch_news` when an event has something from the model.
@(private)
post :: proc(url: string, headers: []string, body: []byte, watch: ^Watch, user: rawptr, handler: SSE_Handler) -> (reply: Http_Reply) {
	handle := curl.easy_init()
	if handle == nil {
		reply.problem = "cannot initialise libcurl"
		return
	}
	defer curl.easy_cleanup(handle)

	list: ^curl.slist
	defer curl.slist_free_all(list)
	list = curl.slist_append(list, "Content-Type: application/json")
	list = curl.slist_append(list, "Accept: text/event-stream")
	for header in headers {
		list = curl.slist_append(list, strings.clone_to_cstring(header, context.temp_allocator))
	}

	transfer := Transfer {
		ctx        = context,
		handle     = handle,
		user       = user,
		handler    = handler,
		error_body = make([dynamic]byte, context.allocator),
		watch      = watch,
	}
	watch_news(watch)
	defer delete(transfer.error_body)
	sse_init(&transfer.parser)
	defer sse_destroy(&transfer.parser)

	error_buffer: [curl.ERROR_SIZE]byte

	curl.easy_setopt(handle, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(handle, .PROTOCOLS_STR, cstring("http,https"))
	curl.easy_setopt(handle, .HTTPHEADER, list)
	curl.easy_setopt(handle, .POSTFIELDS, raw_data(body))
	curl.easy_setopt(handle, .POSTFIELDSIZE, c.long(len(body)))
	curl.easy_setopt(handle, .CONNECTTIMEOUT, c.long(CONNECT_TIMEOUT_SECONDS))
	curl.easy_setopt(handle, .ERRORBUFFER, &error_buffer[0])
	curl.easy_setopt(handle, .WRITEFUNCTION, curl.write_callback(on_body))
	curl.easy_setopt(handle, .WRITEDATA, &transfer)
	curl.easy_setopt(handle, .NOPROGRESS, c.long(0))
	curl.easy_setopt(handle, .XFERINFOFUNCTION, curl.xferinfo_callback(on_progress))
	curl.easy_setopt(handle, .XFERINFODATA, &transfer)

	if code := curl.easy_perform(handle); code != .E_OK {
		detail := string(cstring(&error_buffer[0]))
		if detail == "" {
			detail = string(curl.easy_strerror(code))
		}
		reply.problem = strings.clone(detail, context.temp_allocator)
		if watch.over {
			reply.silent = true
			reply.problem = fmt.tprintf("the model has sent nothing for %.0f seconds", time.duration_seconds(watch.limit))
		}
	}

	reply.status = int(response_status(handle))
	reply.body = strings.clone(string(transfer.error_body[:]), context.temp_allocator)
	// curl understands both forms of the header, seconds and a date.
	seconds: curl.off_t
	curl.easy_getinfo(handle, .RETRY_AFTER, &seconds)
	reply.retry_after = time.Duration(max(seconds, 0)) * time.Second
	header: ^curl.header
	if curl.easy_header(handle, "x-should-retry", 0, transmute(c.uint)curl.H_HEADER, -1, &header) == .E_OK {
		switch string(header.value) {
		case "true":  reply.should_retry = true
		case "false": reply.should_retry = false
		}
	}
	return
}

@(private)
on_body :: proc "c" (buffer: [^]byte, size, count: c.size_t, user: rawptr) -> c.size_t {
	transfer := (^Transfer)(user)
	context = transfer.ctx

	total := size * count
	bytes := buffer[:total]
	if response_status(transfer.handle) != 200 {
		room := MAX_ERROR_BODY - len(transfer.error_body)
		append(&transfer.error_body, ..bytes[:min(room, len(bytes))])
		return total
	}
	if !sse_feed(&transfer.parser, bytes, transfer.user, transfer.handler) {
		return c.size_t(curl.WRITEFUNC_ERROR)
	}
	return total
}

// curl calls this about once per second, also when nothing arrives. A non-zero
// result aborts the transfer.
@(private)
on_progress :: proc "c" (user: rawptr, _, _, _, _: curl.off_t) -> c.int {
	if interrupt.requested() {
		return 1
	}
	transfer := (^Transfer)(user)
	context = transfer.ctx
	watch := transfer.watch
	silence := time.tick_since(watch.news)
	if silence > watch.limit {
		watch.over = true
		return 1
	}
	if silence > SILENCE_NOTICE && !watch.told {
		watch.told = true
		if watch.sink.warn != nil {
			watch.sink.warn(watch.sink.data, fmt.tprintf("the model has sent nothing for %.0f seconds; still waiting", time.duration_seconds(silence)))
		}
	}
	return 0
}

@(private)
response_status :: proc "contextless" (handle: ^curl.CURL) -> (status: c.long) {
	curl.easy_getinfo(handle, .RESPONSE_CODE, &status)
	return
}
