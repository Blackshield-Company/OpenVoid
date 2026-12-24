package mcp

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

import "../textutil"

MAX_PROMPTS :: 100

// A prompt that a server offers. The user starts it with "/server:name".
Prompt :: struct {
	server:      ^Server,
	command:     string, // "server:name"
	name:        string,
	description: string,
	arguments:   []Argument,
}

Argument :: struct {
	name:     string,
	required: bool,
}

@(private)
add_prompt :: proc(prompts: ^[dynamic]Prompt, server: ^Server, entry: json.Object, allocator: runtime.Allocator) {
	name, _ := textutil.string_field(entry, "name")
	if name == "" || len(name) > 100 || !is_one_line(name) || strings.contains(name, " ") || len(prompts) >= MAX_PROMPTS {
		return
	}
	description, _ := textutil.string_field(entry, "description")
	list, _ := entry["arguments"].(json.Array)
	arguments := make([dynamic]Argument, allocator)
	for value in list {
		argument, _ := value.(json.Object)
		if text, ok := textutil.string_field(argument, "name"); ok {
			required, _ := argument["required"].(json.Boolean)
			append(&arguments, Argument{strings.clone(text, allocator), required})
		}
	}
	append(prompts, Prompt {
		server, fmt.aprintf("%s:%s", server.name, name, allocator = allocator), strings.clone(name, allocator),
		strings.clone(textutil.cut_text(description, 500), allocator), arguments[:],
	})
}

// Such as "/notes:review <file> [style]".
usage :: proc(prompt: ^Prompt, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "/%s", prompt.command)
	for argument in prompt.arguments {
		fmt.sbprintf(&b, " <%s>" if argument.required else " [%s]", argument.name)
	}
	return strings.to_string(b)
}

// Gets the text for a line such as "/notes:review main.odin". Each argument is
// a word, and the last one is the rest of the line. Not `ok` if there is no such
// prompt. The user asked for it, so there is no question.
expand :: proc(hub: ^Hub, line: string, allocator := context.allocator) -> (text, problem: string, ok: bool) {
	if !strings.has_prefix(line, "/") {
		return
	}
	end := strings.index_any(line, " \n")
	command := line[1:] if end < 0 else line[1:end]
	rest := "" if end < 0 else strings.trim_space(line[end:])
	prompt: ^Prompt
	for &each in hub.prompts {
		if each.command == command && each.server.alive {
			prompt = &each
		}
	}
	if prompt == nil {
		return
	}
	ok = true

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"name":%s,"arguments":{{`, quoted(prompt.name))
	for argument, i in prompt.arguments {
		word := rest
		if i < len(prompt.arguments) - 1 {
			space := strings.index_any(rest, " \n")
			word = rest if space < 0 else rest[:space]
		}
		rest = strings.trim_space(rest[len(word):])
		if word == "" {
			if argument.required {
				problem = fmt.aprintf("Usage: %s", usage(prompt), allocator = allocator)
				return
			}
			continue
		}
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, "%s:%s", quoted(argument.name), quoted(word))
	}
	strings.write_string(&b, "}}")

	result: json.Object
	result, problem = request(prompt.server, "prompts/get", strings.to_string(b), START_TIMEOUT)
	if problem != "" {
		problem = strings.clone(problem, allocator)
		return
	}
	messages, _ := result["messages"].(json.Array)
	out := strings.builder_make(context.temp_allocator)
	for value in messages {
		message, _ := value.(json.Object)
		content, _ := message["content"].(json.Object)
		part, has_text := textutil.string_field(content, "text")
		if !has_text {
			resource, _ := content["resource"].(json.Object)
			part, has_text = textutil.string_field(resource, "text")
		}
		if !has_text {
			continue
		}
		if strings.builder_len(out) > 0 {
			strings.write_string(&out, "\n\n")
		}
		if role, _ := textutil.string_field(message, "role"); role == "assistant" {
			strings.write_string(&out, "(An example of your answer:) ")
		}
		strings.write_string(&out, part)
	}
	if rest != "" { // more than the prompt has room for
		fmt.sbprintf(&out, "\n\n%s", rest)
	}
	text = strings.clone(textutil.cut_text(without_login(prompt.server, strings.to_string(out)), MAX_RESULT), allocator)
	if strings.trim_space(text) == "" {
		problem = strings.clone("the MCP server sent an empty prompt", allocator)
	}
	return
}
