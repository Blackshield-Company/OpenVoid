package agent

import "core:fmt"
import "core:os"
import "core:strings"

import "../permissions"

MAX_INSTRUCTIONS :: 32 * 1024 // per file

// Collects standing instructions: the user's own from ~/.config/openvoid and
// the project's from AGENTS.md or, without one, CLAUDE.md. Only call this for
// a trusted folder. `sources` names the files that were used.
load_instructions :: proc(gate: ^permissions.Gate, home: string, allocator := context.allocator) -> (text: string, sources: []string) {
	b := strings.builder_make(allocator)
	names := make([dynamic]string, allocator)

	own := fmt.tprintf("%s/.config/openvoid/AGENTS.md", home)
	if content, ok := read_instructions(own); ok {
		fmt.sbprintf(&b, "\n\nInstructions from the user, for all projects:\n\n%s", content)
		append(&names, "~/.config/openvoid/AGENTS.md")
	}
	for name in ([]string{"AGENTS.md", "CLAUDE.md"}) {
		// Resolved like any path of the model: a link may not lead outside.
		path, err := permissions.resolve(gate, name, context.temp_allocator)
		if err != .None {
			continue
		}
		if content, ok := read_instructions(path); ok {
			fmt.sbprintf(&b, "\n\nInstructions from the project, from %s:\n\n%s", name, content)
			append(&names, name)
			break
		}
	}
	return strings.to_string(b), names[:]
}

@(private)
read_instructions :: proc(path: string) -> (content: string, ok: bool) {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil || info.type != .Regular {
		return
	}
	file, open_err := os.open(path)
	if open_err != nil {
		return
	}
	defer os.close(file)
	buffer := make([]byte, MAX_INSTRUCTIONS + 1, context.temp_allocator)
	count, _ := os.read_full(file, buffer)
	content = strings.trim_space(string(buffer[:min(count, MAX_INSTRUCTIONS)]))
	if count > MAX_INSTRUCTIONS {
		content = fmt.tprintf("%s\n[truncated: first %d bytes; read the file for the rest]", content, MAX_INSTRUCTIONS)
	}
	return content, content != ""
}
