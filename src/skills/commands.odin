package skills

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"

import "../bundles"
import "../permissions"
import "../textutil"

MAX_COMMANDS :: 100

// A prompt in a Markdown file that the user starts with "/name arguments".
Command :: struct {
	name, description: string,
	directory, file:   string,
}

// Finds the commands in the same places as the skills.
@(private)
load_commands :: proc(gate: ^permissions.Gate, home: string, installed: []bundles.Bundle, allocator: runtime.Allocator) -> []Command {
	found := make([dynamic]Command, allocator)
	if own, ok := permissions.canonical(fmt.tprintf("%s/.config/openvoid/commands", home), context.temp_allocator); ok {
		add_commands(&found, own, allocator)
	}
	for bundle in installed {
		add_commands(&found, fmt.tprintf("%s/commands", bundle.directory), allocator)
	}
	for parent in ([]string{".agents/commands", ".claude/commands", ".opencode/commands", ".opencode/command"}) {
		if path, err := permissions.resolve(gate, parent, context.temp_allocator); err == .None {
			add_commands(&found, path, allocator)
		}
	}
	return found[:]
}

@(private)
add_commands :: proc(found: ^[dynamic]Command, directory: string, allocator: runtime.Allocator) {
	files: for file in folders(directory) {
		if !strings.has_suffix(file, ".md") || !is_plain_name(file[:len(file) - 3]) || len(found) >= MAX_COMMANDS {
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
		if problem != "" {
			continue
		}
		append(found, Command {
			strings.clone(name, allocator), strings.clone(short(describe(text)), allocator),
			strings.clone(directory, allocator), strings.clone(file, allocator),
		})
	}
}

@(private)
expand_command :: proc(library: ^Library, name, arguments: string, allocator: runtime.Allocator) -> (prompt: string, ok: bool) {
	for command in library.commands {
		if command.name != name {
			continue
		}
		place := Skill{directory = command.directory}
		text, problem := read(&place, command.file)
		if problem != "" {
			return
		}
		text = textutil.redact(body(text), library.secrets, context.temp_allocator)
		return fill_in(text, arguments, allocator), true
	}
	return
}

// Puts the arguments in for $ARGUMENTS and $1 to $9. A command that uses none
// of them gets the arguments at the end. Replaced text is not looked at again.
@(private)
fill_in :: proc(text, arguments: string, allocator: runtime.Allocator) -> string {
	ALL :: "$ARGUMENTS"
	words := strings.fields(arguments, context.temp_allocator)
	b := strings.builder_make(allocator)
	used := false
	rest := text
	for {
		at := strings.index_byte(rest, '$')
		if at < 0 {
			break
		}
		strings.write_string(&b, rest[:at])
		rest = rest[at:]
		if strings.has_prefix(rest, ALL) {
			strings.write_string(&b, arguments)
			rest = rest[len(ALL):]
			used = true
		} else if len(rest) > 1 && rest[1] >= '1' && rest[1] <= '9' && (len(rest) == 2 || rest[2] < '0' || rest[2] > '9') {
			number, _ := strconv.parse_int(rest[1:2])
			if number <= len(words) {
				strings.write_string(&b, words[number - 1])
			}
			rest = rest[2:]
			used = true
		} else {
			strings.write_byte(&b, '$')
			rest = rest[1:]
		}
	}
	strings.write_string(&b, rest)
	if !used && arguments != "" {
		fmt.sbprintf(&b, "\n\n%s", arguments)
	}
	return strings.to_string(b)
}

// The text without the header between two "---" lines.
@(private)
body :: proc(text: string) -> string {
	rest := text
	first, _ := strings.split_lines_iterator(&rest)
	if strings.trim_space(first) != "---" {
		return strings.trim_space(text)
	}
	for line in strings.split_lines_iterator(&rest) {
		if strings.trim_space(line) == "---" {
			return strings.trim_space(rest)
		}
	}
	return strings.trim_space(text)
}

@(private)
short :: proc(description: string) -> string {
	if len(description) <= MAX_DESCRIPTION {
		return description
	}
	return strings.to_valid_utf8(description[:MAX_DESCRIPTION], "", context.temp_allocator)
}
