package gateway

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import "../textutil"

// Prompts that a chat gets at a time, as if the user had written them then.

MAX_JOBS     :: 20
MIN_INTERVAL :: 10 * 60 // seconds
MAX_INTERVAL :: 30 * 24 * 60 * 60
MAX_DELAY    :: 60 * 60 // later than that, a time is missed

EVERY_HELP :: `/every 8:30 TEXT sends me a prompt every day at that time
/every mon,thu 8:30 TEXT  on some days; also weekdays
/every 2h TEXT  again and again; at least 10m
/at 18:00 TEXT  once
/every lists them, /every stop NUMBER ends one`

// When a prompt is due. Times are those of this computer.
Plan :: struct {
	interval:     i64, // seconds; 0: at a time of the day
	hour, minute: int,
	days:         [7]bool, // from Sunday
}

@(private)
Job :: struct {
	user:  string, // who asked for it
	times: string, // as it was written
	text:  string,
	next:  i64,    // Unix time
	once:  bool,
}

// "2h", "8:30" or "mon,thu 8:30" at the start of a line. `rest` is the prompt.
parse_plan :: proc(line: string) -> (plan: Plan, when_text, rest: string, ok: bool) {
	word, _, after := strings.partition(line, " ")
	after = strings.trim_space(after)
	if unit := word[len(word) - 1] if word != "" else 0; unit == 'm' || unit == 'h' || unit == 'd' {
		if number, is_number := strconv.parse_u64_of_base(word[:len(word) - 1], 10); is_number {
			seconds: u64 = 60 if unit == 'm' else 3600 if unit == 'h' else 86400
			if number > MAX_INTERVAL || number * seconds < MIN_INTERVAL || number * seconds > MAX_INTERVAL {
				return
			}
			return {interval = i64(number * seconds)}, word, after, after != ""
		}
	}
	when_text = word
	if !strings.contains(word, ":") {
		names := [7]string{"sun", "mon", "tue", "wed", "thu", "fri", "sat"}
		for name in strings.split(strings.to_lower(word, context.temp_allocator), ",", context.temp_allocator) {
			known := name == "weekdays"
			for each, i in names {
				if name == each || name == "weekdays" && i >= 1 && i <= 5 {
					plan.days[i], known = true, true
				}
			}
			if !known {
				return
			}
		}
		days := word
		word, _, after = strings.partition(after, " ")
		after = strings.trim_space(after)
		when_text = fmt.tprintf("%s %s", days, word)
	} else {
		plan.days = true
	}
	hour, colon, minute := strings.partition(word, ":")
	if colon == "" || len(hour) < 1 || len(hour) > 2 || len(minute) != 2 {
		return
	}
	hours, minutes: u64
	hours = strconv.parse_u64_of_base(hour, 10) or_return
	minutes = strconv.parse_u64_of_base(minute, 10) or_return
	if hours > 23 || minutes > 59 {
		return
	}
	plan.hour, plan.minute = int(hours), int(minutes)
	return plan, when_text, after, after != ""
}

// The first time after `now`.
next_time :: proc(plan: Plan, now: i64) -> i64 {
	if plan.interval > 0 {
		return now + plan.interval
	}
	for ahead in 0 ..= 8 { // the clock may be changed in between
		start := posix.time_t(now)
		day: posix.tm
		posix.localtime_r(&start, &day)
		day.tm_mday += i32(ahead)
		day.tm_hour, day.tm_min, day.tm_sec, day.tm_isdst = i32(plan.hour), i32(plan.minute), 0, -1
		at := i64(posix.mktime(&day))
		if at > now && plan.days[day.tm_wday] {
			return at
		}
	}
	return now + 86400
}

@(private)
now_seconds :: proc() -> i64 {
	return time.to_unix_seconds(time.now())
}

// `/every` and `/at`, under the mutex.
@(private)
schedule_command :: proc(g: ^Gateway, chat: ^Chat, user, command, argument: string) -> string {
	first, _, rest := strings.partition(argument, " ")
	if argument == "" || argument == "list" {
		if len(chat.jobs) == 0 {
			return fmt.tprintf("Nothing is planned in this chat.\n%s", EVERY_HELP)
		}
		b := strings.builder_make(context.temp_allocator)
		for job, i in chat.jobs {
			fmt.sbprintfln(&b, "%d. %s %s: %s (next: %s)", i + 1, "at" if job.once else "every", job.times, brief(job.text), clock(job.next))
		}
		return strings.to_string(b)
	}
	if first == "stop" {
		number, ok := strconv.parse_int(strings.trim_space(rest), 10)
		if !ok || number < 1 || number > len(chat.jobs) {
			return "/every stop NUMBER ends one; /every shows the numbers."
		}
		said := fmt.tprintf("Ended: %s", brief(chat.jobs[number - 1].text))
		drop_job(chat, number - 1)
		save_state(g)
		return said
	}
	plan, when_text, text, ok := parse_plan(argument)
	if !ok || command == "/at" && plan.interval > 0 {
		return EVERY_HELP
	}
	text = with_slash(g, text)
	name, _, _ := strings.partition(text, " ")
	switch name {
	case "/start", "/help", "/new", "/clear", "/exit", "/quit", "/stop", "/folder", "/every", "/at":
		return fmt.tprintf("%s cannot be planned.", name)
	}
	if len(chat.jobs) >= MAX_JOBS {
		return fmt.tprintf("There are %d already; /every stop NUMBER ends one.", MAX_JOBS)
	}
	job := Job{
		user = strings.clone(user), times = strings.clone(when_text), text = strings.clone(text),
		next = next_time(plan, now_seconds()), once = command == "/at",
	}
	append(&chat.jobs, job)
	save_state(g)
	return fmt.tprintf("I will. The first time is %s, if the gateway runs then.", clock(job.next))
}

@(private)
drop_job :: proc(chat: ^Chat, index: int) {
	job := chat.jobs[index]
	delete(job.user)
	delete(job.times)
	delete(job.text)
	ordered_remove(&chat.jobs, index)
}

@(private)
brief :: proc(text: string) -> string {
	short := textutil.cut_text(text, 100)
	return fmt.tprintf("%s...", short) if len(short) < len(text) else short
}

// "Mon 2026-12-28 08:30"
@(private)
clock :: proc(at: i64) -> string {
	start := posix.time_t(at)
	t: posix.tm
	posix.localtime_r(&start, &t)
	names := [7]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
	return fmt.tprintf("%s %04d-%02d-%02d %02d:%02d", names[t.tm_wday], t.tm_year + 1900, t.tm_mon + 1, t.tm_mday, t.tm_hour, t.tm_min)
}

@(private)
Announcement :: struct {
	chat: ^Chat,
	text: string,
}

// Starts what is due. A chat that waits for an answer gets it later, because it
// would count as the answer.
@(private)
run_jobs :: proc(g: ^Gateway) {
	said := make([dynamic]Announcement, context.temp_allocator)
	now := now_seconds()
	{
		sync.guard(&g.mutex)
		changed := false
		for _, chat in g.chats {
			if chat.channel == nil {
				continue // it is no longer set up
			}
			for i := 0; i < len(chat.jobs); i += 1 {
				job := &chat.jobs[i]
				if job.next > now || chat.asking {
					continue
				}
				text := strings.clone(job.text, context.temp_allocator)
				late, user := now - job.next, strings.clone(job.user, context.temp_allocator)
				plan, _, _, ok := parse_plan(fmt.tprintf("%s x", job.times))
				once := job.once || !ok
				missed := late > MAX_DELAY
				if once {
					drop_job(chat, i)
					i -= 1
				} else {
					job.next = next_time(plan, now)
				}
				changed = true
				if !may_use(chat.channel, user) || plan.interval > 0 && chat.waiting > 0 {
					continue
				}
				if missed {
					if once {
						append(&said, Announcement{chat, fmt.tprintf("I was not running when this was due: %s", brief(text))})
					}
					continue
				}
				problem := prompt_child(g, chat, {type = "prompt", text = text})
				append(&said, Announcement{chat, problem if problem != "" else fmt.tprintf("Now: %s", brief(text))})
			}
		}
		if changed {
			save_state(g)
		}
	}
	for each in said {
		say(each.chat.channel, each.chat.id, each.text)
	}
}
