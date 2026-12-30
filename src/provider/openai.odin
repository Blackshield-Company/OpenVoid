package provider

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

import "../textutil"

// OpenAI-compatible chat completions with streaming.
@(private)
OpenAI :: struct {
	url:       string,
	model:     string,
	api_key:   string,
	effort:    string, // "" leaves it to the server
	backoff:   time.Duration,
	silence:   time.Duration, // see `MAX_SILENCE`
	max_thinking: int, // of the request that is running
	short_name: bool, // the server calls thoughts `reasoning`, not `reasoning_content`
	allocator: runtime.Allocator,
}

openai_make :: proc(base_url, model, api_key: string, effort := "", backoff := FIRST_BACKOFF, silence := MAX_SILENCE, allocator := context.allocator) -> Provider {
	o := new(OpenAI, allocator)
	o^ = {
		url       = strings.concatenate({base_url, "/chat/completions"}, allocator),
		model     = strings.clone(model, allocator),
		api_key   = strings.clone(api_key, allocator),
		effort    = strings.clone(effort, allocator),
		backoff   = backoff,
		silence   = silence,
		allocator = allocator,
	}
	return {data = o, complete = openai_complete, destroy = openai_destroy}
}

@(private)
openai_destroy :: proc(data: rawptr) {
	o := (^OpenAI)(data)
	delete(o.url, o.allocator)
	delete(o.model, o.allocator)
	delete(o.api_key, o.allocator)
	delete(o.effort, o.allocator)
	free(o, o.allocator)
}

@(private)
openai_complete :: proc(data: rawptr, request: Request, sink: Sink, allocator := context.allocator) -> (message: Message, err: Error) {
	o := (^OpenAI)(data)

	body, encoded := encode_request(o.model, request, context.temp_allocator, o.effort, o.short_name)
	if !encoded {
		return {}, {.Failed, strings.clone("cannot encode the request", allocator)}
	}
	o.max_thinking = request.max_thinking
	return with_retries(o, body, sink, o.api_key, o.backoff, allocator, openai_attempt)
}

@(private)
openai_attempt :: proc(data: rawptr, body: []byte, sink: Sink, allocator: runtime.Allocator) -> (message: Message, failure: Failure) {
	o := (^OpenAI)(data)
	authorization := [1]string{fmt.tprintf("Authorization: Bearer %s", o.api_key)}
	headers := authorization[:] if o.api_key != "" else nil

	assembler: Assembler
	assembler_init(&assembler, sink)
	defer assembler_destroy(&assembler)
	assembler.max_thinking = o.max_thinking
	assembler.watch = {limit = o.silence, sink = sink}
	reply := post(o.url, headers, body, &assembler.watch, &assembler, proc(user: rawptr, data: string) -> bool {
		return assembler_apply((^Assembler)(user), data)
	})

	if reply.status != 0 && reply.status != 200 {
		return {}, http_failure(reply)
	}
	// An assembler problem also aborts the transfer; its message says more.
	if reply.problem != "" && strings.builder_len(assembler.problem) == 0 && !assembler.cut_off {
		// A retry would repeat text that the user has already seen.
		return {}, {message = fmt.tprintf("request failed: %s", reply.problem), silent = reply.silent, retry = reply.silent && strings.builder_len(assembler.content) == 0}
	}
	if strings.builder_len(assembler.reasoning) > 0 {
		o.short_name = assembler.short_name
	}
	err: Error
	message, err = assembler_finish(&assembler, allocator)
	if err.kind != .None {
		failure.message = strings.clone(err.message, context.temp_allocator)
		delete(err.message, allocator)
	}
	return
}

@(private)
http_error_text :: proc(body: string) -> string {
	if object, ok := textutil.parse_object(body, context.temp_allocator); ok {
		if value, has_error := object["error"]; has_error {
			return error_text(value)
		}
	}
	text := strings.trim_space(body)
	return text if text != "" else "empty response"
}

@(private)
Wire_Function_Call :: struct {
	name:      string,
	arguments: string,
}

@(private)
Wire_Tool_Call :: struct {
	id:       string,
	type:     string,
	function: Wire_Function_Call,
}

@(private)
Wire_Part :: struct {
	type:      string,
	text:      string `json:"text,omitempty"`,
	image_url: map[string]string `json:"image_url,omitempty"`,
}

// Servers without pictures only know the plain text.
@(private)
Wire_Content :: union {
	string,
	[]Wire_Part,
}

@(private)
Wire_Message :: struct {
	role:         string,
	content:      Wire_Content,
	tool_calls:   []Wire_Tool_Call `json:"tool_calls,omitempty"`,
	tool_call_id: string `json:"tool_call_id,omitempty"`,
	// Only to servers that sent it, and under the name that they use.
	reasoning_content: string `json:"reasoning_content,omitempty"`,
	reasoning:         string `json:"reasoning,omitempty"`,
}

@(private)
Wire_Function :: struct {
	name:        string,
	description: string,
	parameters:  json.Object,
}

@(private)
Wire_Tool :: struct {
	type:     string,
	function: Wire_Function,
}

@(private)
Wire_Request :: struct {
	model:    string,
	stream:   bool,
	stream_options: struct {
		include_usage: bool,
	},
	reasoning_effort: string `json:"reasoning_effort,omitempty"`,
	messages: []Wire_Message,
	tools:    []Wire_Tool `json:"tools,omitempty"`,
}

// All strings must be valid UTF-8: the JSON encoder writes invalid bytes as
// \xNN, which is not JSON. The agent cleans text before it enters history.
encode_request :: proc(model: string, request: Request, allocator := context.allocator, effort := "", short_name := false) -> (body: []byte, ok: bool) {
	wire := Wire_Request {
		model    = model,
		stream   = true,
		stream_options = {include_usage = true},
		reasoning_effort = effort,
				tools    = make([]Wire_Tool, len(request.tools), context.temp_allocator),
	}
	messages := make([dynamic]Wire_Message, 0, len(request.messages) + 1, context.temp_allocator)
	seen := make([dynamic]Image, context.temp_allocator) // by tools, not sent yet
	for message in request.messages {
		// Results of tools can only be text here, and they must stay together.
		if message.role != .Tool && len(seen) > 0 {
			append(&messages, Wire_Message{role = "user", content = with_images(TOOL_IMAGES, seen[:])})
			clear(&seen)
		}
		content: Wire_Content = message.content
		if message.role == .Tool {
			append(&seen, ..message.images)
		} else if len(message.images) > 0 {
			content = with_images(message.content, message.images)
		}
		calls := make([]Wire_Tool_Call, len(message.tool_calls), context.temp_allocator)
		for call, j in message.tool_calls {
			calls[j] = {call.id, "function", {call.name, call.arguments}}
		}
		append(&messages, Wire_Message {
			role              = role_name(message.role),
			content           = content,
			tool_calls        = calls,
			tool_call_id      = message.tool_call_id,
			reasoning_content = "" if short_name else message.reasoning,
			reasoning         = message.reasoning if short_name else "",
		})
	}
	if len(seen) > 0 {
		append(&messages, Wire_Message{role = "user", content = with_images(TOOL_IMAGES, seen[:])})
	}
	wire.messages = messages[:]
	for tool, i in request.tools {
		parameters := textutil.parse_object(tool.parameters, context.temp_allocator) or_return
		textutil.whole_numbers(parameters)
		wire.tools[i] = {"function", {tool.name, tool.description, parameters}}
	}
	data, err := json.marshal(wire, {sort_maps_by_key = true}, allocator) // the same every time, for prompt caches
	return data, err == nil
}

@(private)
TOOL_IMAGES :: "(The pictures from the tool results above, in the same order.)"

// In the temp allocator.
@(private)
with_images :: proc(text: string, images: []Image) -> Wire_Content {
	parts := make([]Wire_Part, len(images) + 1, context.temp_allocator)
	parts[0] = {type = "text", text = text}
	for image, i in images {
		address := make(map[string]string, context.temp_allocator)
		address["url"] = strings.concatenate({"data:", image.type, ";base64,", image.data}, context.temp_allocator)
		parts[i + 1] = {type = "image_url", image_url = address}
	}
	return parts
}
