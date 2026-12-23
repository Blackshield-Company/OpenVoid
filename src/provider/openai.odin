package provider

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

import "../interrupt"
import "../textutil"

// OpenAI-compatible chat completions with streaming.
@(private)
OpenAI :: struct {
	url:       string,
	model:     string,
	api_key:   string,
	allocator: runtime.Allocator,
}

openai_make :: proc(base_url, model, api_key: string, allocator := context.allocator) -> Provider {
	o := new(OpenAI, allocator)
	o^ = {
		url       = strings.concatenate({base_url, "/chat/completions"}, allocator),
		model     = strings.clone(model, allocator),
		api_key   = strings.clone(api_key, allocator),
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
	free(o, o.allocator)
}

@(private)
openai_complete :: proc(data: rawptr, request: Request, sink: Sink, allocator := context.allocator) -> (message: Message, err: Error) {
	o := (^OpenAI)(data)

	body, encoded := encode_request(o.model, request, context.temp_allocator)
	if !encoded {
		return {}, failed(o, "cannot encode the request", allocator)
	}
	authorization := [1]string{fmt.tprintf("Authorization: Bearer %s", o.api_key)}
	headers := authorization[:] if o.api_key != "" else nil

	assembler: Assembler
	assembler_init(&assembler, sink)
	defer assembler_destroy(&assembler)
	reply := post(o.url, headers, body, &assembler, proc(user: rawptr, data: string) -> bool {
		return assembler_apply((^Assembler)(user), data)
	})

	if interrupt.requested() {
		return {}, {kind = .Interrupted, message = strings.clone("interrupted", allocator)}
	}
	if reply.status != 0 && reply.status != 200 {
		text := fmt.tprintf("HTTP %d from the server: %s", reply.status, http_error_text(reply.body))
		return {}, failed(o, text, allocator)
	}
	// An assembler problem also aborts the transfer; its message says more.
	if reply.problem != "" && strings.builder_len(assembler.problem) == 0 {
		return {}, failed(o, fmt.tprintf("request failed: %s", reply.problem), allocator)
	}

	message, err = assembler_finish(&assembler, allocator)
	if err.kind != .None {
		text := err.message
		err = failed(o, text, allocator)
		delete(text, allocator)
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

// Servers may echo the key back in an error, so every message is redacted.
@(private)
failed :: proc(o: ^OpenAI, message: string, allocator: runtime.Allocator) -> Error {
	return {.Failed, textutil.redact(message, {o.api_key}, allocator)}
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
Wire_Message :: struct {
	role:         string,
	content:      string,
	tool_calls:   []Wire_Tool_Call `json:"tool_calls,omitempty"`,
	tool_call_id: string `json:"tool_call_id,omitempty"`,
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
	messages: []Wire_Message,
	tools:    []Wire_Tool `json:"tools,omitempty"`,
}

// All strings must be valid UTF-8: the JSON encoder writes invalid bytes as
// \xNN, which is not JSON. The agent cleans text before it enters history.
encode_request :: proc(model: string, request: Request, allocator := context.allocator) -> (body: []byte, ok: bool) {
	wire := Wire_Request {
		model    = model,
		stream   = true,
		messages = make([]Wire_Message, len(request.messages), context.temp_allocator),
		tools    = make([]Wire_Tool, len(request.tools), context.temp_allocator),
	}
	for message, i in request.messages {
		calls := make([]Wire_Tool_Call, len(message.tool_calls), context.temp_allocator)
		for call, j in message.tool_calls {
			calls[j] = {call.id, "function", {call.name, call.arguments}}
		}
		wire.messages[i] = {role_name(message.role), message.content, calls, message.tool_call_id}
	}
	for tool, i in request.tools {
		parameters := textutil.parse_object(tool.parameters, context.temp_allocator) or_return
		wire.tools[i] = {"function", {tool.name, tool.description, parameters}}
	}
	data, err := json.marshal(wire, {}, allocator)
	return data, err == nil
}
