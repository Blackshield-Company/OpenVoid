// Chat types and the interface every model provider implements.
package provider

Role :: enum {
	System,
	User,
	Assistant,
	Tool,
}

Tool_Call :: struct {
	id:        string,
	name:      string,
	arguments: string, // JSON object text, as written by the model
}

Message :: struct {
	role:         Role,
	content:      string,
	tool_calls:   []Tool_Call, // Assistant only
	tool_call_id: string,      // Tool only: the call this answers
}

Tool_Spec :: struct {
	name:        string,
	description: string,
	parameters:  string, // JSON Schema object text
}

Request :: struct {
	messages: []Message,
	tools:    []Tool_Spec,
}

Text_Kind :: enum {
	Answer,
	Reasoning,
}

// Receives text while it streams. `text` is only valid during the call, and so
// is anything `emit` allocates with the temp allocator.
Sink :: struct {
	data: rawptr,
	emit: proc(data: rawptr, kind: Text_Kind, text: string),
}

Error_Kind :: enum {
	None,
	Interrupted,
	Failed,
}

Error :: struct {
	kind:    Error_Kind,
	message: string,
}

// A provider is a vtable plus its own state. `complete` sends one request,
// streams text to the sink, and returns the whole assistant message (or an
// error) allocated with `allocator`.
Provider :: struct {
	data:     rawptr,
	complete: proc(data: rawptr, request: Request, sink: Sink, allocator := context.allocator) -> (Message, Error),
	destroy:  proc(data: rawptr),
}

role_name :: proc(role: Role) -> string {
	switch role {
	case .System:    return "system"
	case .User:      return "user"
	case .Assistant: return "assistant"
	case .Tool:      return "tool"
	}
	return "user"
}
