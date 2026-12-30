package gateway

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../client"
import "../interrupt"
import "../textutil"
import "../userfile"

Gateway :: struct {
	config:   Config,
	home:     string,
	program:  string, // openvoid itself
	commands: []string, // of `openvoid stdio`, with their "/"
	options:  []string, // for every chat, before those of the settings
	mutex:    sync.Mutex, // for `chats` and what they contain, and `refused`
	chats:    map[string]^Chat, // never removed
	refused:  map[string]bool,
	secrets:  []string,
}

// One service. The procedures are called by several threads.
Channel :: struct {
	gateway:  ^Gateway,
	settings: Settings,
	limit:    int, // of a message, in UTF-16 units
	run:      proc(c: ^Channel), // receives until Ctrl-C
	send:     proc(c: ^Channel, chat, text: string) -> (problem: string),
	typing:   proc(c: ^Channel, chat: string),
	me:       string, // id of the bot
	my_name:  string,
	resume:   string, // of the connection, for Discord
	address:  string,
	sequence: i64,
	handled:  [64]string, // ids of the last events, for Slack
	next:     int, // place in `handled`
}

Chat :: struct {
	key:      string, // "telegram:123"
	id:       string,
	channel:  ^Channel,
	child:    ^Child, // nil: none runs
	session:  string, // to go on with, or ""
	folder:   string, // the name of one of `folders`, or ""
	waiting:  int, // prompts without a result
	asking:   bool, // the next message is an answer
	open:     bool, // any text is
	used:     time.Tick,
	jobs:     [dynamic]Job, // see schedule.odin
}

// It belongs to its thread, except that its input is written and closed by
// others under the mutex of the gateway.
Child :: struct {
	using client: client.Client,
	chat:    ^Chat,
	started: bool, // it said so
}

@(private)
IDLE_TIME   :: 15 * time.Minute
@(private)
TYPING_TIME :: 4 * time.Second

HELP :: `Write what you want done. While I work, further messages wait for their turn.
/new  start a new conversation
/stop  stop what I am doing
/folder  the folders; /folder NAME works in another one, in a new conversation
/every 8:30 TEXT  a prompt every day; /every alone says more
/status, /model, /effort, /plan, /edits, /auto, /undo, /compact, /usage, /rewind, /resume, /notes, /skills and /jobs work as in the terminal
!command runs a command yourself
Where the app keeps commands with / for itself, write a dot instead, such as .new`

log :: proc(format: string, args: ..any) {
	line := textutil.printable_line(fmt.tprintf(format, ..args), context.temp_allocator)
	fmt.eprintfln("openvoid: %s", line)
}

// Runs until Ctrl-C or SIGTERM.
serve :: proc(g: ^Gateway) {
	client.ignore_broken_pipes()
	load_state(g)
	channels := make([]Channel, len(g.config.channels))
	threads := make([]^thread.Thread, len(channels))
	for settings, i in g.config.channels {
		channels[i] = {gateway = g, settings = settings}
		switch settings.name {
		case "telegram": telegram(&channels[i])
		case "discord":  discord(&channels[i])
		case "slack":    slack(&channels[i])
		case "matrix":   matrix_channel(&channels[i])
		}
		if len(settings.users) == 0 {
			log("%s: \"users\" is empty, so nobody is answered; write to the bot to see your id here", settings.name)
		}
		for _, chat in g.chats { // no thread runs yet that writes them
			if strings.has_prefix(chat.key, fmt.tprintf("%s:", settings.name)) {
				chat.channel = &channels[i]
			}
		}
	}
	for &channel, i in channels {
		threads[i] = thread.create_and_start_with_data(&channel, proc(data: rawptr) {
			c := (^Channel)(data)
			c.run(c)
		})
	}

	last := time.tick_now()
	for !interrupt.requested() {
		time.sleep(200 * time.Millisecond)
		free_all(context.temp_allocator)
		if time.tick_since(last) < TYPING_TIME {
			continue
		}
		last = time.tick_now()
		run_jobs(g)
		busy := make([dynamic]^Chat, context.temp_allocator)
		{
			sync.guard(&g.mutex)
			for _, chat in g.chats {
				if chat.child == nil {
					continue
				}
				if chat.waiting > 0 && !chat.asking {
					append(&busy, chat)
				} else if chat.waiting == 0 && time.tick_since(chat.used) > IDLE_TIME {
					end_child(chat) // the next message resumes the session
				}
			}
		}
		for chat in busy {
			chat.channel.typing(chat.channel, chat.id)
		}
	}
	{
		sync.guard(&g.mutex)
		for _, chat in g.chats {
			end_child(chat)
		}
	}
	for each in threads {
		thread.join(each)
		thread.destroy(each)
	}
}

@(private)
may_use :: proc(c: ^Channel, user: string) -> bool {
	for each in c.settings.users {
		if each == user {
			return true
		}
	}
	return false
}

// A message for the bot. `pictures` are the contents of files.
receive :: proc(c: ^Channel, chat_id, user, user_name, words: string, pictures: []string = {}) {
	g := c.gateway
	if !may_use(c, user) {
		sync.guard(&g.mutex)
		key := fmt.tprintf("%s:%s", c.settings.name, user)
		if len(g.refused) < 1000 && !g.refused[key] {
			g.refused[strings.clone(key)] = true
			log("%s: ignored a message of %s; the user id is %s", c.settings.name, user_name, user)
		}
		return
	}
	text := strings.trim_space(words)
	text = with_slash(g, text)
	answer, works := handle(c, chat_id, user, text, pictures)
	if answer != "" {
		say(c, chat_id, answer)
	} else if works {
		c.typing(c, chat_id)
	}
}

// ".status" to "/status", for apps that keep "/" for themselves.
@(private)
with_slash :: proc(g: ^Gateway, text: string) -> string {
	if strings.has_prefix(text, ".") {
		word, _, _ := strings.partition(text[1:], " ")
		for command in g.commands {
			if command[1:] == word {
				return strings.concatenate({"/", text[1:]}, context.temp_allocator)
			}
		}
	}
	return text
}

// What to say at once, or "". `works`: OpenVoid got something to do.
@(private)
handle :: proc(c: ^Channel, chat_id, user, text: string, pictures: []string) -> (answer: string, works: bool) {
	g := c.gateway
	sync.guard(&g.mutex)
	key := fmt.tprintf("%s:%s", c.settings.name, chat_id)
	chat := g.chats[key]
	if chat == nil {
		chat = new(Chat)
		chat.key, chat.id = strings.clone(key), strings.clone(chat_id)
		g.chats[chat.key] = chat
	}
	chat.channel, chat.used = c, time.tick_now()

	command, _, argument := strings.partition(text, " ")
	argument = strings.trim_space(argument)
	switch command {
	case "/start", "/help":
		return HELP, false
	case "/new", "/clear", "/exit", "/quit":
		end_child(chat)
		set(&chat.session, "")
		save_state(g)
		return "A new conversation starts with your next message.", false
	case "/stop":
		if chat.waiting == 0 {
			return "I am not doing anything.", false
		}
		chat.asking = false
		write_child(chat, {type = "stop"})
		return "", false
	case "/folder":
		return folder_command(g, chat, argument), false
	case "/every", "/at":
		return schedule_command(g, chat, user, command, argument), false
	}
	if chat.asking {
		reply := text
		if !chat.open {
			switch strings.to_lower(text, context.temp_allocator) {
			case "y", "yes", "ok":  reply = "y"
			case "a", "always":     reply = "a"
			case "n", "no":         reply = "n"
			case:
				return "Answer yes or no first, or /stop.", false
			}
		}
		if reply == "" {
			return "", false
		}
		chat.asking = false
		write_child(chat, {type = "answer", text = reply})
		return "", true
	}

	encoded := make([]string, len(pictures), context.temp_allocator)
	for picture, i in pictures {
		encoded[i], _ = base64.encode(transmute([]byte)picture, allocator = context.temp_allocator)
	}
	if text == "" && len(pictures) == 0 {
		return "", false
	}
	answer = prompt_child(g, chat, {type = "prompt", text = text, images = encoded})
	return answer, answer == ""
}

@(private)
prompt_child :: proc(g: ^Gateway, chat: ^Chat, line: client.Line) -> (problem: string) {
	chat.used = time.tick_now()
	if chat.child == nil {
		if problem = start_child(g, chat); problem != "" {
			return
		}
	}
	chat.waiting += 1
	if !write_child(chat, line) {
		return "OpenVoid does not answer. /new starts again."
	}
	return ""
}

@(private)
folder_command :: proc(g: ^Gateway, chat: ^Chat, name: string) -> string {
	if name == "" {
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "This chat works in %s", g.config.folders[chat.folder] or_else g.config.folder)
		for each, path in g.config.folders {
			fmt.sbprintf(&b, "\n/folder %s  %s", each, path)
		}
		if len(g.config.folders) > 0 {
			strings.write_string(&b, "\n/folder home goes back to the first one")
		}
		return strings.to_string(b)
	}
	if name not_in g.config.folders && name != "home" {
		return "There is no folder with that name; /folder lists them."
	}
	end_child(chat)
	set(&chat.session, "")
	set(&chat.folder, name if name in g.config.folders else "")
	save_state(g)
	return fmt.tprintf("A new conversation starts in %s", g.config.folders[name] or_else g.config.folder)
}

@(private)
set :: proc(text: ^string, value: string) {
	delete(text^)
	text^ = strings.clone(value)
}

@(private)
start_child :: proc(g: ^Gateway, chat: ^Chat) -> (problem: string) {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, g.program)
	append(&command, ..g.options)
	append(&command, "--trust", "--full-access" if g.config.full_access else "--no-full-access")
	append(&command, "--no-auto") // whatever config.json says for the terminal; "options" can hold --auto
	append(&command, ..g.config.options)
	if chat.session != "" {
		append(&command, "--resume", chat.session)
	}
	append(&command, "stdio")

	started, err := client.start(command[:], g.config.folders[chat.folder] or_else g.config.folder)
	if err != nil {
		log("cannot start %s: %s", g.program, os.error_string(err))
		return "OpenVoid cannot start."
	}
	child := new(Child)
	child^ = {client = started, chat = chat}
	chat.child, chat.waiting, chat.asking = child, 0, false
	thread.create_and_start_with_data(child, read_child, self_cleanup = true)
	return ""
}

// The process ends when its input does. Whatever it still says is ignored.
@(private)
end_child :: proc(chat: ^Chat) {
	if chat.child != nil {
		client.finish(chat.child)
		chat.child = nil
	}
	chat.waiting, chat.asking = 0, false
}

@(private)
write_child :: proc(chat: ^Chat, line: client.Line) -> bool {
	return client.send(chat.child, line)
}

@(private)
read_child :: proc(data: rawptr) {
	child := (^Child)(data)
	client.listen(child, child, hear)

	chat := child.chat
	ended_early := false
	{
		sync.guard(&chat.channel.gateway.mutex)
		if chat.child == child { // nobody asked it to end
			client.finish(child)
			chat.child = nil
			ended_early = chat.waiting > 0
			chat.waiting, chat.asking = 0, false
			if !child.started {
				set(&chat.session, "") // that may be the reason
			}
		}
	}
	if ended_early {
		say(chat.channel, chat.id, "OpenVoid ended unexpectedly; the log of the gateway may say why. Your next message starts it again.")
	}
	free(child)
}

// One line of the process.
@(private)
hear :: proc(data: rawptr, object: json.Object) {
	child := (^Child)(data)
	chat := child.chat
	g := chat.channel.gateway
	type, _ := textutil.string_field(object, "type")
	text, _ := textutil.string_field(object, "text")
	message := ""
	{
		sync.guard(&g.mutex)
		if chat.child != child {
			return
		}
		switch type {
		case "start", "session":
			child.started = true
			id, _ := textutil.string_field(object, "session")
			set(&chat.session, id)
			save_state(g)
		case "info", "warning":
			message = text
		case "error":
			message = fmt.tprintf("Problem: %s", text)
		case "draft":
			message = fmt.tprintf("The prompt was:\n%s", text)
		case "question":
			always, _ := textutil.string_field(object, "always")
			chat.open = bool(object["open"].(json.Boolean) or_else false)
			chat.asking = true
			message = text
			options, _ := object["options"].(json.Array)
			for option, i in options {
				message = fmt.tprintf("%s\n%d: %s", message, i + 1, option.(json.String) or_else "")
			}
			if !chat.open {
				message = fmt.tprintf("%s\n\nAnswer yes or no%s", text, fmt.tprintf(", or always: %s", always) if always != "" else ".")
			}
		case "tool_result":
			chat.asking = false
		case "result":
			chat.asking, chat.waiting, chat.used = false, max(chat.waiting - 1, 0), time.tick_now()
			message = text
			if failed, _ := textutil.string_field(object, "error"); failed == "interrupted" {
				message = "Stopped." if chat.waiting == 0 else "" // each prompt that waited says so
			} else if failed != "" {
				message = fmt.tprintf("That did not work: %s", failed)
			}
		}
	}
	if strings.trim_space(message) != "" {
		say(chat.channel, chat.id, message)
	}
}

// Sends a text in as many messages as it takes.
say :: proc(c: ^Channel, chat, text: string) {
	rest := textutil.redact(text, c.gateway.secrets, context.temp_allocator)
	state: textutil.Strip_State
	rest = strings.trim_space(textutil.strip_controls(&state, rest, context.temp_allocator))
	for rest != "" {
		part: string
		part, rest = split(rest, c.limit)
		if problem := c.send(c, chat, part); problem != "" {
			if interrupt.requested() {
				return
			}
			log("%s: cannot send: %s", c.settings.name, textutil.redact(problem, c.gateway.secrets, context.temp_allocator))
			return
		}
	}
}

// The part of a text that fits, preferably whole paragraphs, lines or words. A
// code block that is cut is closed and opened again.
split :: proc(text: string, limit: int) -> (part, rest: string) {
	room := limit - 8 // for the marks of a code block
	units, end := 0, len(text)
	for r, at in text {
		units += 2 if r >= 0x10000 else 1
		if units > room {
			end = at
			break
		}
	}
	if end == len(text) {
		return text, ""
	}
	cut := end
	for mark in ([]string{"\n\n", "\n", " "}) {
		if at := strings.last_index(text[:end], mark); at > end / 2 {
			cut = at
			break
		}
	}
	part, rest = text[:cut], strings.trim_left(text[cut:], "\n" if text[cut] == '\n' else " ")
	if strings.count(part, "```") % 2 == 1 {
		part = strings.concatenate({part, "\n```"}, context.temp_allocator)
		rest = strings.concatenate({"```\n", rest}, context.temp_allocator)
	}
	return
}

// Pauses, but not after Ctrl-C.
@(private)
pause :: proc(duration: time.Duration) {
	start := time.tick_now()
	for time.tick_since(start) < duration && !interrupt.requested() {
		time.sleep(min(duration, 100 * time.Millisecond))
	}
}

@(private)
Remembered :: struct {
	session, folder: string,
	jobs:            []Job `json:"jobs,omitempty"`,
}

@(private)
state_path :: proc(g: ^Gateway) -> string {
	return fmt.tprintf("%s/.local/share/openvoid/gateway.json", g.home)
}

@(private)
load_state :: proc(g: ^Gateway) {
	data, err := os.read_entire_file(state_path(g), context.temp_allocator)
	remembered: map[string]Remembered
	if err != nil || json.unmarshal(data, &remembered, allocator = context.temp_allocator) != nil {
		return
	}
	for key, each in remembered {
		_, _, id := strings.partition(key, ":")
		chat := new(Chat)
		chat^ = {key = strings.clone(key), id = strings.clone(id), session = strings.clone(each.session), folder = strings.clone(each.folder)}
		for job in each.jobs {
			append(&chat.jobs, Job{strings.clone(job.user), strings.clone(job.times), strings.clone(job.text), job.next, job.once})
		}
		g.chats[chat.key] = chat
	}
}

@(private)
save_state :: proc(g: ^Gateway) {
	remembered := make(map[string]Remembered, context.temp_allocator)
	for key, chat in g.chats {
		remembered[key] = {chat.session, chat.folder, chat.jobs[:]}
	}
	data, err := json.marshal(remembered, {sort_maps_by_key = true}, context.temp_allocator)
	if err != nil || userfile.store(state_path(g), data) != nil {
		log("cannot remember the sessions of the chats")
	}
}
