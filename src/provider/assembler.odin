package provider

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

import "../textutil"

MAX_TOOL_CALLS :: 64

// Builds one assistant message from streamed chat completion chunks.
Assembler :: struct {
	content:       strings.Builder,
	reasoning:     strings.Builder,
	short_name:    bool,            // it came as `reasoning`
	calls:         [dynamic]Partial_Call,
	usage:         Usage,
	done:          bool,            // saw [DONE]
	finished:      bool,            // saw a finish_reason
	cut:           string,          // why the reply is not whole, for people
	problem:       strings.Builder, // set when the stream reported or caused an error
	max_thinking:  int,             // see `Request`
	cut_off:       bool,
	watch:         Watch,
	sink:          Sink,
	allocator:     runtime.Allocator,
}

@(private)
Partial_Call :: struct {
	index:     int, // the server's
	id:        strings.Builder,
	name:      strings.Builder,
	arguments: strings.Builder,
}

assembler_init :: proc(a: ^Assembler, sink: Sink, allocator := context.allocator) {
	a^ = {
		content   = strings.builder_make(allocator),
		reasoning = strings.builder_make(allocator),
		calls     = make([dynamic]Partial_Call, allocator),
		problem   = strings.builder_make(allocator),
		sink      = sink,
		allocator = allocator,
	}
}

assembler_destroy :: proc(a: ^Assembler) {
	strings.builder_destroy(&a.content)
	strings.builder_destroy(&a.reasoning)
	strings.builder_destroy(&a.problem)
	for &call in a.calls {
		strings.builder_destroy(&call.id)
		strings.builder_destroy(&call.name)
		strings.builder_destroy(&call.arguments)
	}
	delete(a.calls)
	a^ = {}
}

// Applies one event payload. Returns false once the stream should stop
// because of an error, which `assembler_finish` then reports.
assembler_apply :: proc(a: ^Assembler, data: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	if strings.trim_space(data) == "[DONE]" {
		a.done = true
		return true
	}

	chunk, ok := textutil.parse_object(data, context.temp_allocator)
	if !ok {
		strings.write_string(&a.problem, "server sent an event that is not a JSON object")
		return false
	}
	if failure, has_failure := chunk["error"]; has_failure {
		if _, is_null := failure.(json.Null); !is_null {
			strings.write_string(&a.problem, "server reported an error: ")
			strings.write_string(&a.problem, error_text(failure))
			return false
		}
	}

	// Some servers repeat the counts so far in every chunk; the last one wins.
	if usage, has_usage := chunk["usage"].(json.Object); has_usage {
		details, _ := usage["prompt_tokens_details"].(json.Object)
		a.usage = {
			input      = token_count(usage, "prompt_tokens"),
			cache_read = token_count(details, "cached_tokens"),
			output     = token_count(usage, "completion_tokens"),
		}
	}

	// Usage-only chunks have an empty list of choices.
	choices, _ := chunk["choices"].(json.Array)
	if len(choices) == 0 {
		return true
	}
	choice, _ := choices[0].(json.Object)
	if reason, has_reason := textutil.string_field(choice, "finish_reason"); has_reason {
		a.finished = true
		switch reason {
		case "length":         a.cut = "the reply was cut off because it reached the server's limit of tokens"
		case "content_filter": a.cut = "the server's content filter stopped the reply"
		}
		watch_news(&a.watch)
	}
	delta, _ := choice["delta"].(json.Object)

	// llama.cpp and others say `reasoning_content`, Ollama and vLLM `reasoning`. Who
	// sends both means the same text, so the first name counts.
	if strings.builder_len(a.reasoning) == 0 {
		long, _ := textutil.string_field(delta, "reasoning_content")
		a.short_name = long == ""
	}
	if text, has_text := textutil.string_field(delta, "reasoning" if a.short_name else "reasoning_content"); has_text && text != "" {
		watch_news(&a.watch)
		strings.write_string(&a.reasoning, text)
		emit(a, .Reasoning, text)
		if a.max_thinking > 0 && strings.builder_len(a.reasoning) > a.max_thinking && strings.builder_len(a.content) == 0 && len(a.calls) == 0 {
			a.cut_off = true
			return false
		}
	}
	if text, has_text := textutil.string_field(delta, "content"); has_text && text != "" {
		watch_news(&a.watch)
		strings.write_string(&a.content, text)
		emit(a, .Answer, text)
	}

	fragments, _ := delta["tool_calls"].(json.Array)
	if len(fragments) > 0 {
		watch_news(&a.watch)
	}
	for value in fragments {
		fragment, _ := value.(json.Object)
		call := call_for_fragment(a, fragment)
		if call == nil {
			strings.write_string(&a.problem, "server sent an invalid tool call index")
			return false
		}
		if id, has_id := textutil.string_field(fragment, "id"); has_id && strings.builder_len(call.id) == 0 {
			strings.write_string(&call.id, id)
		}
		function, _ := fragment["function"].(json.Object)
		if name, has_name := textutil.string_field(function, "name"); has_name {
			strings.write_string(&call.name, name)
		}
		if arguments, has_arguments := textutil.string_field(function, "arguments"); has_arguments {
			strings.write_string(&call.arguments, arguments)
		}
	}
	return true
}

// Returns the finished message, or an error if the stream failed or was cut.
assembler_finish :: proc(a: ^Assembler, allocator := context.allocator) -> (message: Message, err: Error) {
	if strings.builder_len(a.problem) > 0 {
		return {}, {.Failed, strings.clone(strings.to_string(a.problem), allocator)}
	}
	if !a.done && !a.finished && !a.cut_off {
		return {}, {.Failed, strings.clone("the stream ended before the reply was complete", allocator)}
	}
	if a.cut != "" && !a.cut_off {
		// Text is worth keeping: the user has seen it, and can say "continue".
		if len(a.calls) > 0 || strings.trim_space(strings.to_string(a.content)) == "" {
			return {}, {.Failed, strings.clone(a.cut, allocator)}
		}
		if a.sink.warn != nil {
			a.sink.warn(a.sink.data, a.cut)
		}
	}

	message.role = .Assistant
	message.usage = a.usage
	message.cut_off = a.cut_off
	message.content = strings.clone(strings.to_string(a.content), allocator)
	if strings.builder_len(a.reasoning) > 0 {
		message.reasoning = strings.to_valid_utf8(strings.to_string(a.reasoning), "\ufffd", allocator)
	}
	if len(a.calls) > 0 {
		message.tool_calls = make([]Tool_Call, len(a.calls), allocator)
	}
	for &call, i in a.calls {
		id := strings.to_string(call.id)
		arguments := strings.to_string(call.arguments)
		message.tool_calls[i] = {
			id        = strings.clone(id, allocator) if id != "" else fmt.aprintf("call_%d", i, allocator = allocator),
			name      = strings.clone(strings.to_string(call.name), allocator),
			arguments = strings.clone(arguments if arguments != "" else "{}", allocator),
		}
	}
	return
}

// Fragments are matched by index. Some servers leave it out; then a fragment
// with an id starts a new call and one without continues the last. Others send
// 0 for every call; then another id with a name starts a new one.
@(private)
call_for_fragment :: proc(a: ^Assembler, fragment: json.Object) -> ^Partial_Call {
	id, _ := textutil.string_field(fragment, "id")
	index := len(a.calls)
	if number, has_index := fragment["index"].(json.Float); has_index {
		if number < 0 || number >= MAX_TOOL_CALLS {
			return nil
		}
		index = int(number)
		function, _ := fragment["function"].(json.Object)
		name, _ := textutil.string_field(function, "name")
		#reverse for &call in a.calls {
			if call.index != index {
				continue
			}
			own := strings.to_string(call.id)
			if id == "" || own == "" || id == own || name == "" {
				return &call
			}
			break
		}
	} else if id == "" && len(a.calls) > 0 {
		return &a.calls[len(a.calls) - 1]
	}

	if index > len(a.calls) || len(a.calls) >= MAX_TOOL_CALLS {
		return nil
	}
	append(&a.calls, Partial_Call {
		index     = index,
		id        = strings.builder_make(a.allocator),
		name      = strings.builder_make(a.allocator),
		arguments = strings.builder_make(a.allocator),
	})
	return &a.calls[len(a.calls) - 1]
}

@(private)
token_count :: proc(object: json.Object, key: string) -> int {
	number, _ := object[key].(json.Float)
	return int(clamp(number, 0, 1e12))
}

@(private)
emit :: proc(a: ^Assembler, kind: Text_Kind, text: string) {
	if a.sink.emit != nil {
		a.sink.emit(a.sink.data, kind, text)
	}
}

// Finds the readable part of an OpenAI-style error value.
@(private)
error_text :: proc(value: json.Value) -> string {
	#partial switch v in value {
	case json.String:
		return v
	case json.Object:
		if message, ok := textutil.string_field(v, "message"); ok {
			return message
		}
	}
	return "no details given"
}
