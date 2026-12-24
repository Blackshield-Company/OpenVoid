package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import "tui"
import "userfile"

DEFAULT_STATUS :: "{state}  {model}  context {context}%"

// How the full screen looks and behaves, from ~/.config/openvoid/ui.json.
Appearance :: struct {
	status: string, // owned
	notify: bool,
}

@(private = "file")
appearance_path :: proc(home: string) -> string {
	return fmt.tprintf("%s/.config/openvoid/ui.json", home)
}

@(private = "file")
read_appearance :: proc(home: string) -> (settings: json.Object, problem: string) {
	path := appearance_path(home)
	if !os.exists(path) {
		return make(json.Object, context.temp_allocator), ""
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return nil, fmt.tprintf("%s: %s", path, os.error_string(err))
	}
	value, parse_err := json.parse(data, allocator = context.temp_allocator)
	object, is_object := value.(json.Object)
	if parse_err != nil || !is_object {
		return nil, fmt.tprintf("%s is not a JSON object", path)
	}
	return object, ""
}

// What is wrong in the file is left out and reported, in the temp allocator.
appearance_load :: proc(home: string, decoder: ^tui.Decoder) -> (a: Appearance, problems: string) {
	a = {notify = true}
	b := strings.builder_make(context.temp_allocator)
	defer if a.status == "" {
		a.status = strings.clone(DEFAULT_STATUS)
	}
	settings, problem := read_appearance(home)
	if problem != "" {
		return a, problem
	}
	names, _ := slice.map_keys(settings, context.temp_allocator)
	slice.sort(names)
	for name in names {
		value := settings[name]
		switch name {
		case "theme":
			text, ok := value.(json.String)
			if !ok || !tui.choose_theme(text) {
				fmt.sbprintfln(&b, "ui.json: \"theme\" is one of %s", strings.join(tui.theme_names(), ", ", context.temp_allocator))
			}
		case "status":
			text, ok := value.(json.String)
			if !ok {
				fmt.sbprintln(&b, "ui.json: \"status\" is a text")
			} else if a.status == "" {
				a.status = strings.clone(text)
			}
		case "notifications":
			on, ok := value.(json.Boolean)
			if !ok {
				fmt.sbprintln(&b, "ui.json: \"notifications\" is true or false")
			}
			a.notify = on if ok else true
		case "keys":
			keys, ok := value.(json.Object)
			if !ok {
				fmt.sbprintln(&b, "ui.json: \"keys\" is an object such as {\"ctrl-t\": \"details\"}")
			}
			pressed, _ := slice.map_keys(keys, context.temp_allocator)
			slice.sort(pressed)
			for key in pressed {
				action, is_text := keys[key].(json.String)
				if !is_text || !tui.bind(decoder, key, action) {
					fmt.sbprintfln(&b, "ui.json: \"%s\" cannot be set; see docs/interface.md", key)
				}
			}
		case:
			fmt.sbprintfln(&b, "ui.json: \"%s\" is no setting", name)
		}
	}
	return a, strings.trim_right(strings.to_string(b), "\n")
}

// Shows the themes, or takes one and remembers it.
theme_command :: proc(home, name: string) -> string {
	if name == "" {
		return fmt.tprintf("Theme: %s\n/theme NAME takes another one: %s", tui.theme_name(), strings.join(tui.theme_names(), ", ", context.temp_allocator))
	}
	if !tui.choose_theme(name) {
		return fmt.tprintf("There is no theme %s. There are: %s", name, strings.join(tui.theme_names(), ", ", context.temp_allocator))
	}
	settings, problem := read_appearance(home)
	if problem == "" {
		settings["theme"] = json.String(name)
		data, err := json.marshal(json.Value(settings), {pretty = true, use_spaces = true, spaces = 2, sort_maps_by_key = true}, context.temp_allocator)
		if err != nil {
			problem = "cannot write the settings"
		} else if store_err := userfile.store(appearance_path(home), data); store_err != nil {
			problem = os.error_string(store_err)
		}
	}
	return fmt.tprintf("Theme: %s, for this session only (%s)", name, problem) if problem != "" else fmt.tprintf("Theme: %s", name)
}

// Replaces {names} in the status line. An unknown one stays.
fill_status :: proc(template: string, values: []struct{name, text: string}) -> string {
	b := strings.builder_make(context.temp_allocator)
	rest := template
	outer: for rest != "" {
		for value in values {
			if len(rest) > len(value.name) + 1 && rest[0] == '{' && rest[len(value.name) + 1] == '}' && rest[1:][:len(value.name)] == value.name {
				strings.write_string(&b, value.text)
				rest = rest[len(value.name) + 2:]
				continue outer
			}
		}
		strings.write_byte(&b, rest[0])
		rest = rest[1:]
	}
	return strings.trim_space(strings.to_string(b))
}

// The branch of the repository in `folder`, or "".
git_branch :: proc(folder: string) -> string {
	path := fmt.tprintf("%s/.git", folder)
	if !os.is_directory(path) { // a worktree: a file that says where it is
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil || !strings.has_prefix(string(data), "gitdir: ") {
			return ""
		}
		path = strings.trim_space(string(data)[len("gitdir: "):])
		if !strings.has_prefix(path, "/") {
			path = fmt.tprintf("%s/%s", folder, path)
		}
	}
	data, err := os.read_entire_file(fmt.tprintf("%s/HEAD", path), context.temp_allocator)
	head := strings.trim_space(string(data))
	if err != nil || len(head) > 300 {
		return ""
	}
	if strings.has_prefix(head, "ref: refs/heads/") {
		return head[len("ref: refs/heads/"):]
	}
	return head[:min(len(head), 8)]
}
