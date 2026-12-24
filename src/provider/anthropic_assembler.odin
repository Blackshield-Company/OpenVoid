package provider

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

import "../textutil"

// Builds one assistant message from the events of a Messages API stream.
Anthropic_Assembler :: struct {
	blocks:      [dynamic]Block,
	usage:       Usage,           // `input` excludes cached tokens until the end
	stop_reason: strings.Builder,
	explanation: strings.Builder, // of a refusal
	stopped:     bool,            // saw message_stop
	problem:     strings.Builder, // set when the stream reported or caused an error
	busy:        bool,            // the problem is overload or a rate limit
	emitted:     bool,            // the sink got text
	watch:       Watch,
	sink:        Sink,
	allocator:   runtime.Allocator,
}

@(private)
Block_Kind :: enum {
	Other, // unknown types; they only keep the numbering right
	Text,
	Thinking,
	Redacted_Thinking,
	Tool_Use,
}

@(private)
Block :: struct {
	kind:   Block_Kind,
	closed: bool,
	text:   strings.Builder, // text, thinking, or tool input as JSON
	extra:  strings.Builder, // signature, redacted data, or tool call id
	name:   strings.Builder, // tool name
}

anthropic_assembler_init :: proc(a: ^Anthropic_Assembler, sink: Sink, allocator := context.allocator) {
	a^ = {
		blocks      = make([dynamic]Block, allocator),
		stop_reason = strings.builder_make(allocator),
		explanation = strings.builder_make(allocator),
		problem     = strings.builder_make(allocator),
		sink        = sink,
		allocator   = allocator,
	}
}

anthropic_assembler_destroy :: proc(a: ^Anthropic_Assembler) {
	for &block in a.blocks {
		strings.builder_destroy(&block.text)
		strings.builder_destroy(&block.extra)
		strings.builder_destroy(&block.name)
	}
	delete(a.blocks)
	strings.builder_destroy(&a.stop_reason)
	strings.builder_destroy(&a.explanation)
	strings.builder_destroy(&a.problem)
	a^ = {}
}

// Applies one event payload. Returns false once the stream should stop
// because of an error, which `anthropic_finish` then reports.
anthropic_apply :: proc(a: ^Anthropic_Assembler, data: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	event, ok := textutil.parse_object(data, context.temp_allocator)
	if !ok {
		return broken(a, "server sent an event that is not a JSON object")
	}

	// The API may add event types, so unknown ones are skipped.
	type, _ := textutil.string_field(event, "type")
	// While it thinks, a Claude may send nothing else for a long time.
	if type != "ping" || len(a.blocks) > 0 && !a.blocks[len(a.blocks) - 1].closed {
		watch_news(&a.watch)
	}
	switch type {
	case "message_start":
		message, _ := event["message"].(json.Object)
		read_usage(a, message)

	case "content_block_start":
		index, has_index := event["index"].(json.Float)
		if !has_index || index != json.Float(len(a.blocks)) {
			return broken(a, "server sent a content block out of order")
		}
		content, _ := event["content_block"].(json.Object)
		start_block(a, content)

	case "content_block_delta":
		block := open_block(a, event)
		if block == nil {
			return broken(a, "server sent text for a content block that is not open")
		}
		delta, _ := event["delta"].(json.Object)
		extend_block(a, block, delta)

	case "content_block_stop":
		block := open_block(a, event)
		if block == nil {
			return broken(a, "server closed a content block that is not open")
		}
		block.closed = true

	case "message_delta":
		read_usage(a, event)
		delta, _ := event["delta"].(json.Object)
		if reason, has_reason := textutil.string_field(delta, "stop_reason"); has_reason {
			strings.builder_reset(&a.stop_reason)
			strings.write_string(&a.stop_reason, reason)
		}
		details, _ := delta["stop_details"].(json.Object)
		if explanation, has_explanation := textutil.string_field(details, "explanation"); has_explanation {
			strings.builder_reset(&a.explanation)
			strings.write_string(&a.explanation, explanation)
		}

	case "message_stop":
		a.stopped = true

	case "error":
		failure, _ := event["error"].(json.Object)
		kind, _ := textutil.string_field(failure, "type")
		a.busy = is_busy(kind)
		strings.write_string(&a.problem, "server reported an error: ")
		strings.write_string(&a.problem, error_text(failure))
		return false
	}
	return true
}

// Returns the finished message allocated with `allocator`, or a problem in the
// temp allocator if the stream failed, was cut, or holds no usable reply.
anthropic_finish :: proc(a: ^Anthropic_Assembler, allocator := context.allocator) -> (message: Message, problem: string) {
	if strings.builder_len(a.problem) > 0 {
		return {}, strings.clone(strings.to_string(a.problem), context.temp_allocator)
	}
	if !a.stopped {
		return {}, "the stream ended before the reply was complete"
	}

	calls := 0
	for block in a.blocks {
		if block.kind != .Tool_Use {
			continue
		}
		calls += 1
		if !block.closed || strings.builder_len(block.extra) == 0 || strings.builder_len(block.name) == 0 {
			return {}, "server sent an incomplete tool call"
		}
	}

	reason := strings.to_string(a.stop_reason)
	switch reason {
	case "max_tokens":
		return {}, "the reply was cut off because it is longer than the model may write at once"
	case "model_context_window_exceeded":
		return {}, "the reply was cut off because the conversation fills the model's context window"
	case "refusal":
		if strings.builder_len(a.explanation) == 0 {
			return {}, "the model declined to answer"
		}
		return {}, fmt.tprintf("the model declined to answer: %s", strings.to_string(a.explanation))
	}
	// Calls may only run after this stop reason; others can leave them partial.
	if (reason == "tool_use") != (calls > 0) || reason == "" {
		return {}, fmt.tprintf("server stopped with reason %q after %d tool calls", reason, calls)
	}

	message.role = .Assistant
	message.usage = a.usage
	message.usage.input += a.usage.cache_read + a.usage.cache_write
	if calls > 0 {
		message.tool_calls = make([]Tool_Call, calls, allocator)
	}

	content := strings.builder_make(context.temp_allocator)
	native := strings.builder_make(context.temp_allocator)
	next_call := 0
	for &block in a.blocks {
		text := strings.to_string(block.text)
		extra := strings.to_string(block.extra)
		// The API rejects empty text blocks.
		if block.kind == .Other || block.kind == .Text && text == "" {
			continue
		}
		if strings.builder_len(native) > 0 {
			strings.write_byte(&native, ',')
		}

		switch block.kind {
		case .Other:
		case .Text:
			strings.write_string(&content, text)
			write_text_block(&native, text)
		case .Thinking:
			strings.write_string(&native, `{"type":"thinking","thinking":`)
			write_json_string(&native, text)
			strings.write_string(&native, `,"signature":`)
			write_json_string(&native, extra)
			strings.write_byte(&native, '}')
		case .Redacted_Thinking:
			strings.write_string(&native, `{"type":"redacted_thinking","data":`)
			write_json_string(&native, extra)
			strings.write_byte(&native, '}')
		case .Tool_Use:
			name := strings.to_string(block.name)
			arguments := text if text != "" else "{}"
			message.tool_calls[next_call] = {
				id        = strings.clone(extra, allocator),
				name      = strings.clone(name, allocator),
				arguments = strings.clone(arguments, allocator),
			}
			next_call += 1

			strings.write_string(&native, `{"type":"tool_use","id":`)
			write_json_string(&native, extra)
			strings.write_string(&native, `,"name":`)
			write_json_string(&native, name)
			strings.write_string(&native, `,"input":`)
			write_input(&native, arguments)
			strings.write_byte(&native, '}')
		}
	}
	message.content = strings.clone(strings.to_string(content), allocator)
	message.native = strings.clone(strings.to_string(native), allocator)
	return
}

@(private)
start_block :: proc(a: ^Anthropic_Assembler, content: json.Object) {
	block := Block {
		text  = strings.builder_make(a.allocator),
		extra = strings.builder_make(a.allocator),
		name  = strings.builder_make(a.allocator),
	}
	copy_field :: proc(b: ^strings.Builder, object: json.Object, key: string) {
		value, _ := textutil.string_field(object, key)
		strings.write_string(b, value)
	}

	type, _ := textutil.string_field(content, "type")
	switch type {
	case "text":
		block.kind = .Text
		copy_field(&block.text, content, "text")
		show(a, .Answer, strings.to_string(block.text))
	case "thinking":
		block.kind = .Thinking
		copy_field(&block.text, content, "thinking")
		copy_field(&block.extra, content, "signature")
		show(a, .Reasoning, strings.to_string(block.text))
	case "redacted_thinking":
		block.kind = .Redacted_Thinking
		copy_field(&block.extra, content, "data")
	case "tool_use":
		block.kind = .Tool_Use
		copy_field(&block.extra, content, "id")
		copy_field(&block.name, content, "name")
	}
	append(&a.blocks, block)
}

@(private)
extend_block :: proc(a: ^Anthropic_Assembler, block: ^Block, delta: json.Object) {
	type, _ := textutil.string_field(delta, "type")
	switch {
	case type == "text_delta" && block.kind == .Text:
		text, _ := textutil.string_field(delta, "text")
		strings.write_string(&block.text, text)
		show(a, .Answer, text)
	case type == "thinking_delta" && block.kind == .Thinking:
		text, _ := textutil.string_field(delta, "thinking")
		strings.write_string(&block.text, text)
		show(a, .Reasoning, text)
	case type == "signature_delta" && block.kind == .Thinking:
		signature, _ := textutil.string_field(delta, "signature")
		strings.write_string(&block.extra, signature)
	case type == "input_json_delta" && block.kind == .Tool_Use:
		part, _ := textutil.string_field(delta, "partial_json")
		strings.write_string(&block.text, part)
	}
}

// The block an event refers to, or nil if there is no such open block.
@(private)
open_block :: proc(a: ^Anthropic_Assembler, event: json.Object) -> ^Block {
	index, has_index := event["index"].(json.Float)
	if !has_index || index < 0 || index >= json.Float(len(a.blocks)) {
		return nil
	}
	block := &a.blocks[int(index)]
	return nil if block.closed else block
}

// Counts are cumulative, and later events may repeat only some of them.
@(private)
read_usage :: proc(a: ^Anthropic_Assembler, object: json.Object) {
	usage, _ := object["usage"].(json.Object)
	read :: proc(target: ^int, usage: json.Object, key: string) {
		if count, ok := usage[key].(json.Float); ok && count >= 0 && count < 1e15 {
			target^ = int(count)
		}
	}
	read(&a.usage.input, usage, "input_tokens")
	read(&a.usage.cache_read, usage, "cache_read_input_tokens")
	read(&a.usage.cache_write, usage, "cache_creation_input_tokens")
	read(&a.usage.output, usage, "output_tokens")
}

// Copies tool input as the model wrote it. Malformed input becomes an empty
// object, because the API rejects it; the agent reports it to the model.
@(private)
write_input :: proc(b: ^strings.Builder, arguments: string) {
	_, ok := textutil.parse_object(arguments, context.temp_allocator)
	strings.write_string(b, arguments if ok else "{}")
}

@(private)
show :: proc(a: ^Anthropic_Assembler, kind: Text_Kind, text: string) {
	if text != "" && a.sink.emit != nil {
		a.emitted = true
		a.sink.emit(a.sink.data, kind, text)
	}
}

@(private)
broken :: proc(a: ^Anthropic_Assembler, problem: string) -> bool {
	strings.write_string(&a.problem, problem)
	return false
}
