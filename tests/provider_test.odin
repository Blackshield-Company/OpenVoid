package tests

import "core:strings"
import "core:testing"

import "../src/provider"
import "../src/textutil"

// Feeds `stream` in chunks of `size` bytes and joins the events with '|'.
parse_events :: proc(stream: string, size: int) -> string {
	parser: provider.SSE_Parser
	provider.sse_init(&parser)
	defer provider.sse_destroy(&parser)

	events := strings.builder_make(context.temp_allocator)
	for start := 0; start < len(stream); start += size {
		chunk := stream[start:min(start + size, len(stream))]
		provider.sse_feed(&parser, transmute([]byte)chunk, &events, proc(user: rawptr, data: string) -> bool {
			b := (^strings.Builder)(user)
			strings.write_string(b, data)
			strings.write_byte(b, '|')
			return true
		})
	}
	return strings.to_string(events)
}

@(test)
sse_result_does_not_depend_on_chunking :: proc(t: ^testing.T) {
	stream := ": comment\n\ndata: one\n\nevent: x\r\ndata:two\r\ndata: zwölf 😀\r\n\r\ndatabase: no\ndata\n\ndata: last\r\rdata: incomplete\n"
	for size in 1 ..= len(stream) {
		testing.expect_value(t, parse_events(stream, size), "one|two\nzwölf 😀||last|")
	}
}

@(test)
sse_stops_when_the_handler_stops :: proc(t: ^testing.T) {
	parser: provider.SSE_Parser
	provider.sse_init(&parser)
	defer provider.sse_destroy(&parser)

	count := 0
	stream := "data: a\n\ndata: b\n\n"
	ok := provider.sse_feed(&parser, transmute([]byte)stream, &count, proc(user: rawptr, _: string) -> bool {
		(^int)(user)^ += 1
		return false
	})
	testing.expect(t, !ok)
	testing.expect_value(t, count, 1)
}

assemble :: proc(events: []string, sink := provider.Sink{}) -> (provider.Message, provider.Error) {
	a: provider.Assembler
	provider.assembler_init(&a, sink)
	defer provider.assembler_destroy(&a)
	for event in events {
		if !provider.assembler_apply(&a, event) {
			break
		}
	}
	return provider.assembler_finish(&a, context.temp_allocator)
}

@(test)
assembler_streams_and_joins_text :: proc(t: ^testing.T) {
	shown := strings.builder_make()
	defer strings.builder_destroy(&shown)
	sink := provider.Sink{data = &shown, emit = proc(data: rawptr, kind: provider.Text_Kind, text: string) {
		b := (^strings.Builder)(data)
		strings.write_string(b, "?" if kind == .Reasoning else "")
		strings.write_string(b, text)
	}}
	message, err := assemble({
		`{"choices":[{"delta":{"role":"assistant","content":null}}]}`,
		`{"choices":[{"delta":{"reasoning_content":"hm"}}]}`,
		`{"choices":[{"delta":{"content":"Hel"}}]}`,
		`{"choices":[{"delta":{"content":"lo"},"finish_reason":"stop"}]}`,
		`{"choices":[],"usage":{"total_tokens":3}}`,
		`[DONE]`,
	}, sink)
	testing.expect_value(t, err.kind, provider.Error_Kind.None)
	testing.expect_value(t, message.content, "Hello")
	testing.expect_value(t, len(message.tool_calls), 0)
	testing.expect_value(t, strings.to_string(shown), "?hmHello")
}

@(test)
assembler_joins_interleaved_tool_call_fragments :: proc(t: ^testing.T) {
	message, err := assemble({
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","type":"function","function":{"name":"read_file","arguments":""}}]}}]}`,
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"pa"}}]}}]}`,
		`{"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"name":"list_dir"}},{"index":0,"function":{"arguments":"th\":\"x\"}"}}]}}]}`,
		`{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}`,
	})
	testing.expect_value(t, err.kind, provider.Error_Kind.None)
	if testing.expect_value(t, len(message.tool_calls), 2) {
		testing.expect_value(t, message.tool_calls[0], provider.Tool_Call{"a", "read_file", `{"path":"x"}`})
		// A missing id and missing arguments get usable values.
		testing.expect_value(t, message.tool_calls[1], provider.Tool_Call{"call_1", "list_dir", "{}"})
	}
}

@(test)
assembler_accepts_tool_calls_without_index :: proc(t: ^testing.T) {
	message, err := assemble({
		`{"choices":[{"delta":{"tool_calls":[{"id":"a","function":{"name":"one","arguments":"{"}}]}}]}`,
		`{"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"}"}}]}}]}`,
		`{"choices":[{"delta":{"tool_calls":[{"id":"b","function":{"name":"two","arguments":"{}"}}]}}]}`,
		`[DONE]`,
	})
	testing.expect_value(t, err.kind, provider.Error_Kind.None)
	if testing.expect_value(t, len(message.tool_calls), 2) {
		testing.expect_value(t, message.tool_calls[0], provider.Tool_Call{"a", "one", "{}"})
		testing.expect_value(t, message.tool_calls[1], provider.Tool_Call{"b", "two", "{}"})
	}
}

// Some servers number every call 0. One that only changes the id goes on with the call.
@(test)
assembler_accepts_the_same_index_for_all_calls :: proc(t: ^testing.T) {
	message, err := assemble({
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"one","arguments":"{"}}]}}]}`,
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a2","function":{"arguments":"}"}}]}}]}`,
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"b","function":{"name":"two","arguments":"{"}}]}}]}`,
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"}"}}]},"finish_reason":"tool_calls"}]}`,
	})
	testing.expect_value(t, err.kind, provider.Error_Kind.None)
	if testing.expect_value(t, len(message.tool_calls), 2) {
		testing.expect_value(t, message.tool_calls[0], provider.Tool_Call{"a", "one", "{}"})
		testing.expect_value(t, message.tool_calls[1], provider.Tool_Call{"b", "two", "{}"})
	}
}

@(test)
assembler_reports_broken_streams :: proc(t: ^testing.T) {
	cases := [][]string {
		{},
		{`{"choices":[{"delta":{"content":"cut o"}}]}`},
		{`{"choices":[{"delta":{"reasoning_content":"cut o"},"finish_reason":"length"}]}`, `[DONE]`},
		{`{"choices":[{"delta":{"content":"x","tool_calls":[{"index":0,"id":"a","function":{"name":"x","arguments":"{}"}}]},"finish_reason":"length"}]}`, `[DONE]`},
		{`not json`},
		{`{"error":{"message":"model crashed"}}`, `[DONE]`},
		{`{"choices":[{"delta":{"tool_calls":[{"index":9,"function":{"name":"x"}}]}}]}`, `[DONE]`},
		{`{"choices":[{"delta":{"tool_calls":[{"index":-1,"function":{"name":"x"}}]}}]}`, `[DONE]`},
	}
	for events in cases {
		_, err := assemble(events)
		testing.expectf(t, err.kind == .Failed, "accepted %v", events)
	}
	_, err := assemble(cases[5])
	testing.expect(t, strings.contains(err.message, "model crashed"))

	// Text that was cut off stays, with a warning.
	warned := false
	message: provider.Message
	message, err = assemble({`{"choices":[{"delta":{"content":"cut o"},"finish_reason":"length"}]}`, `[DONE]`}, {data = &warned, warn = proc(data: rawptr, _: string) { (^bool)(data)^ = true }})
	testing.expect(t, err.kind == .None && message.content == "cut o" && warned)
}

@(test)
request_is_strict_json :: proc(t: ^testing.T) {
	body, ok := provider.encode_request("m", {
		messages = {
			{role = .User, content = "quote \" tab \t bell \a emoji 😀"},
			{role = .Assistant, tool_calls = {{"id1", "list_dir", `{"path":"."}`}}},
			{role = .Tool, content = "a/", tool_call_id = "id1"},
		},
		tools = {{"list_dir", "Lists", `{"type":"object"}`}},
	}, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		string(body),
		`{"model":"m","stream":true,"stream_options":{"include_usage":true},"messages":[` +
		`{"role":"user","content":"quote \" tab \t bell \u0007 emoji \ud83d\ude00"},` +
		`{"role":"assistant","content":"","tool_calls":[{"id":"id1","type":"function","function":{"name":"list_dir","arguments":"{\"path\":\".\"}"}}]},` +
		`{"role":"tool","content":"a/","tool_call_id":"id1"}],` +
		`"tools":[{"type":"function","function":{"name":"list_dir","description":"Lists","parameters":{"type":"object"}}}]}`,
	)
}

@(test)
printable_shows_control_characters :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		textutil.printable("ok\n\tä\x1b[2K\r\u009b\u202e", context.temp_allocator),
		"ok\n\tä\\x1b[2K\\x0d\\x9b\\u202e",
	)
}
