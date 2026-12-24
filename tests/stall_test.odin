package tests

import "core:strings"
import "core:testing"
import "core:time"

import "../src/provider"

@(private = "file")
KEEP_ALIVE :: ": keep-alive\n\n"

@(private = "file")
Shown :: struct {
	answer:   strings.Builder,
	warnings: strings.Builder,
	memory:   [2][1024]byte, // `emit` must not keep anything in the temp allocator
}

// Asks a server that says `first`, and then only that it is still there.
@(private = "file")
ask_quiet :: proc(t: ^testing.T, first, hold: string, shown: ^Shown, claude := false) -> (message: provider.Message, err: provider.Error, requests: int, took: time.Duration) {
	QUIET :: 400 * time.Millisecond
	good := event_stream(..text_reply("hi")) if claude else event_stream(`{"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}`, "[DONE]")
	replies := []string{strings.concatenate({first, hold}, context.temp_allocator), good}
	server: Fake_Server
	server_start(t, &server, replies, hold = hold)

	shown^ = {}
	shown.answer = strings.builder_from_bytes(shown.memory[0][:])
	shown.warnings = strings.builder_from_bytes(shown.memory[1][:])
	sink := provider.Sink {
		data = shown,
		emit = proc(data: rawptr, kind: provider.Text_Kind, text: string) {
			if kind == .Answer {
				strings.write_string(&(^Shown)(data).answer, text)
			}
		},
		warn = proc(data: rawptr, message: string) {
			strings.write_string(&(^Shown)(data).warnings, message)
			strings.write_byte(&(^Shown)(data).warnings, '\n')
		},
	}
	p: provider.Provider
	if claude {
		p = provider.anthropic_make(server.url, "m", "", backoff = time.Millisecond, silence = QUIET)
	} else {
		p = provider.openai_make(server.url, "m", "", backoff = time.Millisecond, silence = QUIET)
	}
	defer p.destroy(p.data)
	start := time.tick_now()
	message, err = p.complete(p.data, {messages = {{role = .User, content = "hello"}}}, sink, context.temp_allocator)
	took = time.tick_since(start)
	requests = len(server_stop(&server))
	return
}

@(test)
silent_request_is_sent_again :: proc(t: ^testing.T) {
	THOUGHT :: `{"choices":[{"delta":{"reasoning_content":"hm"}}]}`
	EMPTY   :: "data: {\"choices\":[{\"delta\":{\"content\":\"\"}}]}\n\n"
	PING    :: "event: ping\ndata: {\"type\":\"ping\"}\n\n"
	Case :: struct {
		first, hold: string,
		claude:      bool,
	}
	cases := []Case {
		{event_stream(), KEEP_ALIVE, false},
		{event_stream(THOUGHT), KEEP_ALIVE, false},
		{event_stream(THOUGHT), EMPTY, false},
		{event_stream(), PING, true},
	}
	for each in cases {
		shown: Shown
		message, err, requests, took := ask_quiet(t, each.first, each.hold, &shown, each.claude)
		testing.expect_value(t, err.kind, provider.Error_Kind.None)
		testing.expect_value(t, message.content, "hi")
		testing.expect_value(t, requests, 2)
		testing.expect(t, took < 6 * time.Second)
		warnings := strings.to_string(shown.warnings)
		testing.expect(t, strings.contains(warnings, "the model has sent nothing for"), warnings)
		testing.expect(t, strings.contains(warnings, "retry 1 of 1"), warnings)
	}
}

// The user would see the start of the answer twice.
@(test)
silent_request_fails_after_an_answer_began :: proc(t: ^testing.T) {
	shown: Shown
	_, err, requests, _ := ask_quiet(t, event_stream(`{"choices":[{"delta":{"content":"well"}}]}`), KEEP_ALIVE, &shown)
	testing.expect_value(t, err.kind, provider.Error_Kind.Failed)
	testing.expect(t, strings.contains(err.message, "the model has sent nothing for"), err.message)
	testing.expect_value(t, requests, 1)
	testing.expect_value(t, strings.to_string(shown.answer), "well")
}
