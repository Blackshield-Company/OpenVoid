package gateway

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

import "../interrupt"
import "../textutil"
import "../web"

matrix_channel :: proc(c: ^Channel) {
	c.limit, c.run, c.send, c.typing = 16_000, matrix_run, matrix_send, matrix_typing
}

@(private)
matrix_call :: proc(c: ^Channel, method, path: string, body := "", timeout := 30 * time.Second) -> (answer: json.Object, problem: string) {
	headers := []string{fmt.tprintf("Authorization: Bearer %s", c.settings.values["token"]), "Content-Type: application/json"}
	for try in 1 ..= 3 {
		reply := web.request(method, fmt.tprintf("%s/_matrix/client/v3%s", c.settings.values["url"], path), headers, body, timeout)
		if reply.status == 0 {
			return nil, reply.problem
		}
		object, _ := textutil.parse_object(reply.body, context.temp_allocator)
		if reply.status == 200 {
			return object, ""
		}
		if reply.status == 429 && try < 3 {
			pause(clamp(reply.retry_after, 2 * time.Second, time.Minute))
			continue
		}
		reason, _ := textutil.string_field(object, "error")
		return nil, fmt.tprintf("%d %s", reply.status, reason)
	}
	return nil, "too many requests"
}

@(private)
matrix_send :: proc(c: ^Channel, chat, text: string) -> (problem: string) {
	data, _ := json.marshal(struct{msgtype, body: string}{"m.text", text}, allocator = context.temp_allocator)
	_, problem = matrix_call(c, "PUT", fmt.tprintf("/rooms/%s/send/m.room.message/openvoid-%d", web.encode(chat), time.to_unix_nanoseconds(time.now())), string(data))
	return
}

@(private)
matrix_typing :: proc(c: ^Channel, chat: string) {
	matrix_call(c, "PUT", fmt.tprintf("/rooms/%s/typing/%s", web.encode(chat), web.encode(c.me)), `{"typing":true,"timeout":6000}`)
}

@(private)
matrix_run :: proc(c: ^Channel) {
	since := ""
	defer delete(since)
	failures := 0
	for !interrupt.requested() {
		free_all(context.temp_allocator)
		problem: string
		answer: json.Object
		if c.me == "" {
			if answer, problem = matrix_call(c, "GET", "/account/whoami"); problem == "" {
				id, _ := textutil.string_field(answer, "user_id")
				set(&c.me, id)
				log("matrix: connected as %s", id)
			}
		} else {
			// The first time only where things stand: what is old is not for now.
			FILTER :: `{"presence":{"types":[]},"account_data":{"types":[]},"room":{"state":{"types":["m.room.member"],"lazy_load_members":true},"ephemeral":{"types":[]},"account_data":{"types":[]},"timeline":{"types":["m.room.message"]}}}`
			path := fmt.tprintf("/sync?timeout=%d&filter=%s", 0 if since == "" else 30_000, web.encode(FILTER))
			if since != "" {
				path = fmt.tprintf("%s&since=%s", path, web.encode(since))
			}
			if answer, problem = matrix_call(c, "GET", path, timeout = 60 * time.Second); problem == "" {
				rooms, _ := answer["rooms"].(json.Object)
				matrix_invitations(c, rooms)
				if since != "" {
					matrix_messages(c, rooms)
				}
				next, _ := textutil.string_field(answer, "next_batch")
				set(&since, next)
			}
		}
		if problem == "" {
			failures = 0
			continue
		}
		if interrupt.requested() {
			return
		}
		if failures == 0 {
			log("matrix: %s; trying again", textutil.redact(problem, c.gateway.secrets, context.temp_allocator))
		}
		failures += 1
		pause(time.Duration(min(1 << uint(min(failures, 6)), 60)) * time.Second)
	}
}

// Enters the rooms that a user invites the bot to.
@(private)
matrix_invitations :: proc(c: ^Channel, rooms: json.Object) {
	invited, _ := rooms["invite"].(json.Object)
	for room, value in invited {
		invitation, _ := value.(json.Object)
		state, _ := invitation["invite_state"].(json.Object)
		events, _ := state["events"].(json.Array)
		for each in events {
			event, _ := each.(json.Object)
			type, _ := textutil.string_field(event, "type")
			whom, _ := textutil.string_field(event, "state_key")
			sender, _ := textutil.string_field(event, "sender")
			if type == "m.room.member" && whom == c.me && is_user(c, sender) {
				if _, problem := matrix_call(c, "POST", fmt.tprintf("/rooms/%s/join", web.encode(room)), "{}"); problem != "" {
					log("matrix: cannot enter a room: %s", problem)
				}
				break
			}
		}
	}
}

@(private)
matrix_messages :: proc(c: ^Channel, rooms: json.Object) {
	joined, _ := rooms["join"].(json.Object)
	for room, value in joined {
		object, _ := value.(json.Object)
		timeline, _ := object["timeline"].(json.Object)
		events, _ := timeline["events"].(json.Array)
		for each in events {
			event, _ := each.(json.Object)
			type, _ := textutil.string_field(event, "type")
			sender, _ := textutil.string_field(event, "sender")
			content, _ := event["content"].(json.Object)
			kind, _ := textutil.string_field(content, "msgtype")
			text, _ := textutil.string_field(content, "body")
			if type != "m.room.message" || kind != "m.text" || sender == c.me || "m.relates_to" in content && strings.has_prefix(text, "* ") {
				continue
			}
			receive(c, room, sender, sender, text)
		}
	}
}
