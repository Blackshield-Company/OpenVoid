package provider

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "vendor:curl"

import "../interrupt"
import "../textutil"

CONNECT_TIMEOUT_SECONDS :: 10
// llama-swap may load a model before the first byte, so be patient.
STALL_TIMEOUT_SECONDS :: 600
MAX_ERROR_BODY :: 4096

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
Transfer :: struct {
	ctx:        runtime.Context,
	handle:     ^curl.CURL,
	parser:     SSE_Parser,
	assembler:  Assembler,
	error_body: [dynamic]byte, // start of the body when the status is not 200
}

@(private)
openai_complete :: proc(data: rawptr, request: Request, sink: Sink, allocator := context.allocator) -> (message: Message, err: Error) {
	o := (^OpenAI)(data)

	body, encoded := encode_request(o.model, request, context.temp_allocator)
	if !encoded {
		return {}, failed(o, "cannot encode the request", allocator)
	}

	handle := curl.easy_init()
	if handle == nil {
		return {}, failed(o, "cannot initialise libcurl", allocator)
	}
	defer curl.easy_cleanup(handle)

	headers: ^curl.slist
	defer curl.slist_free_all(headers)
	headers = curl.slist_append(headers, "Content-Type: application/json")
	headers = curl.slist_append(headers, "Accept: text/event-stream")
	if o.api_key != "" {
		headers = curl.slist_append(headers, fmt.ctprintf("Authorization: Bearer %s", o.api_key))
	}

	transfer := Transfer {
		ctx        = context,
		handle     = handle,
		error_body = make([dynamic]byte, context.allocator),
	}
	defer delete(transfer.error_body)
	sse_init(&transfer.parser)
	defer sse_destroy(&transfer.parser)
	assembler_init(&transfer.assembler, sink)
	defer assembler_destroy(&transfer.assembler)

	error_buffer: [curl.ERROR_SIZE]byte
	url := strings.clone_to_cstring(o.url, context.temp_allocator)

	curl.easy_setopt(handle, .URL, url)
	curl.easy_setopt(handle, .PROTOCOLS_STR, cstring("http,https"))
	curl.easy_setopt(handle, .HTTPHEADER, headers)
	curl.easy_setopt(handle, .POSTFIELDS, raw_data(body))
	curl.easy_setopt(handle, .POSTFIELDSIZE, c.long(len(body)))
	curl.easy_setopt(handle, .CONNECTTIMEOUT, c.long(CONNECT_TIMEOUT_SECONDS))
	curl.easy_setopt(handle, .LOW_SPEED_LIMIT, c.long(1))
	curl.easy_setopt(handle, .LOW_SPEED_TIME, c.long(STALL_TIMEOUT_SECONDS))
	curl.easy_setopt(handle, .ERRORBUFFER, &error_buffer[0])
	curl.easy_setopt(handle, .WRITEFUNCTION, curl.write_callback(on_body))
	curl.easy_setopt(handle, .WRITEDATA, &transfer)
	curl.easy_setopt(handle, .NOPROGRESS, c.long(0))
	curl.easy_setopt(handle, .XFERINFOFUNCTION, curl.xferinfo_callback(on_progress))

	code := curl.easy_perform(handle)

	if interrupt.requested() {
		return {}, {kind = .Interrupted, message = strings.clone("interrupted", allocator)}
	}
	if status := response_status(handle); status != 0 && status != 200 {
		text := fmt.tprintf("HTTP %d from the server: %s", status, http_error_text(transfer.error_body[:]))
		return {}, failed(o, text, allocator)
	}
	// An assembler problem also aborts the transfer; its message says more.
	if code != .E_OK && strings.builder_len(transfer.assembler.problem) == 0 {
		detail := string(cstring(&error_buffer[0]))
		if detail == "" {
			detail = string(curl.easy_strerror(code))
		}
		return {}, failed(o, fmt.tprintf("request failed: %s", detail), allocator)
	}

	message, err = assembler_finish(&transfer.assembler, allocator)
	if err.kind != .None {
		text := err.message
		err = failed(o, text, allocator)
		delete(text, allocator)
	}
	return
}

@(private)
on_body :: proc "c" (buffer: [^]byte, size, count: c.size_t, user: rawptr) -> c.size_t {
	transfer := (^Transfer)(user)
	context = transfer.ctx

	total := size * count
	bytes := buffer[:total]
	if response_status(transfer.handle) != 200 {
		room := MAX_ERROR_BODY - len(transfer.error_body)
		append(&transfer.error_body, ..bytes[:min(room, len(bytes))])
		return total
	}

	handler :: proc(user: rawptr, data: string) -> bool {
		return assembler_apply((^Assembler)(user), data)
	}
	if !sse_feed(&transfer.parser, bytes, &transfer.assembler, handler) {
		return c.size_t(curl.WRITEFUNC_ERROR)
	}
	return total
}

// A non-zero result aborts the transfer.
@(private)
on_progress :: proc "c" (_: rawptr, _, _, _, _: curl.off_t) -> c.int {
	return 1 if interrupt.requested() else 0
}

@(private)
response_status :: proc "contextless" (handle: ^curl.CURL) -> (status: c.long) {
	curl.easy_getinfo(handle, .RESPONSE_CODE, &status)
	return
}

@(private)
http_error_text :: proc(body: []byte) -> string {
	if object, ok := textutil.parse_object(string(body), context.temp_allocator); ok {
		if value, has_error := object["error"]; has_error {
			return error_text(value)
		}
	}
	text := strings.trim_space(string(body))
	return text if text != "" else "empty response"
}

// Servers may echo the key back in an error, so every message is redacted.
@(private)
failed :: proc(o: ^OpenAI, message: string, allocator: runtime.Allocator) -> Error {
	return {.Failed, textutil.redact(message, o.api_key, allocator)}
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
