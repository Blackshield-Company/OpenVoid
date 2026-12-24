package tests

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "../src/interrupt"
import "../src/provider"

FAKE_KEY :: "sk-ant-fake-0123456789"

START :: `{"type":"message_start","message":{"role":"assistant","content":[],"usage":{"input_tokens":3,"cache_creation_input_tokens":20,"cache_read_input_tokens":100,"output_tokens":1}}}`
STOP  :: `{"type":"message_stop"}`

stop_with :: proc(reason: string) -> string {
	return fmt.tprintf(`{{"type":"message_delta","delta":{{"stop_reason":"%s"}},"usage":{{"output_tokens":42}}}}`, reason)
}

// The events of a reply with one text block.
text_reply :: proc(text: string, reason := "end_turn") -> []string {
	events := make([]string, 7, context.temp_allocator)
	events[0] = START
	events[1] = `{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`
	events[2] = `{"type":"ping"}`
	events[3] = fmt.tprintf(`{{"type":"content_block_delta","index":0,"delta":{{"type":"text_delta","text":"%s"}}}}`, text)
	events[4] = `{"type":"content_block_stop","index":0}`
	events[5] = stop_with(reason)
	events[6] = STOP
	return events
}

// Two calls after some thinking, with input split inside an escape.
TOOL_EVENTS := []string {
	START,
	`{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}`,
	`{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":""}}`,
	`{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"c2ln+/="}}`,
	`{"type":"content_block_stop","index":0}`,
	`{"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"b3BhcXVl"}}`,
	`{"type":"content_block_stop","index":1}`,
	`{"type":"content_block_start","index":2,"content_block":{"type":"text","text":""}}`,
	`{"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"Zwölf \ud83d\ude00"}}`,
	`{"type":"content_block_stop","index":2}`,
	`{"type":"content_block_start","index":3,"content_block":{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}}`,
	`{"type":"content_block_delta","index":3,"delta":{"type":"input_json_delta","partial_json":""}}`,
	`{"type":"content_block_delta","index":3,"delta":{"type":"input_json_delta","partial_json":"{\"z\": 1.0, \"path\": \"a\\"}}`,
	`{"type":"content_block_delta","index":3,"delta":{"type":"input_json_delta","partial_json":"\"b\"}"}}`,
	`{"type":"content_block_stop","index":3}`,
	`{"type":"content_block_start","index":4,"content_block":{"type":"tool_use","id":"toolu_2","name":"list_dir","input":{}}}`,
	`{"type":"content_block_stop","index":4}`,
	`{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":42}}`,
	STOP,
}

Shown :: struct {
	text:      strings.Builder,
	buffer:    [64]byte, // for `text`; the temp allocator is rolled back between events
	warnings:  int,
	interrupt: bool, // press Ctrl-C at the first warning
}

shown_sink :: proc(shown: ^Shown) -> provider.Sink {
	shown.text = strings.builder_from_bytes(shown.buffer[:])
	return {
		data = shown,
		emit = proc(data: rawptr, _: provider.Text_Kind, text: string) {
			strings.write_string(&(^Shown)(data).text, text)
		},
		warn = proc(data: rawptr, _: string) {
			shown := (^Shown)(data)
			shown.warnings += 1
			if shown.interrupt {
				posix.raise(.SIGINT)
			}
		},
	}
}

USER_GO := provider.Request{messages = {{role = .User, content = "go"}}}

// Sends one request to a server with the given replies.
ask_claude :: proc(t: ^testing.T, replies: []string, shown: ^Shown = nil, piece := 0) -> (message: provider.Message, err: provider.Error, requests: []string) {
	server: Fake_Server
	server_start(t, &server, replies, piece)
	p := provider.anthropic_make(server.url, "claude-test", FAKE_KEY, backoff = time.Millisecond)
	defer p.destroy(p.data)
	sink := shown_sink(shown) if shown != nil else provider.Sink{}
	message, err = p.complete(p.data, USER_GO, sink, context.temp_allocator)
	requests = server_stop(&server)
	return
}

@(test)
anthropic_streams_whatever_the_chunks :: proc(t: ^testing.T) {
	for piece in ([]int{0, 1, 7, 100}) {
		message, err, requests := ask_claude(t, {event_stream(..TOOL_EVENTS)}, piece = piece)
		testing.expect_value(t, err, provider.Error{})
		testing.expect_value(t, message.content, "Zwölf 😀")
		testing.expect_value(t, message.usage, provider.Usage{input = 123, cache_read = 100, cache_write = 20, output = 42})
		if testing.expect_value(t, len(message.tool_calls), 2) {
			testing.expect_value(t, message.tool_calls[0], provider.Tool_Call{"toolu_1", "read_file", `{"z": 1.0, "path": "a\"b"}`})
			testing.expect_value(t, message.tool_calls[1], provider.Tool_Call{"toolu_2", "list_dir", "{}"})
		}
		if testing.expect_value(t, len(requests), 1) {
			testing.expect(t, strings.has_prefix(requests[0], "POST /v1/messages HTTP/1.1\r\n"))
			testing.expect_value(t, header_value(requests[0], "x-api-key"), FAKE_KEY)
			testing.expect_value(t, header_value(requests[0], "anthropic-version"), "2026-10-21")
			testing.expect_value(t, header_value(requests[0], "content-type"), "application/json")
			testing.expect_value(t, header_value(requests[0], "authorization"), "")
			testing.expect(t, !strings.contains(request_body(requests[0]), FAKE_KEY))
		}
	}
}

@(test)
anthropic_shows_text_as_it_streams :: proc(t: ^testing.T) {
	shown: Shown
	message, err, _ := ask_claude(t, {event_stream(..text_reply("hello"))}, &shown)
	testing.expect_value(t, err, provider.Error{})
	testing.expect_value(t, message.content, "hello")
	testing.expect_value(t, strings.to_string(shown.text), "hello")
}

claude_assemble :: proc(events: []string) -> (provider.Message, string) {
	a: provider.Anthropic_Assembler
	provider.anthropic_assembler_init(&a, {})
	defer provider.anthropic_assembler_destroy(&a)
	for event in events {
		if !provider.anthropic_apply(&a, event) {
			break
		}
	}
	return provider.anthropic_finish(&a, context.temp_allocator)
}

@(test)
anthropic_request_returns_blocks_unchanged_and_marks_the_cache :: proc(t: ^testing.T) {
	reply, problem := claude_assemble(TOOL_EVENTS)
	testing.expect_value(t, problem, "")
	request := provider.Request {
		messages = {
			{role = .System, content = "Be \"brief\"."},
			{role = .User, content = "go\x07"},
			reply,
			{role = .Tool, content = "", tool_call_id = "toolu_1"},
			{role = .Tool, content = "error: no", tool_call_id = "toolu_2", failed = true},
			{role = .User, content = "next"},
			{role = .Assistant}, // an empty reply
			{role = .User, content = "again"},
		},
		tools = {{"b", "B", `{"type":"object","a":1}`}, {"a", "A", `{"type":"object"}`}},
	}
	expected :: `{"model":"m","max_tokens":64000,"stream":true,"cache_control":{"type":"ephemeral"},` +
		`"tools":[{"name":"b","description":"B","input_schema":{"type":"object","a":1}},` +
		`{"name":"a","description":"A","input_schema":{"type":"object"},"cache_control":{"type":"ephemeral"}}],` +
		`"system":[{"type":"text","text":"Be \"brief\".","cache_control":{"type":"ephemeral"}}],` +
		`"messages":[{"role":"user","content":[{"type":"text","text":"go\u0007"}]},` +
		`{"role":"assistant","content":[{"type":"thinking","thinking":"","signature":"c2ln+/="},` +
		`{"type":"redacted_thinking","data":"b3BhcXVl"},` +
		`{"type":"text","text":"Zwölf \ud83d\ude00"},` +
		`{"type":"tool_use","id":"toolu_1","name":"read_file","input":{"z": 1.0, "path": "a\"b"}},` +
		`{"type":"tool_use","id":"toolu_2","name":"list_dir","input":{}}]},` +
		`{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1"},` +
		`{"type":"tool_result","tool_use_id":"toolu_2","content":"error: no","is_error":true},` +
		`{"type":"text","text":"next"},{"type":"text","text":"again"}]}]}`
	for _ in 0 ..< 3 {
		body, ok := provider.anthropic_encode("m", request, context.temp_allocator)
		testing.expect(t, ok)
		testing.expect_value(t, string(body), expected)
	}
}

@(test)
anthropic_never_sends_broken_tool_input_back :: proc(t: ^testing.T) {
	cases := [][2]string {
		{`{\"path\":`, `{}`},
		{`[1]`, `{}`},
		{`{\"b\":\"x\ny\"}`, `{}`}, // a raw line break in a string
		{`{\"b\":\"x\ty\"}`, `{}`}, // a raw tab
		{`{\n\"b\": 1}`, "{\n\"b\": 1}"}, // a line break between tokens is fine
	}
	for c in cases {
		reply, problem := claude_assemble({
			START,
			`{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"i","name":"n","input":{}}}`,
			fmt.tprintf(`{{"type":"content_block_delta","index":0,"delta":{{"type":"input_json_delta","partial_json":"%s"}}}}`, c[0]),
			`{"type":"content_block_stop","index":0}`,
			stop_with("tool_use"),
			STOP,
		})
		testing.expect_value(t, problem, "")
		testing.expect_value(t, reply.native, fmt.tprintf(`{{"type":"tool_use","id":"i","name":"n","input":%s}}`, c[1]))
	}
}

@(test)
anthropic_reports_unusable_replies :: proc(t: ^testing.T) {
	Case :: struct {
		events: []string,
		about:  string,
	}
	start_tool :: `{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"i","name":"n","input":{}}}`
	end_block :: `{"type":"content_block_stop","index":0}`
	cases := []Case {
		{{}, "ended before"},
		{{START}, "ended before"},
		{text_reply("x")[:6], "ended before"}, // no message_stop
		{{"not json"}, "not a JSON object"},
		{text_reply("x", "max_tokens"), "cut off"},
		{text_reply("x", "model_context_window_exceeded"), "context window"},
		{text_reply("x", "refusal"), "declined"},
		{{START, `{"type":"message_delta","delta":{"stop_reason":"refusal","stop_details":{"type":"refusal","explanation":"because"}}}`, STOP}, "declined to answer: because"},
		{text_reply("x", "tool_use"), "after 0 tool calls"},
		{{START, start_tool, end_block, stop_with("end_turn"), STOP}, "after 1 tool calls"},
		{{START, start_tool, stop_with("tool_use"), STOP}, "incomplete tool call"},
		{{START, STOP}, "reason"},
		{{START, `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"x"}}`}, "not open"},
		{{START, start_tool, end_block, `{"type":"content_block_delta","index":0,"delta":{}}`}, "not open"},
		{{START, `{"type":"content_block_delta","index":-1,"delta":{}}`}, "not open"},
		{{START, `{"type":"content_block_start","index":1,"content_block":{"type":"text"}}`}, "out of order"},
		{{START, `{"type":"error","error":{"type":"api_error","message":"Internal"}}`}, "Internal"},
	}
	for c in cases {
		_, problem := claude_assemble(c.events)
		testing.expectf(t, strings.contains(problem, c.about), "expected %q, got %q", c.about, problem)
	}
}

@(test)
anthropic_ignores_unknown_events_and_blocks :: proc(t: ^testing.T) {
	reply, problem := claude_assemble({
		START,
		`{"type":"brand_new"}`,
		`{"type":"content_block_start","index":0,"content_block":{"type":"brand_new"}}`,
		`{"type":"content_block_delta","index":0,"delta":{"type":"new_delta"}}`,
		`{"type":"content_block_stop","index":0}`,
		`{"type":"content_block_start","index":1,"content_block":{"type":"text","text":"ok"}}`,
		`{"type":"content_block_stop","index":1}`,
		stop_with("end_turn"),
		STOP,
	})
	testing.expect_value(t, problem, "")
	testing.expect_value(t, reply.content, "ok")
	testing.expect_value(t, reply.native, `{"type":"text","text":"ok"}`)
}

OVERLOADED :: `{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"},"request_id":"req_1"}`
LIMITED    :: `{"type":"error","error":{"type":"rate_limit_error","message":"Slow down"}}`

@(test)
anthropic_retries_when_busy :: proc(t: ^testing.T) {
	good := event_stream(..text_reply("hi"))
	failures := []string {
		error_reply(429, LIMITED),
		error_reply(529, OVERLOADED),
		error_reply(529, "not json"),
		error_reply(503, OVERLOADED),
		error_reply(500, "{}", "x-should-retry: true\r\n"),
		event_stream(START, OVERLOADED), // after a 200, but before any text
	}
	for failure in failures {
		shown: Shown
		message, err, requests := ask_claude(t, {failure, good}, &shown)
		testing.expect_value(t, err, provider.Error{})
		testing.expect_value(t, message.content, "hi")
		testing.expect_value(t, shown.warnings, 1)
		if testing.expect_value(t, len(requests), 2) {
			testing.expect_value(t, request_body(requests[0]), request_body(requests[1]))
		}
	}
}

@(test)
anthropic_does_not_retry_other_errors :: proc(t: ^testing.T) {
	good := event_stream(..text_reply("hi"))
	Case :: struct {
		reply, about: string,
	}
	cases := []Case {
		{error_reply(400, `{"type":"error","error":{"type":"invalid_request_error","message":"Bad"},"request_id":"req_9"}`), "HTTP 400 from the server: Bad [req_9]"},
		{error_reply(401, `{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}`), "invalid x-api-key"},
		{error_reply(500, "{}"), "HTTP 500"},
		{error_reply(429, LIMITED, "x-should-retry: false\r\n"), "Slow down"},
		{error_reply(429, `{"error":{"type":"rate_limit_error","message":"Cap","details":{"error_code":"enforced_spend_limit_reached"}}}`), "Cap"},
		{error_reply(429, LIMITED, "retry-after: 3600\r\n"), "asks to wait 3600 seconds"},
		// Another try would show the text twice.
		{event_stream(..([]string{text_reply("x")[0], text_reply("x")[1], text_reply("x")[3], OVERLOADED})), "Overloaded"},
	}
	for c in cases {
		shown: Shown
		_, err, requests := ask_claude(t, {c.reply, good}, &shown)
		testing.expect_value(t, err.kind, provider.Error_Kind.Failed)
		testing.expectf(t, strings.contains(err.message, c.about), "expected %q, got %q", c.about, err.message)
		testing.expect_value(t, len(requests), 1)
	}
}

@(test)
anthropic_gives_up_after_a_few_retries :: proc(t: ^testing.T) {
	busy := error_reply(529, OVERLOADED)
	_, err, requests := ask_claude(t, {busy, busy, busy, busy, busy, busy, busy})
	testing.expect_value(t, err.message, "HTTP 529 from the server: Overloaded [req_1] (gave up after 4 retries)")
	testing.expect_value(t, len(requests), 1 + provider.MAX_RETRIES)
}

@(test)
anthropic_honors_retry_after :: proc(t: ^testing.T) {
	start := time.tick_now()
	_, err, requests := ask_claude(t, {error_reply(429, LIMITED, "retry-after: 1\r\n"), event_stream(..text_reply("hi"))})
	testing.expect_value(t, err, provider.Error{})
	testing.expect_value(t, len(requests), 2)
	testing.expect(t, time.tick_since(start) >= time.Second)
}

@(test)
anthropic_wait_ends_on_ctrl_c :: proc(t: ^testing.T) {
	before: posix.sigaction_t
	posix.sigaction(.SIGINT, nil, &before)
	interrupt.install()
	defer {
		posix.sigaction(.SIGINT, &before, nil)
		interrupt.reset()
	}
	start := time.tick_now()
	shown := Shown{interrupt = true}
	_, err, requests := ask_claude(t, {error_reply(429, LIMITED, "retry-after: 60\r\n")}, &shown)
	testing.expect_value(t, err.kind, provider.Error_Kind.Interrupted)
	testing.expect_value(t, len(requests), 1)
	testing.expect(t, time.tick_since(start) < 5 * time.Second)
}

@(test)
anthropic_key_is_not_in_errors_or_redirects :: proc(t: ^testing.T) {
	body := fmt.tprintf(`{{"error":{{"type":"authentication_error","message":"bad key %s"}}}}`, FAKE_KEY)
	for reply in ([]string{error_reply(401, body), error_reply(400, FAKE_KEY)}) {
		_, err, _ := ask_claude(t, {reply})
		testing.expect(t, strings.contains(err.message, "[redacted]"), err.message)
		testing.expect(t, !strings.contains(err.message, FAKE_KEY))
	}

	other: Fake_Server
	server_start(t, &other, {})
	_, err, _ := ask_claude(t, {error_reply(307, "", fmt.tprintf("Location: %s/v1/messages\r\n", other.url))})
	testing.expect_value(t, err.kind, provider.Error_Kind.Failed)
	testing.expect_value(t, len(server_stop(&other)), 0)
}

@(test)
anthropic_asks_newer_models_to_show_their_thoughts :: proc(t: ^testing.T) {
	for model in ([]string{"claude-opus-5-6", "claude-sonnet-4-6", "claude-haiku-5-5", "claude-fable-5", "claude-sonnet-5", "claude-later-7"}) {
		body, _ := provider.anthropic_encode(model, USER_GO, context.temp_allocator)
		testing.expect(t, strings.contains(string(body), `"max_tokens":128000`), model)
		testing.expect(t, strings.contains(string(body), `"thinking":{"type":"adaptive","display":"summarized"}`), model)
	}
	for model in ([]string{"claude-haiku-4-5", "claude-haiku-4-5-20251001", "claude-opus-4-5-20251101", "claude-sonnet-4-20250514", "claude-opus-4-1", "claude-3-7-sonnet-latest", "kimi-k3"}) {
		body, _ := provider.anthropic_encode(model, USER_GO, context.temp_allocator)
		testing.expect(t, strings.contains(string(body), `"max_tokens":64000`), model)
		testing.expect(t, !strings.contains(string(body), "thinking"), model)
	}
}

@(test)
anthropic_shows_a_summary_of_the_thoughts :: proc(t: ^testing.T) {
	shown: Shown
	message, err, _ := ask_claude(t, {event_stream(
		START,
		`{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}`,
		`{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":""}}`,
		`{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Add tax."}}`,
		`{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"c2ln"}}`,
		`{"type":"content_block_stop","index":0}`,
		`{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}`,
		`{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"42"}}`,
		`{"type":"content_block_stop","index":1}`,
		stop_with("end_turn"),
		STOP,
	)}, &shown)
	testing.expect_value(t, err, provider.Error{})
	testing.expect_value(t, message.content, "42")
	testing.expect_value(t, message.native, `{"type":"thinking","thinking":"Add tax.","signature":"c2ln"},{"type":"text","text":"42"}`)
	testing.expect_value(t, strings.to_string(shown.text), "Add tax.42") // thoughts first
}
