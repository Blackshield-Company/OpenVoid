// A client for MCP servers: programs that offer tools over JSON-RPC on their
// standard input and output. See docs/mcp.md.
package mcp

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"

import "../sandbox"
import "../textutil"

Server_Config :: struct {
	name:    string,
	command: []string, // program and arguments, no shell
	env:     [][2]string,
	tools:   []string, // only these are offered; nil: all
	allow:   []string, // run without asking
}

// Reads ~/.config/openvoid/mcp.json. Servers run with the user's full rights,
// so a project must not be able to name any. `secrets` are the values of
// variables that look like keys. `problem` is empty on success.
load_config :: proc(home: string, allocator := context.allocator) -> (servers: []Server_Config, secrets: []string, problem: string) {
	path := fmt.aprintf("%s/.config/openvoid/mcp.json", home, allocator = allocator)
	data, err := os.read_entire_file(path, allocator)
	if err == .Not_Exist {
		return
	}
	if err != nil {
		return nil, nil, fmt.aprintf("cannot read %s: %s", path, os.error_string(err), allocator = allocator)
	}
	root, valid := textutil.parse_object(string(data), allocator)
	entries, has_servers := root["servers"].(json.Object)
	if !valid || !has_servers || len(root) != 1 {
		return nil, nil, fmt.aprintf("%s must be a JSON object with one member, \"servers\"", path, allocator = allocator)
	}

	list := make([dynamic]Server_Config, allocator)
	keys := make([dynamic]string, allocator)
	for name, value in entries {
		complain :: proc(path, name, text: string, allocator := context.allocator) -> ([]Server_Config, []string, string) {
			return nil, nil, fmt.aprintf("%s: server %q: %s", path, name, text, allocator = allocator)
		}
		if !is_plain_name(name) || len(name) > 24 {
			return complain(path, name, "a name has at most 24 letters, digits, - and _", allocator)
		}
		entry, is_object := value.(json.Object)
		if !is_object {
			return complain(path, name, "not an object", allocator)
		}
		server := Server_Config{name = name}
		enabled := true
		for key, field in entry {
			ok: bool
			switch key {
			case "command": server.command, ok = string_list(field, allocator)
			case "tools":   server.tools, ok = string_list(field, allocator)
			case "allow":   server.allow, ok = string_list(field, allocator)
			case "enabled": enabled, ok = field.(json.Boolean)
			case "env":
				variables, is_map := field.(json.Object)
				env := make([dynamic][2]string, allocator)
				ok = is_map
				for variable, text in variables {
					content, is_string := text.(json.String)
					ok &&= is_string && variable != ""
					append(&env, [2]string{variable, content})
					if sandbox.is_secret_variable(variable, content) && len(content) >= 8 {
						append(&keys, content)
					}
				}
				server.env = env[:]
			}
			if !ok {
				return complain(path, name, fmt.tprintf("%q is unknown or has the wrong type", key), allocator)
			}
		}
		if len(server.command) == 0 || server.command[0] == "" {
			return complain(path, name, "\"command\" must be a list: the program and its arguments", allocator)
		}
		if enabled {
			append(&list, server)
		}
	}
	// JSON objects have no order here, but the tools need a stable one.
	slice.sort_by(list[:], proc(a, b: Server_Config) -> bool { return a.name < b.name })
	return list[:], keys[:], ""
}

@(private)
string_list :: proc(value: json.Value, allocator := context.allocator) -> (list: []string, ok: bool) {
	array := value.(json.Array) or_return
	list = make([]string, len(array), allocator)
	for item, i in array {
		list[i] = item.(json.String) or_return
	}
	return list, true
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
	return name != ""
}
