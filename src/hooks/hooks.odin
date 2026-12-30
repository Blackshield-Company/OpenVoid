// Hooks: the user's own commands that run before or after a tool, or when the
// model says that it is done. See docs/hooks.md.
package hooks

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/slashpath"
import "core:strings"
import "core:time"

import "../bundles"
import "../permissions"
import "../provider"
import "../textutil"
import "../tools"

DEFAULT_TIMEOUT :: 60
MAX_TIMEOUT     :: 600
MAX_WATCHED     :: 4 * 1024 * 1024 // bytes of a file that `after_tool` watches for changes

Event :: enum {
	Before_Tool,
	After_Tool, // only after a success
	Finish,
}

Hook :: struct {
	event:   Event,
	tools:   []string, // patterns such as "mcp__*"; nil: every tool
	command: string,   // for /bin/sh
	timeout: int,      // seconds
	sandbox: bool,
}

// Reads ~/.config/openvoid/hooks.json and those of the bundles. A project cannot
// have hooks, because they run without a question. `problem` is empty on success.
load_config :: proc(home: string, allocator := context.allocator) -> (hooks: []Hook, problem: string) {
	all := make([dynamic]Hook, allocator)
	own: []Hook
	if own, problem = load_file(fmt.aprintf("%s/.config/openvoid/hooks.json", home, allocator = allocator), allocator); problem != "" {
		return
	}
	append(&all, ..own)
	paths, owners := bundles.files(home, "hooks.json", allocator)
	for path, i in paths {
		more: []Hook
		if more, problem = load_file(path, allocator); problem != "" {
			return
		}
		for &hook in more {
			hook.command = bundles.fill_in(hook.command, owners[i], allocator)
		}
		append(&all, ..more)
	}
	return all[:], ""
}

// None if there is no such file.
load_file :: proc(path: string, allocator := context.allocator) -> (hooks: []Hook, problem: string) {
	data, err := os.read_entire_file(path, allocator)
	if err == .Not_Exist {
		return
	}
	if err != nil {
		return nil, fmt.aprintf("cannot read %s: %s", path, os.error_string(err), allocator = allocator)
	}
	root, valid := textutil.parse_object(string(data), allocator)
	entries, has_hooks := root["hooks"].(json.Array)
	if !valid || !has_hooks || len(root) != 1 {
		return nil, fmt.aprintf("%s must be a JSON object with one member, the list \"hooks\"", path, allocator = allocator)
	}
	list := make([]Hook, len(entries), allocator)
	for value, i in entries {
		wrong := parse_hook(value, &list[i], allocator)
		if wrong != "" {
			return nil, fmt.aprintf("%s: hook %d: %s", path, i + 1, wrong, allocator = allocator)
		}
	}
	return list, ""
}

@(private)
parse_hook :: proc(value: json.Value, hook: ^Hook, allocator := context.allocator) -> (problem: string) {
	entry, is_object := value.(json.Object)
	if !is_object {
		return "not an object"
	}
	hook^ = {timeout = DEFAULT_TIMEOUT, sandbox = true}
	has_event := false
	for key, field in entry {
		ok: bool
		switch key {
		case "event":
			name, _ := field.(json.String)
			ok = true
			switch name {
			case "before_tool": hook.event = .Before_Tool
			case "after_tool":  hook.event = .After_Tool
			case "finish":      hook.event = .Finish
			case:
				return "\"event\" must be before_tool, after_tool or finish"
			}
			has_event = true
		case "command":
			hook.command, ok = field.(json.String)
		case "sandbox":
			hook.sandbox, ok = field.(json.Boolean)
		case "timeout":
			number: json.Float
			number, ok = field.(json.Float)
			ok &&= number >= 1 && number <= MAX_TIMEOUT
			hook.timeout = int(number) if ok else 0
		case "tools":
			names: json.Array
			names, ok = field.(json.Array)
			patterns := make([]string, len(names), allocator)
			for name, i in names {
				is_string: bool
				patterns[i], is_string = name.(json.String)
				ok &&= is_string
			}
			hook.tools = patterns
		}
		if !ok {
			return fmt.tprintf("%q is unknown or has a wrong value", key)
		}
	}
	if !has_event || strings.trim_space(hook.command) == "" {
		return "needs \"event\" and \"command\""
	}
	if hook.event == .Finish && hook.tools != nil {
		return "\"tools\" does not go with the event finish"
	}
	return ""
}

// Asks the hooks for `before_tool`. The first one that fails, for whatever
// reason, stops the call: a guard that is broken must not let things pass.
before_tool :: proc(hooks: []Hook, gate: ^permissions.Gate, call: provider.Tool_Call) -> (refusal: string, refused: bool) {
	for &hook in hooks {
		// A guard for commands must see those in the background as well.
		guarded := matches(&hook, call.name) || call.name == "start_command" && matches(&hook, permissions.COMMAND_TOOL)
		if hook.event == .Before_Tool && guarded {
			if output, ok := run(&hook, gate, call, ""); !ok {
				return fmt.tprintf("a hook of the user stopped this call: %s", output), true
			}
		}
	}
	return
}

// Runs the hooks for `after_tool`, and returns `output` with what they said.
after_tool :: proc(hooks: []Hook, gate: ^permissions.Gate, call: provider.Tool_Call, output: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, output)
	path, before: string
	watched, ran := false, false
	for &hook in hooks {
		if hook.event != .After_Tool || !matches(&hook, call.name) {
			continue
		}
		if !ran {
			path, before, watched = written_file(gate, call)
		}
		ran = true
		said, ok := run(&hook, gate, call, output)
		if said != "" || !ok {
			fmt.sbprintf(&b, "\n\n[%s of the user's hook `%s`]\n%s", "output" if ok else "FAILURE", hook.command, said)
		}
	}
	if !watched {
		return strings.to_string(b)
	}
	// A formatter, for example. Without this, /undo would not know the file.
	if after, err := os.read_entire_file(path, context.temp_allocator); err == nil && string(after) != before {
		if gate.changed != nil {
			gate.changed(gate.changed_data, {path = path, existed = true, before = before, after = string(after)})
		}
		strings.write_string(&b, "\n\n[a hook changed this file afterwards; read it again before you edit it]")
	}
	return strings.to_string(b)
}

// Runs the hooks for `finish`. `complaint` is what the model has to deal with
// before it is really done.
finish :: proc(hooks: []Hook, gate: ^permissions.Gate) -> (complaint: string) {
	for &hook in hooks {
		if hook.event == .Finish {
			if output, ok := run(&hook, gate, {}, ""); !ok {
				return fmt.tprintf("The user's check `%s` fails, so this is not finished yet:\n\n%s", hook.command, output)
			}
		}
	}
	return ""
}

@(private)
matches :: proc(hook: ^Hook, tool: string) -> bool {
	if hook.tools == nil {
		return true
	}
	for pattern in hook.tools {
		if matched, err := slashpath.match(pattern, tool); matched && err == nil {
			return true
		}
	}
	return false
}

@(private)
run :: proc(hook: ^Hook, gate: ^permissions.Gate, call: provider.Tool_Call, result: string) -> (output: string, ok: bool) {
	isolation := gate.isolation
	if !hook.sandbox {
		isolation = .Disabled
	} else if isolation == .Unavailable {
		return "there is no working sandbox; to run this hook without one, set \"sandbox\" to false", false
	}
	names := [Event]string{.Before_Tool = "before_tool", .After_Tool = "after_tool", .Finish = "finish"}
	Input :: struct {
		event, workspace: string,
		tool:             string `json:"tool,omitempty"`,
		arguments:        json.Object `json:"arguments,omitempty"`,
		result:           string `json:"result,omitempty"`,
	}
	arguments, _ := textutil.parse_object(call.arguments, context.temp_allocator)
	textutil.whole_numbers(arguments)
	input, err := json.marshal(Input {
		names[hook.event], gate.root, call.name, arguments, strings.to_valid_utf8(result, "\ufffd", context.temp_allocator),
	}, {sort_maps_by_key = true}, context.temp_allocator)
	if err != nil {
		return "cannot write the input of the hook", false
	}

	done := tools.shell(gate.root, hook.command, time.Duration(hook.timeout) * time.Second, context.temp_allocator, isolation, permissions.wrapper(gate), string(input))
	// The first line says how it ended.
	first, _, rest := strings.partition(done.output, "\n")
	output = strings.trim_space(rest)
	if done.failed && output == "" {
		output = first
	}
	return output, !done.failed
}

// The file that a call has just written, if it was one that does so.
written_file :: proc(gate: ^permissions.Gate, call: provider.Tool_Call) -> (path, content: string, ok: bool) {
	if call.name != "edit_file" && call.name != "write_file" {
		return
	}
	arguments := textutil.parse_object(call.arguments, context.temp_allocator) or_return
	given := textutil.string_field(arguments, "path") or_return
	refused: permissions.Path_Error
	path, refused = permissions.resolve(gate, given, context.temp_allocator)
	info, stat_err := os.stat(path, context.temp_allocator)
	if refused != .None || stat_err != nil || info.type != .Regular || info.size > MAX_WATCHED {
		return
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	return path, string(data), err == nil
}
