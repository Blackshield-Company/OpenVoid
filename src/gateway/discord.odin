package gateway

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

import "../interrupt"
import "../textutil"
import "../web"

discord :: proc(c: ^Channel) {
	c.limit, c.run, c.send, c.typing = 2000, discord_run, discord_send, discord_typing
}

// Calls the HTTP API.
@(private)
discord_call :: proc(c: ^Channel, method, path: string, body := "") -> (answer: json.Object, problem: string) {
	headers := []string {
		fmt.tprintf("Authorization: Bot %s", c.settings.values["token"]),
		"Content-Type: application/json",
		"User-Agent: DiscordBot (openvoid, 1)", // the form they ask for
	}
	for try in 1 ..= 3 {
		reply := web.request(method, fmt.tprintf("%s%s", c.settings.values["url"], path), headers, body)
		if reply.status == 0 {
			return nil, reply.problem
		}
		object, _ := textutil.parse_object(reply.body, context.temp_allocator)
		if reply.status >= 200 && reply.status < 300 {
			return object, ""
		}
		if reply.status == 429 && try < 3 {
			seconds := object["retry_after"].(json.Float) or_else 2
			pause(time.Duration(min(seconds, 60) * f64(time.Second)) + 100 * time.Millisecond)
			continue
		}
		description, _ := textutil.string_field(object, "message")
		return nil, fmt.tprintf("%d %s", reply.status, description)
	}
	return nil, "too many requests"
}

@(private)
discord_send :: proc(c: ^Channel, chat, text: string) -> (problem: string) {
	Mentions :: struct {
		parse: []string,
	}
	Message :: struct {
		content:          string,
		allowed_mentions: Mentions, // none: a model cannot call everyone
	}
	data, _ := json.marshal(Message{content = text, allowed_mentions = {[]string{}}}, allocator = context.temp_allocator)
	_, problem = discord_call(c, "POST", fmt.tprintf("/channels/%s/messages", chat), string(data))
	return
}

@(private)
discord_typing :: proc(c: ^Channel, chat: string) {
	discord_call(c, "POST", fmt.tprintf("/channels/%s/typing", chat))
}

@(private)
discord_run :: proc(c: ^Channel) {
	failures := 0
	for !interrupt.requested() {
		free_all(context.temp_allocator)
		started := time.tick_now()
		problem, final := discord_connection(c)
		if interrupt.requested() {
			return
		}
		if final {
			log("discord: %s; giving up", problem)
			return
		}
		if time.tick_since(started) > time.Minute {
			failures = 0
		}
		if failures == 0 && problem != "" {
			log("discord: %s; trying again", textutil.redact(problem, c.gateway.secrets, context.temp_allocator))
		}
		failures += 1
		pause(time.Duration(min(1 << uint(min(failures, 6)), 60)) * time.Second)
	}
}

// One connection to the gateway of Discord, until it ends. `final`: another one
// would not work either.
@(private)
discord_connection :: proc(c: ^Channel) -> (problem: string, final: bool) {
	GUILD_MESSAGES  :: 1 << 9
	DIRECT_MESSAGES :: 1 << 12

	address := c.address
	if address == "" {
		answer: json.Object
		if answer, problem = discord_call(c, "GET", "/gateway/bot"); problem != "" {
			return problem, strings.has_prefix(problem, "401")
		}
		address, _ = textutil.string_field(answer, "url")
	}
	socket, open_problem := web.socket_open(fmt.tprintf("%s/?v=10&encoding=json", strings.trim_right(address, "/")))
	if open_problem != "" {
		set(&c.address, "")
		return open_problem, false
	}
	defer web.socket_close(&socket)

	beat: time.Duration // 0: not told yet
	last_beat: time.Tick
	answered := true
	resuming := false // and nothing says yet that it worked
	opened := time.tick_now()
	for {
		free_all(context.temp_allocator)
		if beat == 0 && time.tick_since(opened) > 30 * time.Second {
			return "the server says nothing", false
		}
		if beat != 0 && time.tick_since(last_beat) >= beat {
			if !answered {
				return "the connection is dead", false
			}
			discord_beat(c, &socket)
			last_beat, answered = time.tick_now(), false
		}
		wait := beat - time.tick_since(last_beat) if beat != 0 else 5 * time.Second
		text, result := web.socket_receive(&socket, max(wait, time.Millisecond))
		switch result {
		case .Closed:
			// The reason is in a close code that curl does not give out, so a wrong
			// token shows in the next request. It may also refuse to resume, for ever.
			if resuming {
				set(&c.resume, "")
				set(&c.address, "")
			}
			return "the connection was closed", false
		case .Nothing:
			if interrupt.requested() {
				return
			}
			continue
		case .Message:
		}
		event, ok := textutil.parse_object(text, context.temp_allocator)
		if !ok {
			continue
		}
		if number, has := event["s"].(json.Float); has {
			c.sequence = i64(number)
		}
		data, _ := event["d"].(json.Object)
		switch int(event["op"].(json.Float) or_else -1) {
		case 0:
			resuming = false
			type, _ := textutil.string_field(event, "t")
			switch type {
			case "READY":
				user, _ := data["user"].(json.Object)
				id, _ := textutil.string_field(user, "id")
				name, _ := textutil.string_field(user, "username")
				session, _ := textutil.string_field(data, "session_id")
				resume_url, _ := textutil.string_field(data, "resume_gateway_url")
				set(&c.me, id)
				set(&c.resume, session)
				set(&c.address, resume_url)
				log("discord: connected as %s", name)
			case "MESSAGE_CREATE":
				discord_message(c, data)
			}
		case 1:
			discord_beat(c, &socket)
		case 7:
			return "", false // connect again and resume
		case 9:
			if again, _ := event["d"].(json.Boolean); !again {
				set(&c.resume, "")
				set(&c.address, "")
			}
			return "", false
		case 10:
			beat = time.Duration(data["heartbeat_interval"].(json.Float) or_else 41250) * time.Millisecond
			last_beat = time.tick_now()
			token := c.settings.values["token"]
			if c.resume != "" {
				resuming = true
				discord_say(&socket, 6, struct{token, session_id: string, seq: i64}{token, c.resume, c.sequence})
			} else {
				Properties :: struct {
					os, browser, device: string,
				}
				Identify :: struct {
					token:      string,
					intents:    int,
					properties: Properties,
				}
				discord_say(&socket, 2, Identify{token, GUILD_MESSAGES | DIRECT_MESSAGES, {"linux", "openvoid", "openvoid"}})
			}
		case 11:
			answered = true
		}
	}
}

@(private)
discord_say :: proc(socket: ^web.Socket, op: int, data: any) {
	inner, _ := json.marshal(data, allocator = context.temp_allocator)
	web.socket_send(socket, fmt.tprintf(`{{"op":%d,"d":%s}`, op, string(inner)))
}

@(private)
discord_beat :: proc(c: ^Channel, socket: ^web.Socket) {
	web.socket_send(socket, fmt.tprintf(`{{"op":1,"d":%s}`, fmt.tprint(c.sequence) if c.sequence > 0 else "null"))
}

@(private)
discord_message :: proc(c: ^Channel, message: json.Object) {
	author, _ := message["author"].(json.Object)
	user, _ := textutil.string_field(author, "id")
	name, _ := textutil.string_field(author, "username")
	if user == c.me || bool(author["bot"].(json.Boolean) or_else false) {
		return
	}
	chat, _ := textutil.string_field(message, "channel_id")
	text, _ := textutil.string_field(message, "content")
	if "guild_id" in message {
		// On a server only what is meant for the bot. Without that, Discord leaves
		// the text empty anyway.
		mentioned := false
		mentions, _ := message["mentions"].(json.Array)
		for each in mentions {
			person, _ := each.(json.Object)
			id, _ := textutil.string_field(person, "id")
			mentioned ||= id == c.me
		}
		if !mentioned {
			return
		}
	}
	for mark in ([]string{fmt.tprintf("<@%s>", c.me), fmt.tprintf("<@!%s>", c.me)}) {
		text, _ = strings.remove_all(text, mark, context.temp_allocator)
	}

	pictures := make([dynamic]string, context.temp_allocator)
	if is_user(c, user) {
		attachments, _ := message["attachments"].(json.Array)
		for each in attachments {
			file, _ := each.(json.Object)
			type, _ := textutil.string_field(file, "content_type")
			url, _ := textutil.string_field(file, "url")
			if !strings.has_prefix(type, "image/") || !is_plain(url) || len(pictures) == 4 {
				continue
			}
			if picture, problem := download(url); problem == "" {
				append(&pictures, picture)
			} else {
				say(c, chat, fmt.tprintf("I cannot get the picture: %s", problem))
			}
		}
	}
	receive(c, chat, user, name, text, pictures[:])
}
