package tools

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

import "../permissions"
import "../textutil"

MAX_TASKS   :: 50
MAX_OPTIONS :: 9

// The list is for the user, who sees it in the call itself. Keeping it also
// helps the model, because it stays in the conversation.
@(private)
todo :: proc(_: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result {
	tasks, is_list := args["tasks"].(json.Array)
	if !is_list || len(tasks) == 0 || len(tasks) > MAX_TASKS {
		return failure(allocator, "\"tasks\" must be a list of 1 to %d tasks", MAX_TASKS)
	}
	open := 0
	for value in tasks {
		task, _ := value.(json.Object)
		text, _ := textutil.string_field(task, "text")
		status, _ := textutil.string_field(task, "status")
		if strings.trim_space(text) == "" {
			return failure(allocator, "every task needs a \"text\"")
		}
		switch status {
		case "open", "doing": open += 1
		case "done":
		case: return failure(allocator, "the status of a task is open, doing or done")
		}
	}
	if open == 0 {
		return {output = strings.clone("All tasks are done.", allocator)}
	}
	return {output = fmt.aprintf("Noted. %d of %d tasks are left.", open, len(tasks), allocator = allocator)}
}

@(private)
ask_user :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result {
	question, has_question := textutil.string_field(args, "question")
	if !has_question || strings.trim_space(question) == "" {
		return failure(allocator, "missing string argument \"question\"")
	}
	values, _ := args["options"].(json.Array)
	if len(values) > MAX_OPTIONS {
		return failure(allocator, "at most %d options", MAX_OPTIONS)
	}
	options := make([]string, len(values), context.temp_allocator)
	for value, i in values {
		is_text: bool
		if options[i], is_text = value.(json.String); !is_text {
			return failure(allocator, "every option must be a string")
		}
	}
	if !gate.interactive || gate.choose == nil {
		return failure(allocator, "there is no one to ask; decide yourself, and say what you assumed")
	}
	answer, answered := gate.choose(gate.ask_data, question, options)
	if !answered {
		return failure(allocator, "the user gave no answer")
	}
	return {output = fmt.aprintf("The user answered: %s", answer, allocator = allocator)}
}
