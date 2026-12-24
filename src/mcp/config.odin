// A client for MCP servers: programs or web services that offer tools and
// prompts over JSON-RPC. See docs/mcp.md.
package mcp

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import "../bundles"
import "../sandbox"
import "../textutil"

Server_Config :: struct {
	name:     string,
	command:  []string, // program and arguments, no shell
	env:      [][2]string,
	url:      string,   // of a web service, instead of a command
	headers:  []string, // "Name: value", for the web service
	tools:    []string, // only these are offered; nil: all
	allow:    []string, // run without asking
	disabled: bool,    // kept, so that no bundle takes its name
	app:      Client_App, // for a login in the browser
	login:    Login,      // "" in `access` if there is none
	logins:   string,     // the file that it came from
}

// Reads ~/.config/openvoid/mcp.json. Servers run with the user's full rights,
// so a project must not be able to name any. `secrets` are the values of
// variables that look like keys. `problem` is empty on success.
//
// Bundles have such a file as well. The user's servers win when names are the
// same.
load_config :: proc(home: string, allocator := context.allocator) -> (servers: []Server_Config, secrets: []string, problem: string) {
	servers, secrets, problem = load_file(fmt.tprintf("%s/.config/openvoid/mcp.json", home), allocator)
	if problem != "" {
		return
	}
	logins_file := logins_path(home, allocator)
	logins: map[string]Login
	if logins, problem = load_logins(logins_file, allocator); problem != "" {
		return nil, nil, problem
	}
	paths, owners := bundles.files(home, "mcp.json", allocator)
	all := slice.clone_to_dynamic(servers, allocator)
	keys := slice.clone_to_dynamic(secrets, allocator)
	for path, i in paths {
		more, hidden, wrong := load_file(path, allocator)
		if wrong != "" {
			return nil, nil, wrong
		}
		append(&keys, ..hidden)
		next: for server in more {
			for other in all {
				if other.name == server.name {
					continue next
				}
			}
			for &word in server.command {
				word = bundles.fill_in(word, owners[i], allocator)
			}
			for &pair in server.env {
				pair[1] = bundles.fill_in(pair[1], owners[i], allocator)
			}
			append(&all, server)
		}
	}
	for &server in all {
		attach_login(&server, logins, logins_file, &keys)
	}
	return all[:], keys[:], ""
}

// None if there is no such file.
load_file :: proc(path: string, allocator := context.allocator) -> (servers: []Server_Config, secrets: []string, problem: string) {
	data, err := os.read_entire_file(path, allocator)
	if err == .Not_Exist {
		return
	}
	if err != nil {
		return nil, nil, fmt.aprintf("cannot read %s: %s", path, os.error_string(err), allocator = allocator)
	}
	return parse(path, string(data), allocator)
}

// `path` is for the problems.
parse :: proc(path, data: string, allocator := context.allocator) -> (servers: []Server_Config, secrets: []string, problem: string) {
	root, valid := textutil.parse_object(data, allocator)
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
			case "url":     server.url, ok = field.(json.String)
			case "oauth":
				server.app, ok = parse_app(field)
				if len(server.app.secret) >= 8 {
					append(&keys, server.app.secret)
				}
			case "headers":
				table, is_map := field.(json.Object)
				headers := make([dynamic]string, allocator)
				ok = is_map
				for header, text in table {
					content, is_string := text.(json.String)
					ok &&= is_string && is_plain_name(header) && is_one_line(content)
					append(&headers, fmt.aprintf("%s: %s", header, content, allocator = allocator))
					// Nobody but the server needs to see any of them.
					_, _, token := strings.partition(content, " ") // "Bearer ..."
					for secret in ([]string{content, token}) {
						if len(secret) >= 8 {
							append(&keys, secret)
						}
					}
				}
				slice.sort(headers[:])
				server.headers = headers[:]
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
		if server.url != "" {
			if server.command != nil || server.env != nil {
				return complain(path, name, "has a \"url\", so it cannot have \"command\" or \"env\"", allocator)
			}
			if wrong := check_url(server.url, len(server.headers) > 0); wrong != "" {
				return complain(path, name, wrong, allocator)
			}
		} else if len(server.command) == 0 || server.command[0] == "" {
			return complain(path, name, "needs a \"url\", or a \"command\": the list of the program and its arguments", allocator)
		} else if server.headers != nil {
			return complain(path, name, "\"headers\" are for a server with a \"url\"", allocator)
		} else if server.app != {} {
			return complain(path, name, "\"oauth\" is for a server with a \"url\"", allocator)
		}
		server.disabled = !enabled
		append(&list, server)
	}
	// JSON objects have no order here, but the tools need a stable one.
	slice.sort_by(list[:], proc(a, b: Server_Config) -> bool { return a.name < b.name })
	return list[:], keys[:], ""
}

@(private)
parse_app :: proc(value: json.Value) -> (app: Client_App, ok: bool) {
	for key, field in value.(json.Object) or_return {
		switch key {
		case "client_id":     app.id = field.(json.String) or_return
		case "client_secret": app.secret = field.(json.String) or_return
		case "port":
			number := field.(json.Float) or_return
			app.port = int(number) if number >= 1 && number <= 65535 else 0
			if json.Float(app.port) != number {
				return
			}
		case:
			return
		}
	}
	return app, app.id != "" || app.secret == ""
}

// Without encryption, tokens may only go to this computer.
@(private)
check_url :: proc(url: string, has_headers: bool) -> (problem: string) {
	if !is_one_line(url) || strings.contains_any(url, " \"<>\\") {
		return "\"url\" has characters that do not belong there"
	}
	encrypted := strings.has_prefix(url, "https://")
	if !encrypted && !strings.has_prefix(url, "http://") {
		return "\"url\" must start with https:// or http://"
	}
	host := host_of(url)
	if host == "" || strings.contains(host, "@") {
		return "\"url\" needs a host, without a user name"
	}
	if !encrypted && has_headers {
		name := host
		if port := strings.last_index_byte(name, ':'); port >= 0 && !strings.has_suffix(name, "]") {
			name = name[:port]
		}
		switch name {
		case "localhost", "127.0.0.1", "[::1]":
		case:
			return "with \"headers\", \"url\" must start with https://"
		}
	}
	return ""
}

// With the port.
@(private)
host_of :: proc(url: string) -> string {
	_, _, rest := strings.partition(url, "://")
	end := strings.index_any(rest, "/?#")
	return rest if end < 0 else rest[:end]
}

@(private)
is_one_line :: proc(text: string) -> bool {
	for i in 0 ..< len(text) {
		if text[i] < ' ' || text[i] == 0x7f {
			return false
		}
	}
	return true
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
