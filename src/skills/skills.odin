// Skills: folders with a SKILL.md that says how to do a certain kind of work.
// The model only sees names and descriptions, and loads the text when needed.
package skills

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import "../bundles"
import "../permissions"
import "../provider"
import "../textutil"
import "../tools"

MAX_SKILLS      :: 50
MAX_DESCRIPTION :: 500
MAX_FILE        :: 64 * 1024

Skill :: struct {
	name, description: string,
	directory:         string, // canonical
}

Library :: struct {
	skills:   []Skill, // sorted by name
	commands: []Command,
	agents:   []Agent,
	secrets:  []string,
}

@(private)
SPECS := [1]provider.Tool_Spec {
	{
		name = "skill",
		description = "Loads a skill: instructions for a certain kind of work. With `file`, reads another file of the skill that its instructions mention.",
		parameters = `{"type":"object","properties":{"name":{"type":"string"},"file":{"type":"string","description":"Path relative to the skill"}},"required":["name"]}`,
	},
}

// Finds the user's skills, those of the bundles and those of the project, which
// must be trusted. The first of them wins when names are the same.
load :: proc(gate: ^permissions.Gate, home: string, allocator := context.allocator) -> (library: Library) {
	found := make([dynamic]Skill, allocator)
	installed := bundles.list(home, context.temp_allocator)
	add_own(&found, fmt.tprintf("%s/.config/openvoid/skills", home), allocator)
	for bundle in installed {
		add_own(&found, fmt.tprintf("%s/skills", bundle.directory), allocator)
	}
	for parent in ([]string{".agents/skills", ".claude/skills"}) {
		path, err := permissions.resolve(gate, parent, context.temp_allocator)
		if err != .None {
			continue
		}
		for name in folders(path) {
			directory, refused := permissions.resolve(gate, fmt.tprintf("%s/%s", parent, name), context.temp_allocator)
			if refused == .None {
				add(&found, name, directory, allocator)
			}
		}
	}
	slice.sort_by(found[:], proc(a, b: Skill) -> bool { return a.name < b.name })
	library.skills = found[:]
	library.commands = load_commands(gate, home, installed, allocator)
	library.agents = load_agents(gate, home, installed, allocator)
	return
}

// Only what is in one bundle.
load_folder :: proc(directory: string, allocator := context.allocator) -> (library: Library) {
	found := make([dynamic]Skill, allocator)
	commands := make([dynamic]Command, allocator)
	agents := make([dynamic]Agent, allocator)
	add_own(&found, fmt.tprintf("%s/skills", directory), allocator)
	add_commands(&commands, fmt.tprintf("%s/commands", directory), allocator)
	add_agents(&agents, fmt.tprintf("%s/agents", directory), allocator)
	return {skills = found[:], commands = commands[:], agents = agents[:]}
}

// The user's own links may lead anywhere.
@(private)
add_own :: proc(found: ^[dynamic]Skill, parent: string, allocator: runtime.Allocator) {
	for name in folders(parent) {
		if directory, ok := permissions.canonical(fmt.tprintf("%s/%s", parent, name), context.temp_allocator); ok {
			add(found, name, directory, allocator)
		}
	}
}

find :: proc(library: ^Library, name: string) -> ^Skill {
	for &skill in library.skills {
		if skill.name == name {
			return &skill
		}
	}
	return nil
}

// The part of the system prompt about skills, or "".
summary :: proc(library: ^Library, allocator := context.allocator) -> string {
	if len(library.skills) == 0 {
		return ""
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, "\n\nSkills. When a task fits one of them, load it with the skill tool before you start:\n")
	for skill in library.skills {
		fmt.sbprintf(&b, "\n- %s: %s", skill.name, skill.description)
	}
	return strings.to_string(b)
}

external :: proc(library: ^Library) -> tools.External {
	return {library, SPECS[:] if len(library.skills) > 0 else nil, call}
}

// The prompt for "/name rest", or `ok` false if there is no such skill or
// command.
expand :: proc(library: ^Library, line: string, allocator := context.allocator) -> (prompt: string, ok: bool) {
	if !strings.has_prefix(line, "/") {
		return
	}
	end := strings.index_any(line, " \n")
	name := line[1:] if end < 0 else line[1:end]
	rest := "" if end < 0 else strings.trim_space(line[end:])
	skill := find(library, name)
	if skill == nil {
		return expand_command(library, name, rest, allocator)
	}
	text, problem := read(skill, "SKILL.md")
	if problem != "" {
		return
	}
	text = textutil.redact(with_place(skill, text), library.secrets, context.temp_allocator)
	if rest == "" {
		return fmt.aprintf("Use the skill %s:\n\n%s", name, text, allocator = allocator), true
	}
	return fmt.aprintf("Use the skill %s:\n\n%s\n\nFor this: %s", name, text, rest, allocator = allocator), true
}

@(private)
call :: proc(data: rawptr, name, arguments: string, allocator: runtime.Allocator) -> tools.Result {
	library := (^Library)(data)
	args, ok := textutil.parse_object(arguments, context.temp_allocator)
	wanted, has_name := textutil.string_field(args, "name")
	if !ok || !has_name {
		return {output = strings.clone("missing string argument \"name\"", allocator), failed = true}
	}
	skill := find(library, wanted)
	if skill == nil {
		return {output = fmt.aprintf("there is no skill %q", wanted, allocator = allocator), failed = true}
	}
	file := "SKILL.md"
	if value, given := args["file"]; given {
		is_string: bool
		file, is_string = value.(json.String)
		if !is_string {
			return {output = strings.clone("\"file\" must be a string", allocator), failed = true}
		}
	}
	text, problem := read(skill, file)
	if problem != "" {
		return {output = strings.clone(problem, allocator), failed = true}
	}
	return {output = strings.clone(with_place(skill, text) if file == "SKILL.md" else text, allocator)}
}

// The instructions of a skill may tell the model to run a script in it.
@(private)
with_place :: proc(skill: ^Skill, text: string) -> string {
	if len(folders(skill.directory)) < 2 {
		return text
	}
	return fmt.tprintf("(The files of this skill are in %s. Commands can read and run them there.)\n\n%s", skill.directory, text)
}

// In the temp allocator. Nothing outside the skill's folder can be read.
@(private)
read :: proc(skill: ^Skill, file: string) -> (text: string, problem: string) {
	gate := permissions.Gate{root = skill.directory}
	path, err := permissions.resolve(&gate, file, context.temp_allocator)
	if err != .None || permissions.is_env_file(path) || permissions.is_env_file(file) {
		return "", "that file is not part of the skill"
	}
	info, stat_err := os.stat(path, context.temp_allocator)
	if stat_err != nil || info.type != .Regular {
		return "", "the skill has no such file"
	}
	handle, open_err := os.open(path)
	if open_err != nil {
		return "", "cannot read the file"
	}
	defer os.close(handle)
	buffer := make([]byte, MAX_FILE + 1, context.temp_allocator)
	count, _ := os.read_full(handle, buffer)
	text = strings.to_valid_utf8(string(buffer[:min(count, MAX_FILE)]), "\ufffd", context.temp_allocator)
	text = strings.trim_prefix(text, "\ufeff") // some editors on Windows write it, and it would hide the header
	if count > MAX_FILE {
		text = fmt.tprintf("%s\n[truncated: first %d bytes]", text, MAX_FILE)
	}
	return text, ""
}

@(private)
add :: proc(found: ^[dynamic]Skill, name, directory: string, allocator: runtime.Allocator) {
	if len(found) >= MAX_SKILLS || !is_plain_name(name) {
		return
	}
	for other in found {
		if other.name == name {
			return
		}
	}
	skill := Skill{directory = directory}
	text, problem := read(&skill, "SKILL.md")
	if problem != "" {
		return
	}
	append(found, Skill{strings.clone(name, allocator), strings.clone(short(describe(text)), allocator), strings.clone(directory, allocator)})
}

// The description from the header between two "---" lines. Knows as much YAML
// as is common there: plain, quoted and folded text. Without a header, the
// first line of the text.
@(private)
describe :: proc(text: string) -> string {
	if description, has_header := header_field(text, "description"); description != "" || has_header {
		return description
	}
	rest := text
	first, _ := strings.split_lines_iterator(&rest)
	return "" if strings.trim_space(first) == "---" else strings.trim_space(strings.trim_left(first, "# "))
}

// The value of a member of the header. A list on several lines ends up on one.
@(private)
header_field :: proc(text, key: string) -> (value: string, found: bool) {
	rest := text
	first, _ := strings.split_lines_iterator(&rest)
	if strings.trim_space(first) != "---" {
		return
	}
	b := strings.builder_make(context.temp_allocator)
	for line in strings.split_lines_iterator(&rest) {
		content := strings.trim_space(line)
		if content == "---" {
			break
		}
		if !found && strings.has_prefix(line, key) && strings.has_prefix(line[len(key):], ":") {
			found = true
			content = strings.trim_space(line[len(key) + 1:])
			switch content {
			case ">", "|", ">-", "|-", ">+", "|+":
				content = ""
			}
		} else if found && line != "" && line[0] != ' ' && line[0] != '\t' && line[0] != '-' {
			break
		}
		if found && content != "" {
			if strings.builder_len(b) > 0 {
				strings.write_byte(&b, ' ')
			}
			strings.write_string(&b, content)
		}
	}
	value = strings.to_string(b)
	if len(value) >= 2 && (value[0] == '"' || value[0] == '\'') && value[len(value) - 1] == value[0] {
		value = value[1:len(value) - 1]
	}
	return
}

// Names of the entries, sorted so that the prompt stays the same.
@(private)
folders :: proc(path: string) -> []string {
	entries, err := os.read_all_directory_by_path(path, context.temp_allocator)
	if err != nil {
		return nil
	}
	names := make([dynamic]string, context.temp_allocator)
	for entry in entries {
		append(&names, entry.name)
	}
	slice.sort(names[:])
	return names[:]
}

@(private)
is_plain_name :: proc(name: string) -> bool {
	for c in name {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		case:
			return false
		}
	}
	return name != "" && len(name) <= 64
}
