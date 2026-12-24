package skills

import "base:runtime"
import "core:fmt"
import "core:strings"

import "../bundles"
import "../permissions"

MAX_AGENTS :: 30

// A helper that the user or the project describes in a Markdown file.
Agent :: struct {
	name, description: string,
	instructions:      string,
	model:             string,   // a name from the settings; "" for that of the session
	tools:             []string, // names of built-in tools
	every_tool:        bool,     // the file does not limit them
}

@(private)
load_agents :: proc(gate: ^permissions.Gate, home: string, installed: []bundles.Bundle, allocator: runtime.Allocator) -> []Agent {
	found := make([dynamic]Agent, allocator)
	if own, ok := permissions.canonical(fmt.tprintf("%s/.config/openvoid/agents", home), context.temp_allocator); ok {
		add_agents(&found, own, allocator)
	}
	for bundle in installed {
		add_agents(&found, fmt.tprintf("%s/agents", bundle.directory), allocator)
	}
	for parent in ([]string{".agents/agents", ".claude/agents", ".opencode/agents", ".opencode/agent"}) {
		if path, err := permissions.resolve(gate, parent, context.temp_allocator); err == .None {
			add_agents(&found, path, allocator)
		}
	}
	return found[:]
}

@(private)
add_agents :: proc(found: ^[dynamic]Agent, directory: string, allocator: runtime.Allocator) {
	files: for file in folders(directory) {
		if !strings.has_suffix(file, ".md") || !is_plain_name(file[:len(file) - 3]) || len(found) >= MAX_AGENTS {
			continue
		}
		name := file[:len(file) - 3]
		for other in found {
			if other.name == name {
				continue files
			}
		}
		place := Skill{directory = directory}
		text, problem := read(&place, file)
		if problem != "" || body(text) == "" {
			continue
		}
		agent := Agent {
			name         = strings.clone(name, allocator),
			description  = strings.clone(short(describe(text)), allocator),
			instructions = strings.clone(body(text), allocator),
		}
		if model, given := header_field(text, "model"); given {
			agent.model = strings.clone(model, allocator)
		}
		list, limited := header_field(text, "tools")
		agent.every_tool = !limited
		agent.tools = tool_names(list, allocator)
		append(found, agent)
	}
}

// Understands "Read, Grep" and lists with "-" or brackets, with our names and
// those of Claude Code. Whatever is unclear gives no right.
@(private)
tool_names :: proc(list: string, allocator: runtime.Allocator) -> []string {
	names := make([dynamic]string, allocator)
	if strings.contains(list, ":") {
		return names[:] // a table such as "write: false"
	}
	rest := list
	for word in strings.fields_iterator(&rest) {
		for part in strings.split(word, ",", context.temp_allocator) {
			switch strings.trim(part, "[]\"'") {
			case "read_file", "Read":              append(&names, "read_file")
			case "list_dir", "LS":                 append(&names, "list_dir")
			case "grep", "Grep":                   append(&names, "grep")
			case "glob", "Glob":                   append(&names, "glob")
			case "edit_file", "Edit", "MultiEdit": append(&names, "edit_file")
			case "write_file", "Write":            append(&names, "write_file")
			case "run_command", "Bash":            append(&names, "run_command")
			case "web_fetch", "WebFetch":          append(&names, "web_fetch")
			}
		}
	}
	return names[:]
}
