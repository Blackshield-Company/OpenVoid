package provider

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:time"

import "../interrupt"
import "../textutil"

MAX_RETRIES :: 4
// Each silent request has already cost the user `MAX_SILENCE`.
MAX_SILENT_RETRIES :: 1
// A longer retry-after is reported instead of waited for.
MAX_RETRY_AFTER :: 120 * time.Second
FIRST_BACKOFF   :: 500 * time.Millisecond
MAX_BACKOFF     :: 8 * time.Second

@(private)
Attempt_Proc :: #type proc(data: rawptr, body: []byte, sink: Sink, allocator: runtime.Allocator) -> (Message, Failure)

// Sends a request, and again after a pause while the server is busy.
@(private)
with_retries :: proc(data: rawptr, body: []byte, sink: Sink, api_key: string, backoff: time.Duration, allocator: runtime.Allocator, attempt: Attempt_Proc) -> (message: Message, err: Error) {
	for retries := 0; ; retries += 1 {
		failure: Failure
		message, failure = attempt(data, body, sink, allocator)
		if interrupt.requested() {
			return {}, {.Interrupted, strings.clone("interrupted", allocator)}
		}
		if failure.message == "" {
			return message, {}
		}

		// Servers may echo the key back in an error.
		most := MAX_SILENT_RETRIES if failure.silent else MAX_RETRIES
		text := textutil.redact(failure.message, {api_key}, context.temp_allocator)
		switch {
		case !failure.retry:
			return {}, {.Failed, strings.clone(text, allocator)}
		case failure.retry_after > MAX_RETRY_AFTER:
			return {}, {.Failed, fmt.aprintf("%s (the server asks to wait %d seconds)", text, int(time.duration_seconds(failure.retry_after)), allocator = allocator)}
		case retries >= most:
			return {}, {.Failed, fmt.aprintf("%s (gave up after %d retries)", text, retries, allocator = allocator)}
		}

		wait := failure.retry_after
		if wait == 0 {
			wait = min(backoff << uint(retries), MAX_BACKOFF)
			// Up to a quarter less, so that clients do not retry in step.
			wait -= time.Duration(f64(wait) * 0.25 * rand.float64())
		}
		if sink.warn != nil {
			sink.warn(sink.data, fmt.tprintf("%s; retry %d of %d in %.1f s", text, retries + 1, most, time.duration_seconds(wait)))
		}
		if !pause(wait) {
			return {}, {.Interrupted, strings.clone("interrupted", allocator)}
		}
	}
}

// Sleeps, but returns false as soon as the user presses Ctrl-C.
@(private)
pause :: proc(duration: time.Duration) -> bool {
	start := time.tick_now()
	for !interrupt.requested() {
		left := duration - time.tick_since(start)
		if left <= 0 {
			return true
		}
		time.sleep(min(left, 50 * time.Millisecond))
	}
	return false
}

// Why an attempt failed, in the temp allocator. No message means success.
@(private)
Failure :: struct {
	message:     string,
	retry:       bool,
	retry_after: time.Duration,
	silent:      bool, // the model said nothing for too long
}

@(private)
http_failure :: proc(reply: Http_Reply) -> (failure: Failure) {
	object, _ := textutil.parse_object(reply.body, context.temp_allocator)
	error, _ := object["error"].(json.Object)
	kind, _ := textutil.string_field(error, "type")
	details, _ := error["details"].(json.Object)
	code, _ := textutil.string_field(details, "error_code")

	failure.retry = reply.status == 429 || reply.status == 502 || reply.status == 503 || reply.status == 529 || is_busy(kind)
	if advice, given := reply.should_retry.?; given {
		failure.retry = advice
	}
	// Also a 429, but it lasts until the next month or a higher limit.
	if code == "enforced_spend_limit_reached" {
		failure.retry = false
	}
	failure.retry_after = reply.retry_after

	failure.message = fmt.tprintf("HTTP %d from the server: %s", reply.status, http_error_text(reply.body))
	if id, has_id := textutil.string_field(object, "request_id"); has_id {
		failure.message = fmt.tprintf("%s [%s]", failure.message, id)
	}
	return
}

// What the model reads instead of pictures that its server did not take.
IMAGES_REFUSED :: "\n[The server did not accept the pictures, so you cannot see them.]"

remove_images :: proc(message: ^Message, allocator := context.allocator) {
	if len(message.images) > 0 {
		message.content = strings.concatenate({message.content, IMAGES_REFUSED}, allocator)
		message.images = nil
	}
}

// Whether an error of `complete` probably means that this model or server takes
// no pictures. Servers have no common code for it.
is_about_images :: proc(err: Error) -> bool {
	if err.kind != .Failed || !strings.has_prefix(err.message, "HTTP 4") && !strings.has_prefix(err.message, "HTTP 500") {
		return false
	}
	text := strings.to_lower(err.message, context.temp_allocator)
	for word in ([]string{"image", "content", "multimodal", "vision"}) {
		if strings.contains(text, word) {
			return true
		}
	}
	return false
}

@(private)
is_busy :: proc(error_type: string) -> bool {
	return error_type == "overloaded_error" || error_type == "rate_limit_error"
}
