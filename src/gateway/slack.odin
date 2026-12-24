package gateway

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"

import "../interrupt"
import "../textutil"
import "../web"

slack :: proc(c: ^Channel) {
	c.limit, c.run, c.send, c.typing = 3900, slack_run, slack_send, slack_typing
}

@(private)
slack_call :: proc(c: ^Channel, method, token, body: string) -> (answer: json.Object, problem: string) {
	headers := []string{fmt.tprintf("Authorization: Bearer %s", c.settings.values[token]), "Content-Type: application/json; charset=utf-8"}
	for try in 1 ..= 3 {
		reply := web.request("POST", fmt.tprintf("%s/%s", c.settings.values["url"], method), headers, body)
		if reply.status == 0 {
			return nil, reply.problem
		}
		if reply.status == 429 && try < 3 {
			pause(clamp(reply.retry_after, time.Second, time.Minute))
			continue
		}
		object, _ := textutil.parse_object(reply.body, context.temp_allocator)
		if fine, _ := object["ok"].(json.Boolean); fine {
			return object, ""
		}
		reason, _ := textutil.string_field(object, "error")
		return nil, reason if reason != "" else fmt.tprintf("status %d", reply.status)
	}
	return nil, "too many requests"
}

@(private)
slack_send :: proc(c: ^Channel, chat, text: string) -> (problem: string) {
	// Those three are the only characters with a meaning; <!channel> would call
	// everyone.
	safe, _ := strings.replace_all(text, "&", "&amp;", context.temp_allocator)
	safe, _ = strings.replace_all(safe, "<", "&lt;", context.temp_allocator)
	safe, _ = strings.replace_all(safe, ">", "&gt;", context.temp_allocator)
	Message :: struct {
		channel, text: string,
		unfurl_links:  bool,
	}
	data, _ := json.marshal(Message{chat, safe, false}, allocator = context.temp_allocator)
	_, problem = slack_call(c, "chat.postMessage", "token", string(data))
	return
}

// Bots cannot show that in Slack.
@(private)
slack_typing :: proc(c: ^Channel, chat: string) {}

@(private)
slack_run :: proc(c: ^Channel) {
	failures := 0
	for !interrupt.requested() {
		free_all(context.temp_allocator)
		started := time.tick_now()
		problem := slack_connection(c)
		if interrupt.requested() {
			return
		}
		if time.tick_since(started) > time.Minute {
			failures = 0
		}
		if failures == 0 && problem != "" {
			log("slack: %s; trying again", textutil.redact(problem, c.gateway.secrets, context.temp_allocator))
		}
		if problem != "" {
			failures += 1
			pause(time.Duration(min(1 << uint(min(failures, 6)), 60)) * time.Second)
		}
	}
}

@(private)
slack_connection :: proc(c: ^Channel) -> (problem: string) {
	answer: json.Object
	if c.me == "" {
		if answer, problem = slack_call(c, "auth.test", "token", "{}"); problem != "" {
			return
		}
		id, _ := textutil.string_field(answer, "user_id")
		name, _ := textutil.string_field(answer, "user")
		set(&c.me, id)
		log("slack: connected as %s", name)
	}
	if answer, problem = slack_call(c, "apps.connections.open", "app_token", "{}"); problem != "" {
		return
	}
	url, _ := textutil.string_field(answer, "url")
	socket: web.Socket
	if socket, problem = web.socket_open(url); problem != "" {
		return
	}
	defer web.socket_close(&socket)
	quiet := time.tick_now()
	for {
		free_all(context.temp_allocator)
		text, result := web.socket_receive(&socket, 5 * time.Second)
		switch result {
		case .Closed:
			return "the connection was closed"
		case .Nothing:
			// Slack sends a ping every few seconds, which curl answers unseen, so
			// silence says little. A new connection now and then is cheap.
			if interrupt.requested() || time.tick_since(quiet) > time.Hour {
				return ""
			}
			continue
		case .Message:
			quiet = time.tick_now()
		}
		envelope, ok := textutil.parse_object(text, context.temp_allocator)
		if !ok {
			continue
		}
		if id, has_id := textutil.string_field(envelope, "envelope_id"); has_id {
			data, _ := json.marshal(struct{envelope_id: string}{id}, allocator = context.temp_allocator)
			web.socket_send(&socket, string(data))
		}
		type, _ := textutil.string_field(envelope, "type")
		switch type {
		case "disconnect": // they say so before they do it
			return ""
		case "events_api":
			// Slack repeats what it thinks was lost. Often only the answer was late.
			payload, _ := envelope["payload"].(json.Object)
			if event_id, _ := textutil.string_field(payload, "event_id"); event_id != "" {
				if slice.contains(c.handled[:], event_id) {
					continue
				}
				set(&c.handled[c.next], event_id)
				c.next = (c.next + 1) % len(c.handled)
			}
			event, _ := payload["event"].(json.Object)
			slack_event(c, event)
		}
	}
}

@(private)
slack_event :: proc(c: ^Channel, event: json.Object) {
	type, _ := textutil.string_field(event, "type")
	kind, _ := textutil.string_field(event, "channel_type")
	user, _ := textutil.string_field(event, "user")
	if "bot_id" in event || "subtype" in event || user == "" || user == c.me {
		return
	}
	// In a channel only a mention; that is an event of its own.
	if type != "app_mention" && !(type == "message" && kind == "im") {
		return
	}
	chat, _ := textutil.string_field(event, "channel")
	text, _ := textutil.string_field(event, "text")
	text, _ = strings.remove_all(text, fmt.tprintf("<@%s>", c.me), context.temp_allocator)
	text = without_links(text)
	for pair in ([][2]string{{"&lt;", "<"}, {"&gt;", ">"}, {"&amp;", "&"}}) {
		text, _ = strings.replace_all(text, pair[0], pair[1], context.temp_allocator)
	}
	receive(c, chat, user, "someone", text)
}

// Slack writes a link as <https://x>, or <http://x.org|x.org> if the user typed
// only "x.org". Gives back what was typed.
@(private)
without_links :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	rest := text
	for {
		start := strings.index_byte(rest, '<')
		length := strings.index_byte(rest[max(start, 0):], '>')
		if start < 0 || length < 0 {
			break
		}
		url, _, label := strings.partition(rest[start + 1:start + length], "|")
		strings.write_string(&b, rest[:start])
		switch {
		case strings.has_prefix(url, "mailto:"):
			strings.write_string(&b, url[len("mailto:"):])
		case strings.has_prefix(url, "http://") || strings.has_prefix(url, "https://"):
			_, _, bare := strings.partition(url, "://")
			strings.write_string(&b, label if label != "" && strings.trim_right(bare, "/") == label else url)
		case: // a name of a person or a channel
			strings.write_string(&b, rest[start:start + length + 1])
		}
		rest = rest[start + length + 1:]
	}
	strings.write_string(&b, rest)
	return strings.to_string(b)
}
