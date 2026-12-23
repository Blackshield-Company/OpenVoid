package provider

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:io"
import "core:math/rand"
import "core:strings"
import "core:time"

import "../interrupt"
import "../textutil"

ANTHROPIC_VERSION :: "2026-10-21"
// Covers thinking and text. The highest value every current model accepts.
ANTHROPIC_MAX_TOKENS :: 64000

MAX_RETRIES :: 4
// A longer retry-after is reported instead of waited for.
MAX_RETRY_AFTER :: 120 * time.Second
FIRST_BACKOFF   :: 500 * time.Millisecond
MAX_BACKOFF     :: 8 * time.Second

// The Anthropic Messages API with streaming and prompt caching.
@(private)
Anthropic :: struct {
	url:       string,
	model:     string,
	api_key:   string,
	backoff:   time.Duration,
	allocator: runtime.Allocator,
}

// `base_url` comes without /v1. `backoff` is the wait before the first retry.
anthropic_make :: proc(base_url, model, api_key: string, backoff := FIRST_BACKOFF, allocator := context.allocator) -> Provider {
	p := new(Anthropic, allocator)
	p^ = {
		url       = strings.concatenate({base_url, "/v1/messages"}, allocator),
		model     = strings.clone(model, allocator),
		api_key   = strings.clone(api_key, allocator),
		backoff   = backoff,
		allocator = allocator,
	}
	return {data = p, complete = anthropic_complete, destroy = anthropic_destroy}
}

@(private)
anthropic_destroy :: proc(data: rawptr) {
	p := (^Anthropic)(data)
	delete(p.url, p.allocator)
	delete(p.model, p.allocator)
	delete(p.api_key, p.allocator)
	free(p, p.allocator)
}

@(private)
anthropic_complete :: proc(data: rawptr, request: Request, sink: Sink, allocator := context.allocator) -> (message: Message, err: Error) {
	p := (^Anthropic)(data)

	body, encoded := anthropic_encode(p.model, request, context.temp_allocator)
	if !encoded {
		return {}, {.Failed, strings.clone("cannot encode the request", allocator)}
	}

	for retries := 0; ; retries += 1 {
		failure: Failure
		message, failure = anthropic_attempt(p, body, sink, allocator)
		if interrupt.requested() {
			return {}, {.Interrupted, strings.clone("interrupted", allocator)}
		}
		if failure.message == "" {
			return message, {}
		}

		// Servers may echo the key back in an error.
		text := textutil.redact(failure.message, {p.api_key}, context.temp_allocator)
		switch {
		case !failure.retry:
			return {}, {.Failed, strings.clone(text, allocator)}
		case failure.retry_after > MAX_RETRY_AFTER:
			return {}, {.Failed, fmt.aprintf("%s (the server asks to wait %d seconds)", text, int(time.duration_seconds(failure.retry_after)), allocator = allocator)}
		case retries == MAX_RETRIES:
			return {}, {.Failed, fmt.aprintf("%s (gave up after %d retries)", text, MAX_RETRIES, allocator = allocator)}
		}

		wait := failure.retry_after
		if wait == 0 {
			wait = min(p.backoff << uint(retries), MAX_BACKOFF)
			// Up to a quarter less, so that clients do not retry in step.
			wait -= time.Duration(f64(wait) * 0.25 * rand.float64())
		}
		if sink.warn != nil {
			sink.warn(sink.data, fmt.tprintf("%s; retry %d of %d in %.1f s", text, retries + 1, MAX_RETRIES, time.duration_seconds(wait)))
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
}

@(private)
anthropic_attempt :: proc(p: ^Anthropic, body: []byte, sink: Sink, allocator: runtime.Allocator) -> (message: Message, failure: Failure) {
	assembler: Anthropic_Assembler
	anthropic_assembler_init(&assembler, sink)
	defer anthropic_assembler_destroy(&assembler)

	headers := []string {
		"anthropic-version: " + ANTHROPIC_VERSION,
		fmt.tprintf("x-api-key: %s", p.api_key),
	}
	reply := post(p.url, headers, body, &assembler, proc(user: rawptr, data: string) -> bool {
		return anthropic_apply((^Anthropic_Assembler)(user), data)
	})

	if reply.status != 0 && reply.status != 200 {
		return {}, http_failure(reply)
	}
	if reply.problem != "" && strings.builder_len(assembler.problem) == 0 {
		return {}, {message = fmt.tprintf("request failed: %s", reply.problem)}
	}
	problem: string
	message, problem = anthropic_finish(&assembler, allocator)
	// A retry would repeat text that the user has already seen.
	return message, {message = problem, retry = assembler.busy && !assembler.emitted}
}

@(private)
http_failure :: proc(reply: Http_Reply) -> (failure: Failure) {
	object, _ := textutil.parse_object(reply.body, context.temp_allocator)
	error, _ := object["error"].(json.Object)
	kind, _ := textutil.string_field(error, "type")
	details, _ := error["details"].(json.Object)
	code, _ := textutil.string_field(details, "error_code")

	failure.retry = reply.status == 429 || reply.status == 529 || is_busy(kind)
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

@(private)
is_busy :: proc(error_type: string) -> bool {
	return error_type == "overloaded_error" || error_type == "rate_limit_error"
}

// Encodes a request. The text is built by hand for two reasons: JSON from the
// model and the tool schemas is copied as it is, and the output is the same
// every time. Both the prompt cache and the check on thinking blocks need an
// unchanged prefix, and core:encoding/json writes maps in varying order.
//
// Cache breakpoints: one after the tools, one after the system prompt, and the
// top-level one, which the server puts on the last block of the conversation.
anthropic_encode :: proc(model: string, request: Request, allocator := context.allocator) -> (body: []byte, ok: bool) {
	CACHE :: `"cache_control":{"type":"ephemeral"}`

	b := strings.builder_make(allocator)
	defer if !ok {
		strings.builder_destroy(&b)
	}

	strings.write_string(&b, `{"model":`)
	write_json_string(&b, model)
	fmt.sbprintf(&b, `,"max_tokens":%d,"stream":true,`, ANTHROPIC_MAX_TOKENS)
	strings.write_string(&b, CACHE)

	if len(request.tools) > 0 {
		strings.write_string(&b, `,"tools":[`)
		for tool, i in request.tools {
			_ = textutil.parse_object(tool.parameters, context.temp_allocator) or_return
			strings.write_string(&b, `{"name":` if i == 0 else `,{"name":`)
			write_json_string(&b, tool.name)
			strings.write_string(&b, `,"description":`)
			write_json_string(&b, tool.description)
			strings.write_string(&b, `,"input_schema":`)
			strings.write_string(&b, tool.parameters)
			if i == len(request.tools) - 1 {
				strings.write_string(&b, "," + CACHE)
			}
			strings.write_byte(&b, '}')
		}
		strings.write_byte(&b, ']')
	}

	for message in request.messages {
		if message.role == .System {
			strings.write_string(&b, `,"system":[{"type":"text","text":`)
			write_json_string(&b, message.content)
			strings.write_string(&b, "," + CACHE + "}]")
			break
		}
	}

	// All results of one turn must be in a single user message, so neighbours
	// with the same role are joined.
	strings.write_string(&b, `,"messages":[`)
	open_role := ""
	for message in request.messages {
		// An empty reply has no blocks, which the API does not accept.
		if message.role == .System || message.role == .Assistant && message.native == "" {
			continue
		}
		role := "assistant" if message.role == .Assistant else "user"
		if role == open_role {
			strings.write_byte(&b, ',')
		} else {
			if open_role != "" {
				strings.write_string(&b, `]},`)
			}
			fmt.sbprintf(&b, `{{"role":"%s","content":[`, role)
			open_role = role
		}

		#partial switch message.role {
		case .Assistant:
			strings.write_string(&b, message.native)
		case .User:
			write_text_block(&b, message.content)
		case .Tool:
			strings.write_string(&b, `{"type":"tool_result","tool_use_id":`)
			write_json_string(&b, message.tool_call_id)
			if message.content != "" {
				strings.write_string(&b, `,"content":`)
				write_json_string(&b, message.content)
			}
			strings.write_string(&b, `,"is_error":true}` if message.failed else `}`)
		}
	}
	strings.write_string(&b, `]}` if open_role != "" else ``)
	strings.write_string(&b, `]}`)
	return b.buf[:], true
}

@(private)
write_text_block :: proc(b: ^strings.Builder, text: string) {
	strings.write_string(b, `{"type":"text","text":`)
	write_json_string(b, text)
	strings.write_byte(b, '}')
}

// The encoder writes invalid UTF-8 as escapes that are not JSON.
@(private)
write_json_string :: proc(b: ^strings.Builder, text: string) {
	valid := strings.to_valid_utf8(text, "\ufffd", context.temp_allocator)
	io.write_quoted_string(strings.to_writer(b), valid, '"', nil, true)
}
