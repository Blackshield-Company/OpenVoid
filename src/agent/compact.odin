package agent

import "base:runtime"
import "core:mem/virtual"
import "core:strings"

import "../provider"
import "../session"

DEFAULT_CONTEXT_TOKENS :: 128_000
// Room for the summary and for the results of one more turn.
COMPACT_PERCENT :: 80

@(private)
COMPACT_PROMPT :: "The conversation is about to be shortened: everything above will be replaced with your next message. " +
	"Write a summary that lets you go on without it. Do not call tools. Include: what the user wants, with all requirements and " +
	"decisions; what is done, with file paths and names; what you learned about the code that is needed later; what failed and why; " +
	"the exact state now; and the next steps. Be complete but brief, and do not invent anything."

// Around the parts of the message that takes the place of a conversation.
@(private)
SUMMARY :: "Summary of the conversation so far:\n\n"
@(private)
REQUEST :: "\n\nThe latest message from the user, word for word:\n\n"

// Size of the current model's context.
context_limit :: proc(a: ^Agent) -> int {
	return a.model.context_tokens(a.model.data) if a.model.context_tokens != nil else a.context_tokens
}

// About how many tokens the next request has: what the server counted last,
// and an estimate on the high side for what was added since.
context_used :: proc(a: ^Agent) -> int {
	bytes, tokens := 0, 0
	for message in a.history[a.counted:] {
		bytes += len(message.content) + len(message.tool_call_id)
		for image in message.images {
			tokens += provider.image_tokens(image)
		}
		for call in message.tool_calls {
			bytes += len(call.name) + len(call.arguments)
		}
	}
	return a.counted_tokens + tokens + bytes / 3
}

@(private)
is_nearly_full :: proc(a: ^Agent) -> bool {
	// A short history cannot be shortened further.
	return len(a.history) > 3 && (has_many_images(a) || context_used(a) > context_limit(a) / 100 * COMPACT_PERCENT)
}

// Every request has all pictures again, and servers limit both their number and
// the size of a request (Anthropic: 32 MB). Taking single ones out later would
// change what the model has already answered to.
@(private)
has_many_images :: proc(a: ^Agent) -> bool {
	MAX_IMAGES :: 20
	MAX_IMAGE_BYTES :: 20_000_000
	count, bytes := 0, 0
	for message in a.history {
		count += len(message.images)
		for image in message.images {
			bytes += len(image.data)
		}
	}
	return count > MAX_IMAGES || bytes > MAX_IMAGE_BYTES
}

// Replaces the conversation with a summary written by the model. On an error
// it stays as it is.
compact :: proc(a: ^Agent) -> (err: provider.Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if len(a.history) < 2 {
		return
	}
	// The same beginning as always, so that the prompt cache still helps.
	messages := make([]provider.Message, len(a.history) + 1, context.temp_allocator)
	copy(messages, a.history[:])
	messages[len(a.history)] = {role = .User, content = COMPACT_PROMPT}

	reply: provider.Message
	reply, err = a.model.complete(a.model.data, {messages = messages, tools = a.specs}, {data = a.observer.data, warn = a.observer.warning}, context.temp_allocator)
	if err.kind != .None {
		err.message = strings.clone(err.message, virtual.arena_allocator(&a.arena))
		return
	}
	report_usage(a, reply)
	if strings.trim_space(reply.content) == "" {
		return {.Failed, "the model wrote no summary"}
	}

	request := ""
	#reverse for message in a.history {
		if message.role == .User && !message.automatic {
			request = message.content
			break
		}
	}
	// A summary has the request in it; the older summary itself is not wanted again.
	if strings.has_prefix(request, SUMMARY) {
		if at := strings.last_index(request, REQUEST); at >= 0 {
			request = request[at + len(REQUEST):]
		}
	}
	text := strings.concatenate({SUMMARY, reply.content, REQUEST, request}, context.temp_allocator)
	if start_over(a, {{role = .User, content = text}}) != nil {
		return {.Failed, "out of memory"}
	}
	if a.session != nil && !a.session_failed {
		check_session(a, session.write_restart(a.session, text))
	}
	return
}

// Forgets the conversation.
clear_history :: proc(a: ^Agent) {
	if start_over(a, nil) == nil && a.session != nil && !a.session_failed {
		check_session(a, session.write_restart(a.session, ""))
	}
}

// Takes back everything from the message at `index` on.
rewind :: proc(a: ^Agent, index: int) {
	count := len(a.history) - index
	if index < 1 || count < 1 {
		return
	}
	resize(&a.history, index)
	if a.counted > index {
		a.counted, a.counted_tokens = 0, 0
	}
	a.last_call, a.repeats, a.news, a.shown = "", 0, "", nil
	if a.session != nil && !a.session_failed {
		check_session(a, session.write_drop(a.session, count))
	}
}

// Goes on with another conversation. The transcript is up to the caller.
replace_history :: proc(a: ^Agent, messages: []provider.Message) -> runtime.Allocator_Error {
	a.news, a.shown = "", nil
	return start_over(a, messages)
}

// Moves the system prompt and `messages` to a new arena and frees the old one.
@(private)
start_over :: proc(a: ^Agent, messages: []provider.Message) -> runtime.Allocator_Error {
	fresh: virtual.Arena
	virtual.arena_init_growing(&fresh) or_return
	{
		allocator := virtual.arena_allocator(&fresh)
		history := make([dynamic]provider.Message, allocator)
		append(&history, provider.Message{role = .System, content = strings.clone(a.history[0].content, allocator)})
		for message in messages {
			append(&history, clone_message(message, allocator))
		}
		news := strings.clone(a.news, allocator)
		shown := clone_images(a.shown, allocator)
		virtual.arena_destroy(&a.arena)
		a.news, a.shown = news, shown
		a.history = history
	}
	a.arena = fresh
	a.history.allocator = virtual.arena_allocator(&a.arena) // the arena has moved
	a.counted, a.counted_tokens = 0, 0
	a.last_call, a.repeats = "", 0
	a.generation += 1
	a.prompt_at = 0
	return nil
}

@(private)
clone_message :: proc(message: provider.Message, allocator: runtime.Allocator) -> provider.Message {
	result := message
	result.content = strings.clone(message.content, allocator)
	result.tool_call_id = strings.clone(message.tool_call_id, allocator)
	result.typed = strings.clone(message.typed, allocator)
	result.native = strings.clone(message.native, allocator)
	result.reasoning = strings.clone(message.reasoning, allocator)
	result.images = clone_images(message.images, allocator)
	result.tool_calls = make([]provider.Tool_Call, len(message.tool_calls), allocator)
	for call, i in message.tool_calls {
		result.tool_calls[i] = {strings.clone(call.id, allocator), strings.clone(call.name, allocator), strings.clone(call.arguments, allocator)}
	}
	return result
}

@(private)
clone_images :: proc(images: []provider.Image, allocator: runtime.Allocator) -> []provider.Image {
	if len(images) == 0 {
		return nil
	}
	result := make([]provider.Image, len(images), allocator)
	for image, i in images {
		result[i] = image
		result[i].type, result[i].data = strings.clone(image.type, allocator), strings.clone(image.data, allocator)
	}
	return result
}
