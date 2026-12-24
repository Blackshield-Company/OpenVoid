// Puts chats of Telegram, Discord, Slack and Matrix in touch with OpenVoid. Each
// chat has its own `openvoid stdio` process, so a chat has what a session has.
package gateway

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

import "../textutil"
import "../userfile"

// ~/.config/openvoid/gateway.json. In one allocator that lives long enough.
Config :: struct {
	folder:      string, // where a chat starts
	folders:     map[string]string, // others, by the name for /folder
	options:     []string, // for openvoid, such as --accept-edits
	full_access: bool,
	channels:    []Settings,
}

Settings :: struct {
	name:    string, // one of CHANNELS
	users:   []string, // who may use it, by the id of the service
	values:  map[string]string, // tokens and addresses
}

// A setting of a channel.
Field :: struct {
	name, about: string,
	secret:      bool,
	preset:      string, // "" if it must be given
}

Description :: struct {
	name:   string,
	fields: []Field,
	help:   string,
}

@(rodata)
CHANNELS := [?]Description {
	{"telegram", {
		{"token", "Bot token", true, ""},
		{"url", "", false, "https://api.telegram.org"},
	}, "Talk to @BotFather in Telegram, send /newbot, and copy the token it gives you.\nYour user id is a number; @userinfobot tells you. Or leave it empty, write to your\nbot, and the gateway shows the id it refused."},
	{"discord", {
		{"token", "Bot token", true, ""},
		{"url", "", false, "https://discord.com/api/v10"},
	}, "Create an application on https://discord.com/developers/applications, open \"Bot\" and\ncopy its token. Under \"OAuth2\" make an invitation with the scope \"bot\" and the rights\nto view channels, send messages and read their history. Your user id: turn on\ndeveloper mode in Discord, then right-click your name, \"Copy User ID\"."},
	{"slack", {
		{"app_token", "App-level token (xapp-)", true, ""},
		{"token", "Bot token (xoxb-)", true, ""},
		{"url", "", false, "https://slack.com/api"},
	}, "Create an app on https://api.slack.com/apps. Turn on Socket Mode, which gives the\napp-level token (scope connections:write). Bot scopes: chat:write, im:history,\napp_mentions:read. Events: message.im and app_mention. Allow messages in the app's\nhome tab and install it. Your member id is in your profile, under the three dots."},
	{"matrix", {
		{"url", "Address of the server, such as https://matrix.org", false, ""},
		{"token", "Access token of the bot's account", true, ""},
	}, "Make an account for the bot and sign in to it. Its access token is in the settings\nof Element, under \"Help & About\". Your user id looks like @you:matrix.org. Rooms with\nencryption do not work."},
}

path :: proc(home: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/.config/openvoid/gateway.json", home, allocator = allocator)
}

describe :: proc(name: string) -> (description: Description, ok: bool) {
	for each in CHANNELS {
		if each.name == name {
			return each, true
		}
	}
	return
}

// Reads the file. A mistake stops the gateway, because it could let in the
// wrong people. `problem` never has a value of the file in it.
load :: proc(home: string, allocator := context.allocator) -> (config: Config, problem: string) {
	name := path(home)
	info, stat_err := os.stat(name, context.temp_allocator)
	if stat_err != nil {
		return {}, "nothing is set up; run 'openvoid gateway add telegram' (or discord, slack, matrix)"
	}
	if info.mode & os.perm(0o077) != {} {
		return {}, fmt.tprintf("%s is accessible to other users; run: chmod 600 %s", name, name)
	}
	data, err := os.read_entire_file(name, allocator)
	object, ok := textutil.parse_object(string(data), allocator)
	if err != nil || !ok {
		return {}, fmt.tprintf("%s is not a JSON object", name)
	}
	config.folders = make(map[string]string, allocator)
	channels := make([dynamic]Settings, allocator)
	for key, value in object {
		switch key {
		case "folder":
			config.folder, ok = expand(home, value, allocator)
			if !ok {
				return {}, `gateway.json: "folder" is no folder`
			}
		case "folders":
			list := value.(json.Object) or_else nil
			for each, folder in list {
				config.folders[each], ok = expand(home, folder, allocator)
				if !ok {
					return {}, fmt.tprintf("gateway.json: \"folders\": %q is no folder", each)
				}
			}
		case "options":
			config.options, ok = texts(value, allocator)
			if !ok {
				return {}, `gateway.json: "options" is a list of texts`
			}
		case "full_access":
			config.full_access, ok = value.(json.Boolean)
			if !ok {
				return {}, `gateway.json: "full_access" is true or false`
			}
		case:
			description, known := describe(key)
			fields, is_object := value.(json.Object)
			if !known || !is_object {
				return {}, fmt.tprintf("gateway.json: %q is no setting", key)
			}
			settings := Settings{name = description.name, values = make(map[string]string, allocator)}
			settings.users, ok = texts(fields["users"], allocator)
			if !ok {
				return {}, fmt.tprintf("gateway.json: %q needs \"users\", a list of user ids", key)
			}
			for field in description.fields {
				text, given := fields[field.name].(json.String)
				text = strings.trim_right(text, "/") if field.name == "url" else text
				if !given {
					text = field.preset
				}
				if text == "" || !is_plain(text) {
					return {}, fmt.tprintf("gateway.json: %q needs a good %q", key, field.name)
				}
				settings.values[field.name] = text
			}
			for given in fields {
				if given not_in settings.values && given != "users" {
					return {}, fmt.tprintf("gateway.json: %q has no setting %q", key, given)
				}
			}
			append(&channels, settings)
		}
	}
	if config.folder == "" {
		return {}, `gateway.json needs "folder", where the chats work`
	}
	config.channels = channels[:]
	if len(channels) == 0 {
		return {}, "no channel is set up; run 'openvoid gateway add telegram' (or discord, slack, matrix)"
	}
	return
}

// Adds a channel to the file, or replaces it.
store :: proc(home, folder: string, settings: Settings) -> (problem: string) {
	object := make(json.Object, context.temp_allocator)
	if data, err := os.read_entire_file(path(home), context.temp_allocator); err == nil {
		ok: bool
		if object, ok = textutil.parse_object(string(data), context.temp_allocator); !ok {
			return fmt.tprintf("%s is not a JSON object", path(home))
		}
	}
	if "folder" not_in object {
		object["folder"] = json.String(folder)
	}
	fields := make(json.Object, context.temp_allocator)
	for name, value in settings.values {
		fields[name] = json.String(value)
	}
	users := make(json.Array, context.temp_allocator)
	for user in settings.users {
		append(&users, json.String(user))
	}
	fields["users"] = users
	object[settings.name] = fields
	data, err := json.marshal(json.Value(object), {pretty = true, use_spaces = true, spaces = 2, sort_maps_by_key = true}, context.temp_allocator)
	if err != nil {
		return "cannot write the settings"
	}
	if store_err := userfile.store(path(home), data); store_err != nil {
		return os.error_string(store_err)
	}
	return ""
}

// Ids may be numbers too. A token becomes a header or a part of an address.
@(private)
texts :: proc(value: json.Value, allocator := context.allocator) -> (list: []string, ok: bool) {
	array := value.(json.Array) or_return
	list = make([]string, len(array), allocator)
	for each, i in array {
		list[i] = id_text(each, allocator) or_return
		if list[i] == "" {
			return nil, false
		}
	}
	return list, true
}

@(private)
id_text :: proc(value: json.Value, allocator := context.temp_allocator) -> (text: string, ok: bool) {
	#partial switch each in value {
	case json.String:  return each, true
	case json.Integer: return fmt.aprintf("%d", each, allocator = allocator), true
	case json.Float:   return fmt.aprintf("%d", i64(each), allocator = allocator), true // up to 2^53
	}
	return
}

@(private)
is_plain :: proc(text: string) -> bool {
	for i in 0 ..< len(text) {
		if text[i] <= 0x20 || text[i] >= 0x7f {
			return false
		}
	}
	return true
}

@(private)
expand :: proc(home: string, value: json.Value, allocator := context.allocator) -> (folder: string, ok: bool) {
	text := value.(json.String) or_return
	if text == "~" || strings.has_prefix(text, "~/") {
		text = strings.concatenate({home, text[1:]}, allocator)
	}
	return text, strings.has_prefix(text, "/") && os.is_directory(text)
}
