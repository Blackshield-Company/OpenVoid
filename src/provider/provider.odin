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

// A picture that goes to the model, see package images.
Image :: struct {
	type:   string, // such as "image/png"
	data:   string, // base64
	width:  int,
	height: int,
}

// About how many tokens a picture costs, on the high side.
image_tokens :: proc(image: Image) -> int {
	return min(image.width * image.height / 750 + 1, 5000)
}

Message :: struct {
	role:         Role,
	content:      string,
	images:       []Image,     // User and Tool only
	tool_calls:   []Tool_Call, // Assistant only
	tool_call_id: string,      // Tool only: the call this answers
	failed:       bool,        // Tool only: the call failed
	usage:        Usage,       // Assistant only
	// Assistant only: the reply in the provider's own format, for providers
	// that must get it back unchanged. Opaque to everyone else.
	native:       string,
	// Assistant only: what the model thought, if an OpenAI-compatible server
	// tells. Goes back to it, or the model thinks it all again in every turn.
	reasoning:    string,
	// Assistant only: the model stopped thinking because of the limit in
	// `Request.max_thinking`. There is nothing but reasoning then.
	cut_off:      bool,
	// User only: what the user typed, if `content` has more than that.
	typed:        string,
	automatic:    bool, // User only: OpenVoid wrote it, not the user
	origin:       int, // which model wrote it, see package models; 0 if unknown
}

// Tokens of one model turn. All zero if the server did not report them.
Usage :: struct {
	input:       int, // all input, including the two below
	cache_read:  int,
	cache_write: int,
	output:      int,
}

Tool_Spec :: struct {
	name:        string,
	description: string,
	parameters:  string, // JSON Schema object text
}

Request :: struct {
	messages: []Message,
	tools:    []Tool_Spec,
	max_thinking: int, // bytes of reasoning before anything else comes; 0: any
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
	warn: proc(data: rawptr, message: string), // for example before a retry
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
	context_tokens: proc(data: rawptr) -> int, // may be nil
	name:     proc(data: rawptr) -> string, // of the model, for the user; may be nil
	// Another connection, to the model with this name from the settings or, for
	// "", the same one. It can be used by another thread, and must be destroyed.
	// May be nil.
	branch:   proc(data: rawptr, name: string) -> (Provider, bool),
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
