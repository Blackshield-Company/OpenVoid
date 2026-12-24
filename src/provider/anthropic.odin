package provider

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strings"
import "core:time"

import "../textutil"

ANTHROPIC_VERSION :: "2026-10-21"
// Both cover thinking and text. The first is the most that every model accepts, the
// second is for those that `thinks_by_itself` knows.
ANTHROPIC_MAX_TOKENS  :: 64000
ANTHROPIC_MORE_TOKENS :: 128000

// The Anthropic Messages API with streaming and prompt caching.
@(private)
Anthropic :: struct {
	url:       string,
	model:     string,
	api_key:   string,
	effort:    string, // "" leaves it to the model
	backoff:   time.Duration,
	silence:   time.Duration, // see `MAX_SILENCE`
	allocator: runtime.Allocator,
}

// `base_url` comes without /v1. `backoff` is the wait before the first retry.
anthropic_make :: proc(base_url, model, api_key: string, effort := "", backoff := FIRST_BACKOFF, silence := MAX_SILENCE, allocator := context.allocator) -> Provider {
	p := new(Anthropic, allocator)
	p^ = {
		url       = strings.concatenate({base_url, "/v1/messages"}, allocator),
		model     = strings.clone(model, allocator),
		api_key   = strings.clone(api_key, allocator),
		effort    = strings.clone(effort, allocator),
		backoff   = backoff,
		silence   = silence,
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
	delete(p.effort, p.allocator)
	free(p, p.allocator)
}

@(private)
anthropic_complete :: proc(data: rawptr, request: Request, sink: Sink, allocator := context.allocator) -> (message: Message, err: Error) {
	p := (^Anthropic)(data)

	body, encoded := anthropic_encode(p.model, request, context.temp_allocator, p.effort)
	if !encoded {
		return {}, {.Failed, strings.clone("cannot encode the request", allocator)}
	}

	return with_retries(p, body, sink, p.api_key, p.backoff, allocator, proc(data: rawptr, body: []byte, sink: Sink, allocator: runtime.Allocator) -> (Message, Failure) {
		return anthropic_attempt((^Anthropic)(data), body, sink, allocator)
	})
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
	assembler.watch = {limit = p.silence, sink = sink}
	reply := post(p.url, headers, body, &assembler.watch, &assembler, proc(user: rawptr, data: string) -> bool {
		return anthropic_apply((^Anthropic_Assembler)(user), data)
	})

	if reply.status != 0 && reply.status != 200 {
		return {}, http_failure(reply)
	}
	if reply.problem != "" && strings.builder_len(assembler.problem) == 0 {
		return {}, {message = fmt.tprintf("request failed: %s", reply.problem), silent = reply.silent, retry = reply.silent && !assembler.emitted}
	}
	problem: string
	message, problem = anthropic_finish(&assembler, allocator)
	// A retry would repeat text that the user has already seen.
	return message, {message = problem, retry = assembler.busy && !assembler.emitted}
}

// Whether this is a Claude that decides itself how much to think ("adaptive"): all
// since 4.6. Other models behind the same API keep the plain request.
thinks_by_itself :: proc(model: string) -> bool {
	if !strings.has_prefix(model, "claude-") || strings.has_prefix(model, "claude-3") {
		return false
	}
	for old in ([]string{"-4-0", "-4-1", "-4-5", "-4-2025"}) {
		if strings.contains(model, old) {
			return false
		}
	}
	return true
}

// Encodes a request. The text is built by hand for two reasons: JSON from the
// model and the tool schemas is copied as it is, and the output is the same
// every time. Both the prompt cache and the check on thinking blocks need an
// unchanged prefix, and core:encoding/json writes maps in varying order.
//
// Cache breakpoints: one after the tools, one after the system prompt, and the
// top-level one, which the server puts on the last block of the conversation.
anthropic_encode :: proc(model: string, request: Request, allocator := context.allocator, effort := "") -> (body: []byte, ok: bool) {
	CACHE :: `"cache_control":{"type":"ephemeral"}`

	b := strings.builder_make(allocator)
	defer if !ok {
		strings.builder_destroy(&b)
	}

	strings.write_string(&b, `{"model":`)
	write_json_string(&b, model)
	fmt.sbprintf(&b, `,"max_tokens":%d,"stream":true,`, ANTHROPIC_MORE_TOKENS if thinks_by_itself(model) else ANTHROPIC_MAX_TOKENS)
	strings.write_string(&b, CACHE)
	if thinks_by_itself(model) {
		// Newer models leave the text out unless asked for it. The price is the same.
		strings.write_string(&b, `,"thinking":{"type":"adaptive","display":"summarized"}`)
	}
	if effort != "" {
		strings.write_string(&b, `,"output_config":{"effort":`)
		write_json_string(&b, effort)
		strings.write_byte(&b, '}')
	}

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
		if message.role == .System || message.role == .Assistant && message.native == "" && strings.trim_space(message.content) == "" && len(message.tool_calls) == 0 {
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
			if message.native != "" {
				strings.write_string(&b, message.native)
			} else {
				write_plain_reply(&b, message)
			}
		case .User:
			write_images(&b, message.images)
			write_text_block(&b, message.content)
		case .Tool:
			strings.write_string(&b, `{"type":"tool_result","tool_use_id":`)
			write_call_id(&b, message.tool_call_id)
			if len(message.images) > 0 {
				strings.write_string(&b, `,"content":[`)
				write_images(&b, message.images)
				write_text_block(&b, message.content)
				strings.write_byte(&b, ']')
			} else if message.content != "" {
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

// For a reply that did not come from this provider in this session, such as
// one from a transcript. The arguments are known to be JSON objects.
@(private)
write_plain_reply :: proc(b: ^strings.Builder, message: Message) {
	// The API refuses text that is only white space.
	has_text := strings.trim_space(message.content) != ""
	if has_text {
		write_text_block(b, message.content)
	}
	for call, i in message.tool_calls {
		if i > 0 || has_text {
			strings.write_byte(b, ',')
		}
		strings.write_string(b, `{"type":"tool_use","id":`)
		write_call_id(b, call.id)
		strings.write_string(b, `,"name":`)
		write_json_string(b, call.name)
		strings.write_string(b, `,"input":`)
		strings.write_string(b, call.arguments)
		strings.write_byte(b, '}')
	}
}

// Other servers give ids such as "functions.read_file:0"; the API takes only
// letters, digits, "_" and "-".
@(private)
write_call_id :: proc(b: ^strings.Builder, id: string) {
	strings.write_byte(b, '"')
	for c in transmute([]byte)id {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-': strings.write_byte(b, c)
		case: strings.write_byte(b, '_')
		}
	}
	strings.write_byte(b, '"')
}

// Each followed by a comma: text comes after them.
@(private)
write_images :: proc(b: ^strings.Builder, images: []Image) {
	for image in images {
		strings.write_string(b, `{"type":"image","source":{"type":"base64","media_type":`)
		write_json_string(b, image.type)
		strings.write_string(b, `,"data":"`)
		strings.write_string(b, image.data)
		strings.write_string(b, `"}},`)
	}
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
