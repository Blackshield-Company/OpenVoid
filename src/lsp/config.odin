// Language servers: after the model has changed a file, they say what is wrong
// with it. See docs/language-servers.md.
package lsp

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

import "../textutil"

Server_Config :: struct {
	command: []string,
	files:   []string, // ends of file names, such as ".c"
}

// Starts without being asked for, because it runs no code of the project.
// Others do: build scripts, or plugins that the project brings along.
@(private)
clangd_command := []string{"clangd", "--log=error", "--background-index=false"}
@(private)
clangd_files := []string{".c", ".h", ".cc", ".cpp", ".cxx", ".hpp", ".hh"}

// Reads ~/.config/openvoid/language_servers.json. A project cannot have one.
// `problem` is empty on success.
load_config :: proc(home: string, allocator := context.allocator) -> (servers: []Server_Config, problem: string) {
	list := make([dynamic]Server_Config, allocator)
	path := fmt.aprintf("%s/.config/openvoid/language_servers.json", home, allocator = allocator)
	data, err := os.read_entire_file(path, allocator)
	if err == .Not_Exist {
		append(&list, Server_Config{clangd_command, clangd_files})
		return list[:], ""
	}
	if err != nil {
		return nil, fmt.aprintf("cannot read %s: %s", path, os.error_string(err), allocator = allocator)
	}
	root, valid := textutil.parse_object(string(data), allocator)
	entries, has_servers := root["servers"].(json.Array)
	if !valid || !has_servers || len(root) != 1 {
		return nil, fmt.aprintf("%s must be a JSON object with one member, the list \"servers\"", path, allocator = allocator)
	}
	for value, i in entries {
		entry, _ := value.(json.Object)
		command, has_command := texts(entry["command"], allocator)
		files, has_files := texts(entry["files"], allocator)
		if !has_command || !has_files || len(entry) != 2 {
			return nil, fmt.aprintf("%s: server %d needs \"command\" and \"files\", two lists of texts, and nothing else", path, i + 1, allocator = allocator)
		}
		append(&list, Server_Config{command, files})
	}
	return list[:], ""
}

@(private)
texts :: proc(value: json.Value, allocator := context.allocator) -> (list: []string, ok: bool) {
	values := value.(json.Array) or_return
	list = make([]string, len(values), allocator)
	for each, i in values {
		text := each.(json.String) or_return
		if text == "" {
			return nil, false
		}
		list[i] = text
	}
	return list, len(list) > 0
}

// What the protocol calls the language of a file.
@(private)
language_id :: proc(path: string) -> string {
	extension := path[strings.last_index_byte(path, '.') + 1:]
	switch extension {
	case "h":                         return "c"
	case "cc", "cxx", "hpp", "hh":    return "cpp"
	case "py":                        return "python"
	case "rs":                        return "rust"
	case "ts", "mts", "cts":          return "typescript"
	case "tsx":                       return "typescriptreact"
	case "js", "mjs", "cjs":          return "javascript"
	case "jsx":                       return "javascriptreact"
	case "rb":                        return "ruby"
	case "sh", "bash":                return "shellscript"
	case "cs":                        return "csharp"
	case "kt":                        return "kotlin"
	case "ex", "exs":                 return "elixir"
	case "hs":                        return "haskell"
	}
	return extension
}
