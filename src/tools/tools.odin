// Tools the model can call. Every tool gets the permission gate and must use
// it; failures are ordinary results, so the model can react to them.
package tools

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

import "../permissions"
import "../provider"
import "../textutil"

Result :: struct {
	output: string,
	failed: bool,
	images: []provider.Image, // for the model, besides `output`
}

// Tools that come from elsewhere. `call` must ask the gate itself.
External :: struct {
	data:  rawptr,
	specs: []provider.Tool_Spec, // names must differ from the built-in ones
	call:  proc(data: rawptr, name, arguments: string, allocator: runtime.Allocator) -> Result,
}

Tool :: struct {
	spec: provider.Tool_Spec,
	run:  proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result,
}

@(rodata)
BUILTIN := [?]Tool {
	{
		spec = {
			name = "read_file",
			description = "Read a text file in the workspace, or look at a picture (PNG, JPEG, GIF, WebP). Long files come in parts: go on with offset.",
			parameters = `{"type":"object","properties":{"path":{"type":"string","description":"File path, relative to the workspace"},"offset":{"type":"integer","description":"First line to read, starting at 1"},"limit":{"type":"integer","description":"Number of lines"}},"required":["path"]}`,
		},
		run = read_file,
	},
	{
		spec = {
			name = "list_dir",
			description = "List a directory in the workspace. Directories end with a slash.",
			parameters = `{"type":"object","properties":{"path":{"type":"string","description":"Directory path, relative to the workspace. Use . for the workspace itself"}},"required":["path"]}`,
		},
		run = list_dir,
	},
	{
		spec = {
			name = "grep",
			description = "Search file contents in the workspace line by line with a regular expression. Returns path:line: text. Skips what .gitignore excludes.",
			parameters = `{"type":"object","properties":{"pattern":{"type":"string","description":"Regular expression; escape special characters to search for them"},"path":{"type":"string","description":"Directory or file to search, default the whole workspace"},"glob":{"type":"string","description":"Only files with a matching path, such as *.{c,h} or src/**/*.py"},"ignore_case":{"type":"boolean"}},"required":["pattern"]}`,
		},
		run = grep,
	},
	{
		spec = {
			name = "glob",
			description = "Find files in the workspace by name, newest first. Skips what .gitignore excludes.",
			parameters = `{"type":"object","properties":{"pattern":{"type":"string","description":"Such as *.odin (in any directory) or src/**/test_*.py"},"path":{"type":"string","description":"Directory to search, default the whole workspace"}},"required":["pattern"]}`,
		},
		run = glob_files,
	},
	{
		spec = {
			name = "edit_file",
			description = "Replace text in a file. Prefer this to write_file for changing an existing file. The user is asked first.",
			parameters = `{"type":"object","properties":{"path":{"type":"string","description":"File path, relative to the workspace"},"old_text":{"type":"string","description":"Text to replace, copied exactly from the file, with enough lines around it to be unique"},"new_text":{"type":"string","description":"Text to put in its place"},"replace_all":{"type":"boolean","description":"Replace every occurrence"}},"required":["path","old_text","new_text"]}`,
		},
		run = edit_file,
	},
	{
		spec = {
			name = "write_file",
			description = "Create or replace a whole text file in the workspace. The user is asked first.",
			parameters = `{"type":"object","properties":{"path":{"type":"string","description":"File path, relative to the workspace"},"content":{"type":"string","description":"The complete new content"}},"required":["path","content"]}`,
		},
		run = write_file,
	},
	{
		spec = {
			name = "run_command",
			description = "Run a shell command in the workspace and return its exit code and output. The user is asked first.",
			parameters = `{"type":"object","properties":{"command":{"type":"string","description":"Command line for /bin/sh"},"timeout":{"type":"integer","description":"Seconds, default 120, at most 600"}},"required":["command"]}`,
		},
		run = run_command,
	},
	{
		spec = {
			name = "web_fetch",
			description = "Read a web page as text. The user is asked first. Use it for documentation the task needs, not for guessing addresses.",
			parameters = `{"type":"object","properties":{"url":{"type":"string"},"offset":{"type":"integer","description":"First line to read, starting at 1"},"limit":{"type":"integer","description":"Number of lines"}},"required":["url"]}`,
		},
		run = web_fetch,
	},
	{
		spec = {
			name = "todo",
			description = "Show the user your list of tasks. Use it for work with three or more steps, and send the whole list again whenever one changes.",
			parameters = `{"type":"object","properties":{"tasks":{"type":"array","items":{"type":"object","properties":{"text":{"type":"string"},"status":{"type":"string","enum":["open","doing","done"]}},"required":["text","status"]}}},"required":["tasks"]}`,
		},
		run = todo,
	},
	{
		spec = {
			name = "ask_user",
			description = "Ask the user a question. Only for decisions that are theirs and that you cannot settle by looking or with a sensible default.",
			parameters = `{"type":"object","properties":{"question":{"type":"string"},"options":{"type":"array","items":{"type":"string"},"description":"Possible answers, the one you recommend first"}},"required":["question"]}`,
		},
		run = ask_user,
	},
}

builtin_specs :: proc(allocator := context.allocator) -> []provider.Tool_Spec {
	specs := make([]provider.Tool_Spec, len(BUILTIN), allocator)
	for tool, i in BUILTIN {
		specs[i] = tool.spec
	}
	return specs
}

// Runs a tool by name. `arguments` is the JSON text from the model.
execute :: proc(gate: ^permissions.Gate, name, arguments: string, allocator := context.allocator) -> Result {
	for tool in BUILTIN {
		if tool.spec.name != name {
			continue
		}
		args, ok := textutil.parse_object(arguments, context.temp_allocator)
		if !ok {
			return failure(allocator, "arguments are not a valid JSON object: %s", arguments)
		}
		if permissions.judge(gate, name, subject(gate, name, args)) == .Deny {
			return failure(allocator, "%s", permissions.decision_message(.Forbidden))
		}
		return tool.run(gate, args, allocator)
	}
	return failure(allocator, "unknown tool %q", name)
}

// What the rules look at: the command, or the path in the workspace. A path
// outside it, which needs full access, is absolute.
@(private)
subject :: proc(gate: ^permissions.Gate, name: string, args: json.Object) -> string {
	if name == permissions.COMMAND_TOOL {
		command, _ := textutil.string_field(args, "command")
		return command
	}
	if name == "web_fetch" {
		url, _ := textutil.string_field(args, "url")
		return url
	}
	path, given := textutil.string_field(args, "path")
	if !given {
		return "."
	}
	resolved, err := permissions.resolve(gate, path, context.temp_allocator)
	return relative(gate, resolved) if err == .None else path
}

@(private)
relative :: proc(gate: ^permissions.Gate, path: string) -> string {
	if path == gate.root {
		return "."
	}
	if !permissions.contains(gate, path) {
		return path // only with full access
	}
	return strings.trim_prefix(strings.trim_prefix(path, gate.root), "/")
}

@(private)
failure :: proc(allocator: runtime.Allocator, format: string, args: ..any) -> Result {
	return {output = fmt.aprintf(format, ..args, allocator = allocator), failed = true}
}

// Asks for approval. With a `danger`, a clause that says what is wrong, --yes
// is not enough. The result is only meaningful when `allowed` is false.
approve :: proc(gate: ^permissions.Gate, tool, subject, question: string, allocator: runtime.Allocator, danger := "", site := "") -> (refusal: Result, allowed: bool) {
	question := question
	if danger != "" {
		question = fmt.tprintf("Careful: %s.\n%s", danger, question)
	}
	decision := permissions.authorize(gate, {tool, subject, question, danger != "", site != "", site})
	if decision == .Allowed {
		return {}, true
	}
	if decision == .No_Terminal && danger != "" {
		return failure(allocator, "permission denied: %s. This needs approval even with --yes, and there is no terminal to ask on", danger), false
	}
	return {output = strings.clone(permissions.decision_message(decision), allocator), failed = true}, false
}
