package gateway

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

import "../interrupt"
import "../textutil"
import "../web"

// Messages that waited longer than this were meant for another time.
@(private)
OLD_MESSAGE :: 10 * time.Minute

telegram :: proc(c: ^Channel) {
	c.limit, c.run, c.send, c.typing = 4096, telegram_run, telegram_send, telegram_typing
}

// Calls a method of the Bot API. `result` is what it returns.
@(private)
telegram_call :: proc(c: ^Channel, method: string, body: any, timeout := 30 * time.Second) -> (result: json.Value, problem: string) {
	data, err := json.marshal(body, allocator = context.temp_allocator)
	if err != nil {
		return nil, "cannot write the request"
	}
	url := fmt.tprintf("%s/bot%s/%s", c.settings.values["url"], c.settings.values["token"], method)
	for try in 1 ..= 3 {
		reply := web.request("POST", url, {"Content-Type: application/json"}, string(data), timeout)
		if reply.status == 0 {
			return nil, reply.problem
		}
		object, ok := textutil.parse_object(reply.body, context.temp_allocator)
		if fine, _ := object["ok"].(json.Boolean); ok && fine {
			return object["result"], ""
		}
		if reply.status == 429 && try < 3 {
			parameters, _ := object["parameters"].(json.Object)
			seconds := parameters["retry_after"].(json.Float) or_else 5
			pause(time.Duration(min(seconds, 60)) * time.Second)
			continue
		}
		description, _ := textutil.string_field(object, "description")
		return nil, fmt.tprintf("%d %s", reply.status, description)
	}
	return nil, "too many requests"
}

@(private)
telegram_send :: proc(c: ^Channel, chat, text: string) -> (problem: string) {
	Options :: struct {
		is_disabled: bool,
	}
	Message :: struct {
		chat_id, text:        string,
		link_preview_options: Options,
	}
	_, problem = telegram_call(c, "sendMessage", Message{chat, text, {true}})
	return
}

@(private)
telegram_typing :: proc(c: ^Channel, chat: string) {
	telegram_call(c, "sendChatAction", struct{chat_id, action: string}{chat, "typing"})
}

@(private)
telegram_run :: proc(c: ^Channel) {
	Update_Request :: struct {
		offset:          i64,
		timeout:         int,
		allowed_updates: []string,
	}
	offset: i64
	failures := 0
	for !interrupt.requested() {
		free_all(context.temp_allocator)
		problem: string
		updates: json.Value
		if c.me == "" {
			me: json.Value
			if me, problem = telegram_call(c, "getMe", struct{}{}); problem == "" {
				object, _ := me.(json.Object)
				id, _ := id_text(object["id"])
				name, _ := textutil.string_field(object, "username")
				c.me, c.my_name = strings.clone(id), strings.clone(name)
				log("telegram: connected as @%s", name)
				telegram_menu(c)
			}
		} else {
			updates, problem = telegram_call(c, "getUpdates", Update_Request{offset, 50, {"message"}}, 65 * time.Second)
		}
		if problem != "" {
			if interrupt.requested() {
				return
			}
			if failures == 0 {
				log("telegram: %s; trying again", textutil.redact(problem, c.gateway.secrets, context.temp_allocator))
			}
			failures += 1
			pause(time.Duration(min(1 << uint(min(failures, 6)), 60)) * time.Second)
			continue
		}
		failures = 0
		list, _ := updates.(json.Array)
		for each in list {
			update, _ := each.(json.Object)
			if id, ok := update["update_id"].(json.Float); ok {
				offset = max(offset, i64(id) + 1)
			}
			if message, ok := update["message"].(json.Object); ok {
				telegram_message(c, message)
			}
		}
	}
}

// The commands that the app offers after a "/".
@(private)
telegram_menu :: proc(c: ^Channel) {
	Command :: struct {
		command, description: string,
	}
	commands := []Command {
		{"new", "start a new conversation"}, {"stop", "stop what it is doing"}, {"folder", "work in another folder"},
		{"status", "model, context and protections"}, {"model", "show or change the model"}, {"undo", "take back the last file changes"},
		{"plan", "plan mode on or off"}, {"compact", "shorten the conversation"}, {"usage", "tokens used"}, {"help", "what I can do"},
	}
	telegram_call(c, "setMyCommands", struct{commands: []Command}{commands})
}

@(private)
telegram_message :: proc(c: ^Channel, message: json.Object) {
	from, _ := message["from"].(json.Object)
	chat, _ := message["chat"].(json.Object)
	user, has_user := id_text(from["id"])
	chat_id, has_chat := id_text(chat["id"])
	if !has_user || !has_chat {
		return
	}
	if sent, ok := message["date"].(json.Float); ok && time.since(time.unix(i64(sent), 0)) > OLD_MESSAGE {
		return
	}
	text, has_text := textutil.string_field(message, "text")
	if !has_text {
		text, _ = textutil.string_field(message, "caption")
	}
	mention := fmt.tprintf("@%s", c.my_name)
	if kind, _ := textutil.string_field(chat, "type"); kind != "private" {
		// In a group only what is meant for the bot.
		reply, _ := message["reply_to_message"].(json.Object)
		author, _ := reply["from"].(json.Object)
		replied, _ := id_text(author["id"])
		if !strings.contains(text, mention) && replied != c.me {
			return
		}
	}
	text, _ = strings.remove_all(text, mention, context.temp_allocator)

	name, _ := textutil.string_field(from, "username")
	pictures: []string
	if photos, ok := message["photo"].(json.Array); ok && len(photos) > 0 && is_user(c, user) {
		largest, _ := photos[len(photos) - 1].(json.Object)
		if id, has_id := textutil.string_field(largest, "file_id"); has_id {
			if picture, problem := telegram_picture(c, id); problem == "" {
				pictures = {picture}
			} else {
				say(c, chat_id, fmt.tprintf("I cannot get the picture: %s", problem))
			}
		}
	}
	receive(c, chat_id, user, name if name != "" else "someone", text, pictures)
}

@(private)
telegram_picture :: proc(c: ^Channel, id: string) -> (picture, problem: string) {
	result: json.Value
	if result, problem = telegram_call(c, "getFile", struct{file_id: string}{id}); problem != "" {
		return
	}
	file, _ := result.(json.Object)
	name, ok := textutil.string_field(file, "file_path")
	if !ok || !is_plain(name) {
		return "", "it has no address"
	}
	return download(fmt.tprintf("%s/file/bot%s/%s", c.settings.values["url"], c.settings.values["token"], name))
}

@(private)
is_user :: proc(c: ^Channel, user: string) -> bool {
	for each in c.settings.users {
		if each == user {
			return true
		}
	}
	return false
}

@(private)
download :: proc(url: string) -> (data, problem: string) {
	reply := web.request("GET", url)
	if reply.status != 200 {
		return "", reply.problem if reply.problem != "" else fmt.tprintf("status %d", reply.status)
	}
	return reply.body, ""
}
