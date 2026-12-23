// The agent loop: ask the model, run the tools it calls, feed the results
// back, and repeat until it answers or the turn limit is reached.
package agent

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"

import "../interrupt"
import "../permissions"
import "../provider"
import "../session"
import "../textutil"
import "../tools"

DEFAULT_MAX_TURNS :: 16

// Tells the user interface what happens. All procedures get `data`.
Observer :: struct {
	data:        rawptr,
	text:        proc(data: rawptr, kind: provider.Text_Kind, text: string),
	tool_call:   proc(data: rawptr, call: provider.Tool_Call),
	tool_result: proc(data: rawptr, result: tools.Result),
	usage:       proc(data: rawptr, usage: provider.Usage),
	warning:     proc(data: rawptr, message: string),
}

Options :: struct {
	model:     provider.Provider,
	gate:      ^permissions.Gate,
	session:   ^session.Session, // nil: no transcript
	observer:  Observer,
	secrets:   []string, // redacted from tool results; not owned
	max_turns: int,      // 0: DEFAULT_MAX_TURNS
}

// Must not be moved after `init`: the history lives in the embedded arena.
Agent :: struct {
	using options:  Options,
	arena:          virtual.Arena,
	history:        [dynamic]provider.Message,
	specs:          []provider.Tool_Spec,
	session_failed: bool,
}

init :: proc(a: ^Agent, options: Options) -> runtime.Allocator_Error {
	a^ = {options = options}
	if a.max_turns <= 0 {
		a.max_turns = DEFAULT_MAX_TURNS
	}
	virtual.arena_init_growing(&a.arena) or_return
	allocator := virtual.arena_allocator(&a.arena)
	a.history = make([dynamic]provider.Message, allocator)
	a.specs = tools.builtin_specs(allocator)

	commands := ""
	if a.gate.isolation == .Sandboxed {
		commands = " Commands run in a sandbox: only the workspace and a private, temporary /tmp are writable, " +
			"and the rest of the home directory is hidden."
	}
	system := fmt.tprintf(
		"You are OpenVoid, a coding assistant in a terminal. The workspace is %s. " +
		"Use the tools to look at files instead of guessing. Paths are relative to the workspace. " +
		"If a tool fails, read the error and adapt. Be brief.%s",
		a.gate.root, commands,
	)
	append(&a.history, provider.Message{role = .System, content = valid_text(a, system)})
	return nil
}

destroy :: proc(a: ^Agent) {
	virtual.arena_destroy(&a.arena)
	a^ = {}
}

// Handles one user prompt. The error message lives as long as the agent.
run :: proc(a: ^Agent, prompt: string) -> provider.Error {
	before := len(a.history)
	add(a, {role = .User, content = valid_text(a, prompt)})

	for turn in 0 ..< a.max_turns {
		done, err := step(a)
		if err.kind != .None {
			if turn == 0 && len(a.history) == before + 1 {
				// Nothing happened yet: drop the prompt so it can be retried.
				resize(&a.history, before)
			}
			return err
		}
		if done {
			return {}
		}
	}
	return {.Failed, fmt.aprintf("stopped after %d model turns without a final answer", a.max_turns, allocator = virtual.arena_allocator(&a.arena))}
}

@(private)
step :: proc(a: ^Agent) -> (done: bool, err: provider.Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	allocator := virtual.arena_allocator(&a.arena)

	sink := provider.Sink{a.observer.data, a.observer.text, a.observer.warning}
	message: provider.Message
	message, err = a.model.complete(a.model.data, {a.history[:], a.specs}, sink, allocator)
	if err.kind != .None {
		return
	}
	if message.usage != {} && a.observer.usage != nil {
		a.observer.usage(a.observer.data, message.usage)
	}

	// Malformed arguments are reported to the model below, but servers reject
	// a history that contains them.
	calls := message.tool_calls
	message.tool_calls = make([]provider.Tool_Call, len(calls), allocator)
	for call, i in calls {
		message.tool_calls[i] = call
		if _, ok := textutil.parse_object(call.arguments, context.temp_allocator); !ok {
			message.tool_calls[i].arguments = "{}"
		}
	}
	add(a, message)
	if len(calls) == 0 {
		return true, {}
	}

	// Every call needs a result, or the next request would be invalid.
	for call in calls {
		result := tools.Result{output = "cancelled by the user", failed = true}
		if !interrupt.requested() {
			if a.observer.tool_call != nil {
				a.observer.tool_call(a.observer.data, call)
			}
			result = tools.execute(a.gate, call.name, call.arguments, context.temp_allocator)
			result.output = textutil.redact(result.output, a.secrets, context.temp_allocator)
			if a.observer.tool_result != nil {
				a.observer.tool_result(a.observer.data, result)
			}
		}
		content := fmt.tprintf("error: %s", result.output) if result.failed else result.output
		add(a, {role = .Tool, content = valid_text(a, content), tool_call_id = call.id, failed = result.failed})
	}
	if interrupt.requested() {
		return false, {.Interrupted, "interrupted"}
	}
	return
}

// Adds a message to the history and the transcript.
@(private)
add :: proc(a: ^Agent, message: provider.Message) {
	append(&a.history, message)
	if a.session == nil || a.session_failed {
		return
	}
	if err := session.write_message(a.session, message); err != nil {
		a.session_failed = true
		if a.observer.warning != nil {
			a.observer.warning(a.observer.data, "cannot write the session transcript; it is incomplete")
		}
	}
}

// Copies text into the history arena, replacing bytes that are not UTF-8.
@(private)
valid_text :: proc(a: ^Agent, text: string) -> string {
	return strings.to_valid_utf8(text, "\ufffd", virtual.arena_allocator(&a.arena))
}
