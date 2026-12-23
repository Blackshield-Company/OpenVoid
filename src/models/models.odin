// The models of a session: which one answers, how to switch, and which one
// takes over when a server fails. To the agent it looks like one provider.
package models

import "base:runtime"
import "core:fmt"
import "core:strings"

import "../config"
import "../provider"

// Must not be moved after `init`.
Models :: struct {
	choices:   [dynamic]config.Choice, // never shrinks: messages refer to it by index
	fallback:  []string,
	current:   int,
	server:    provider.Provider, // of the current one
	allocator: runtime.Allocator,
}

// `allocator` must live as long as the session, such as an arena.
init :: proc(m: ^Models, cfg: ^config.Config, allocator: runtime.Allocator) {
	m^ = {fallback = cfg.fallback, allocator = allocator}
	m.choices = make([dynamic]config.Choice, allocator)
	append(&m.choices, cfg.choice)
	append(&m.choices, ..cfg.models)
	m.server = connect(m.choices[0])
}

destroy :: proc(m: ^Models) {
	if m.server.destroy != nil {
		m.server.destroy(m.server.data)
	}
	m^ = {}
}

// What the agent talks to.
as_provider :: proc(m: ^Models) -> provider.Provider {
	return {
		data = m,
		complete = complete,
		context_tokens = proc(data: rawptr) -> int {
			m := (^Models)(data)
			return m.choices[m.current].context_tokens
		},
		name = proc(data: rawptr) -> string {
			return label(current((^Models)(data)))
		},
		branch = branch,
	}
}

@(private)
branch :: proc(data: rawptr, name: string) -> (provider.Provider, bool) {
	from := (^Models)(data)
	index := from.current
	if name != "" {
		index = -1
		for choice, i in from.choices {
			if choice.name == name {
				index = i
			}
		}
		if index < 0 || config.choice_problem(from.choices[index]) != "" {
			return {}, false
		}
	}
	m := new(Models)
	m^ = {fallback = from.fallback, allocator = context.allocator, current = index}
	m.choices = make([dynamic]config.Choice)
	append(&m.choices, ..from.choices[:])
	m.server = connect(m.choices[index])
	result := as_provider(m)
	result.destroy = proc(data: rawptr) {
		m := (^Models)(data)
		delete(m.choices)
		destroy(m)
		free(m)
	}
	return result, true
}

current :: proc(m: ^Models) -> ^config.Choice {
	return &m.choices[m.current]
}

// Takes one of the models from the settings, or any other of the same server.
select :: proc(m: ^Models, name: string) -> (problem: string) {
	for choice, i in m.choices {
		if choice.name == name && name != "" {
			return use(m, i)
		}
	}
	choice := m.choices[m.current]
	choice.model, choice.name = strings.clone(name, m.allocator), ""
	append(&m.choices, choice)
	return use(m, len(m.choices) - 1)
}

set_effort :: proc(m: ^Models, effort: string) -> (problem: string) {
	if effort != "" && !config.is_effort(effort) {
		return "the effort is " + config.EFFORTS
	}
	m.choices[m.current].effort = strings.clone(effort, m.allocator)
	return use(m, m.current)
}

// The name in the settings, or that of the model itself.
label :: proc(choice: ^config.Choice) -> string {
	return choice.name if choice.name != "" else choice.model
}

@(private)
use :: proc(m: ^Models, index: int) -> (problem: string) {
	if problem = config.choice_problem(m.choices[index]); problem != "" {
		return
	}
	if m.server.destroy != nil {
		m.server.destroy(m.server.data)
	}
	m.current, m.server = index, connect(m.choices[index])
	return ""
}

@(private)
connect :: proc(choice: config.Choice) -> provider.Provider {
	switch choice.provider {
	case .OpenAI:    return provider.openai_make(choice.base_url, choice.model, choice.api_key, choice.effort)
	case .Anthropic: return provider.anthropic_make(choice.base_url, choice.model, choice.api_key, choice.effort)
	}
	return {}
}

@(private)
complete :: proc(data: rawptr, request: provider.Request, sink: provider.Sink, allocator := context.allocator) -> (message: provider.Message, err: provider.Error) {
	m := (^Models)(data)
	failed := make([dynamic]int, context.temp_allocator)
	for {
		request := request
		request.messages = for_current(m, request.messages)
		message, err = m.server.complete(m.server.data, request, sink, allocator)
		if err.kind != .Failed {
			message.origin = m.current + 1
			return
		}
		append(&failed, m.current)
		if !fall_back(m, failed[:], err.message, sink) {
			return
		}
	}
}

// Thoughts and native replies only go back to the model that wrote them. They
// mean nothing to another one, and another server should not get them.
@(private)
for_current :: proc(m: ^Models, messages: []provider.Message) -> []provider.Message {
	result := make([]provider.Message, len(messages), context.temp_allocator)
	copy(result, messages)
	for &message in result {
		if message.origin != m.current + 1 {
			message.native, message.reasoning = "", ""
		}
	}
	return result
}

@(private)
fall_back :: proc(m: ^Models, failed: []int, reason: string, sink: provider.Sink) -> bool {
	search: for name in m.fallback {
		for &choice, i in m.choices {
			if choice.name != name {
				continue
			}
			for index in failed {
				if index == i {
					continue search
				}
			}
			before := label(current(m))
			if use(m, i) != "" {
				continue search
			}
			if sink.warn != nil {
				sink.warn(sink.data, fmt.tprintf("%s failed: %s; going on with %s", before, reason, name))
			}
			return true
		}
	}
	return false
}
