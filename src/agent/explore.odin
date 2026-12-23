package agent

import "base:runtime"
import "core:strings"

import "../permissions"
import "../provider"
import "../textutil"
import "../tools"

HELPER_MAX_TURNS :: 30

@(private)
READING_TOOLS := [?]string{"read_file", "list_dir", "grep", "glob"}

// These change nothing either.
@(private)
TALKING_TOOLS := [?]string{"skill", "explore", "web_fetch", "todo", "ask_user"}

@(private)
EXPLORE_SPECS := [1]provider.Tool_Spec {
	{
		name = "explore",
		description = "Gives a question about the workspace to a helper that searches and reads with a context of its own, and returns only its answer. " +
			"Use it for broad questions that need many files. The helper does not know this conversation and cannot change anything.",
		parameters = `{"type":"object","properties":{"question":{"type":"string","description":"Everything the helper needs to know, and what to report"}},"required":["question"]}`,
	},
}

@(private)
HELPER_NOTE :: "\n\nYou are a helper: you can only search and read. Another agent asked you a question and sees nothing but your last message. " +
	"Answer the question completely and briefly, with file names and line numbers. Say what you could not find."

// Offers the tool `explore`. `options` are those of the main agent, and must
// outlive it.
explorer :: proc(options: ^Options) -> tools.External {
	return {options, EXPLORE_SPECS[:], explore}
}

@(private)
explore :: proc(data: rawptr, name, arguments: string, allocator: runtime.Allocator) -> tools.Result {
	options := (^Options)(data)^
	args, ok := textutil.parse_object(arguments, context.temp_allocator)
	question, has_question := textutil.string_field(args, "question")
	if !ok || !has_question || strings.trim_space(question) == "" {
		return {strings.clone("missing string argument \"question\"", allocator), true}
	}

	// Whatever the helper tries, this gate refuses all side effects.
	gate: permissions.Gate = options.gate^
	gate.read_only = true
	gate.changed = nil
	options.gate = &gate
	options.helper = true
	options.session = nil
	options.external = nil
	options.restored = nil
	options.max_turns = HELPER_MAX_TURNS
	options.instructions = strings.concatenate({options.instructions, HELPER_NOTE}, context.temp_allocator)
	options.observer.text = proc(_: rawptr, _: provider.Text_Kind, _: string) {}

	helper: Agent
	if init(&helper, options) != nil {
		return {strings.clone("out of memory", allocator), true}
	}
	defer destroy(&helper)
	if err := run(&helper, question); err.kind != .None {
		return {strings.concatenate({"the helper failed: ", err.message}, allocator), true}
	}
	answer := strings.trim_space(helper.history[len(helper.history) - 1].content)
	if answer == "" {
		return {strings.clone("the helper gave no answer", allocator), true}
	}
	return {output = strings.clone(answer, allocator)}
}
