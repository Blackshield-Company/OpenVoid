package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"

import "agent"
import "banner"
import "config"
import "interrupt"
import "permissions"
import "provider"
import "textutil"
import "tools"

// Answers go to stdout; everything else goes to stderr, so output can be piped.
UI :: struct {
	can_ask:  bool, // both the question and the answer go through a terminal
	color:    bool,
	mid_line: bool, // streamed text has not ended its line yet
	thinking: bool, // the open line is reasoning on stderr
	strip:    textutil.Strip_State, // of the streamed text
	output:   config.Output,
	tally:    [dynamic]Tally,
	pipe:     ^Pipe, // set for `stdio`: another program asks and answers
	screen:   ^Screen, // set while the full-screen interface runs: everything goes there
}

// What the servers counted for one model.
Tally :: struct {
	model:    string, // owned
	requests: int,
	usage:    provider.Usage,
}

ui_init :: proc(ui: ^UI) {
	ui.color = os.is_tty(os.stderr)
	ui.can_ask = os.is_tty(os.stdin) && ui.color
}

// Only for a person at a terminal: never in a pipe or a file.
ui_banner :: proc(ui: ^UI) {
	if !ui.can_ask || !os.is_tty(os.stdout) {
		return
	}
	size: struct {
		rows, columns, width, height: u16,
	}
	columns := 80
	if linux.ioctl(linux.Fd(os.fd(os.stdout)), linux.TIOCGWINSZ, uintptr(&size)) == 0 && size.columns > 0 {
		columns = int(size.columns)
	}
	colors := banner.choose_colors(
		os.get_env("NO_COLOR", context.temp_allocator),
		os.get_env("COLORTERM", context.temp_allocator),
		os.get_env("TERM", context.temp_allocator),
	)
	fmt.print(banner.render(columns, colors, context.temp_allocator))
}

ui_observer :: proc(ui: ^UI) -> agent.Observer {
	return {
		data        = ui,
		text        = ui_text,
		tool_call   = ui_tool_call,
		tool_result = ui_tool_result,
		usage       = ui_usage,
		warning     = ui_warning,
		notice      = ui_notice,
	}
}

// Reasoning is only shown on a terminal, dimmed.
ui_text :: proc(data: rawptr, kind: provider.Text_Kind, text: string) {
	ui := (^UI)(data)
	if ui.screen != nil {
		screen_push(ui.screen, {kind = .Stream, block = .Thought if kind == .Reasoning else .Answer, text = text})
		return
	}
	switch ui.output {
	case .Text:
	case .Json:
		return
	case .Stream_Json:
		emit({type = "thought" if kind == .Reasoning else "text", text = text})
		return
	}
	thinking := kind == .Reasoning
	if thinking && !ui.color {
		return
	}
	if thinking != ui.thinking {
		ui_end_line(ui)
	}
	ui.thinking = thinking

	safe := textutil.strip_controls(&ui.strip, text, context.temp_allocator)
	if safe == "" {
		return
	}
	if thinking {
		ui_dim(ui, safe)
	} else {
		fmt.print(safe)
	}
	ui.mid_line = !strings.has_suffix(safe, "\n")
}

ui_tool_call :: proc(data: rawptr, call: provider.Tool_Call) {
	ui := (^UI)(data)
	if ui.screen != nil {
		screen_push(ui.screen, {kind = .Tool, id = call.id, text = call.name, more = call.arguments})
		return
	}
	if ui.output == .Stream_Json {
		emit({type = "tool_call", id = call.id, name = call.name, arguments = call.arguments})
		return
	}
	ui_end_line(ui)
	ui_dim(ui, fmt.tprintf("[%s] %s\n", one_line(call.name), one_line(call.arguments)))
}

ui_tool_result :: proc(data: rawptr, id: string, result: tools.Result) {
	ui := (^UI)(data)
	if ui.screen != nil {
		screen_push(ui.screen, {kind = .Result, id = id, text = result.output, failed = result.failed})
		return
	}
	if ui.output == .Stream_Json {
		emit({type = "tool_result", id = id, text = result.output, failed = result.failed})
		return
	}
	if result.failed {
		state: textutil.Strip_State
		output := textutil.strip_controls(&state, result.output, context.temp_allocator)
		ui_dim(ui, fmt.tprintf("  failed: %s\n", one_line(output)))
	} else {
		ui_dim(ui, fmt.tprintf("  ok, %d bytes\n", len(result.output)))
	}
}

ui_usage :: proc(data: rawptr, usage: provider.Usage, model: string) {
	ui := (^UI)(data)
	ui_count(ui, usage, model)
	if ui.screen != nil {
		screen_status(ui.screen)
		return
	}
	if ui.output == .Stream_Json {
		emit_usage(usage)
		return
	}
	ui_end_line(ui)
	ui_dim(ui, fmt.tprintf(
		"[tokens] input %d (%d from cache, %d written to cache), output %d\n",
		usage.input, usage.cache_read, usage.cache_write, usage.output,
	))
}

@(private = "file")
ui_count :: proc(ui: ^UI, usage: provider.Usage, name: string) {
	entry: ^Tally
	for &each in ui.tally {
		if each.model == name {
			entry = &each
		}
	}
	if entry == nil {
		append(&ui.tally, Tally{model = strings.clone(name)})
		entry = &ui.tally[len(ui.tally) - 1]
	}
	entry.requests += 1
	entry.usage.input += usage.input
	entry.usage.cache_read += usage.cache_read
	entry.usage.cache_write += usage.cache_write
	entry.usage.output += usage.output
}

ui_notice :: proc(data: rawptr, message: string) {
	ui := (^UI)(data)
	if ui.screen != nil {
		screen_push(ui.screen, {kind = .Text, block = .Info, text = message})
		return
	}
	if ui.output == .Stream_Json {
		emit({type = "notice", text = message})
		return
	}
	ui_end_line(ui)
	ui_dim(ui, fmt.tprintf("[%s]\n", textutil.printable_line(message, context.temp_allocator)))
}

ui_warning :: proc(data: rawptr, message: string) {
	ui := (^UI)(data)
	if ui.screen != nil {
		screen_push(ui.screen, {kind = .Text, block = .Warning, text = message})
		return
	}
	if ui.output == .Stream_Json {
		emit({type = "warning", text = message})
		return
	}
	ui_end_line(ui)
	fmt.eprintfln("openvoid: warning: %s", textutil.printable(message, context.temp_allocator))
}

ui_error :: proc(ui: ^UI, message: string) {
	if ui.screen != nil {
		screen_push(ui.screen, {kind = .Text, block = .Error, text = message})
		return
	}
	if ui.pipe != nil {
		emit({type = "error", text = message})
		return
	}
	ui_end_line(ui)
	fmt.eprintfln("openvoid: %s", textutil.printable(message, context.temp_allocator))
}

ui_end_line :: proc(ui: ^UI) {
	if ui.mid_line {
		if ui.thinking {
			fmt.eprintln()
		} else {
			fmt.println()
		}
	}
	ui.mid_line = false
	ui.strip = .Text
}

ui_ask :: proc(data: rawptr, question, offer: string) -> permissions.Answer {
	ui := (^UI)(data)
	if ui.screen != nil {
		// Visible codes instead of control characters, as below.
		return screen_ask(ui.screen, textutil.printable(question, context.temp_allocator), offer)
	}
	if ui.pipe != nil {
		return pipe_permission(ui.pipe, textutil.printable(question, context.temp_allocator), offer)
	}
	ui_end_line(ui)
	fmt.eprintln(textutil.printable(question, context.temp_allocator))
	if offer != "" {
		fmt.eprintf("(a: %s)\n[y/N/a] ", offer)
	} else {
		fmt.eprint("[y/N] ")
	}
	// Drop anything typed or pasted before the question appeared.
	posix.tcflush(posix.STDIN_FILENO, .TCIFLUSH)
	answer, ok := read_line(context.temp_allocator)
	if !ok {
		fmt.eprintln()
	}
	return permissions.read_answer(answer, offer) if ok && !interrupt.requested() else .No
}

// Asks a question with options, for the tool `ask_user`.
ui_choose :: proc(data: rawptr, question: string, options: []string) -> (answer: string, ok: bool) {
	ui := (^UI)(data)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, question)
	for option, i in options {
		fmt.sbprintf(&b, "\n%d: %s", i + 1, option)
	}
	text := textutil.printable(strings.to_string(b), context.temp_allocator)
	if ui.screen != nil {
		answer, ok = screen_choose(ui.screen, text)
	} else if ui.pipe != nil {
		answer, ok = pipe_ask(ui.pipe, textutil.printable(question, context.temp_allocator) if len(options) > 0 else text, "", open = true, options = options)
	} else {
		ui_end_line(ui)
		fmt.eprintf("%s\n%s> ", text, "number or text" if len(options) > 0 else "")
		posix.tcflush(posix.STDIN_FILENO, .TCIFLUSH)
		answer, ok = read_line(context.temp_allocator)
	}
	if !ok || answer == "" || interrupt.requested() {
		return "", false
	}
	if number, is_number := strconv.parse_int(answer, 10); is_number && number >= 1 && number <= len(options) {
		answer = options[number - 1]
	}
	return answer, true
}

@(private = "file")
ui_dim :: proc(ui: ^UI, text: string) {
	if ui.color {
		fmt.eprintf("\x1b[2m%s\x1b[0m", text)
	} else {
		fmt.eprint(text)
	}
}

// Short single-line form of text for status lines.
@(private = "file")
one_line :: proc(text: string) -> string {
	LIMIT :: 200
	safe := textutil.printable(text, context.temp_allocator)
	flat, _ := strings.replace_all(strings.trim_space(safe), "\n", " ", context.temp_allocator)
	if strings.rune_count(flat) <= LIMIT {
		return flat
	}
	return strings.concatenate({strings.cut(flat, 0, LIMIT), "..."}, context.temp_allocator)
}

// Reads one line from stdin without surrounding space. Unbuffered, so nothing
// typed ahead is kept as the answer to a later permission question.
read_line :: proc(allocator := context.allocator) -> (line: string, ok: bool) {
	b := strings.builder_make(allocator)
	for {
		c: [1]byte
		count, err := os.read(os.stdin, c[:])
		if err != nil || count == 0 {
			// The last line of piped input may have no newline.
			if interrupt.requested() || strings.builder_len(b) == 0 {
				return "", false
			}
			break
		}
		if c[0] == '\n' {
			break
		}
		strings.write_byte(&b, c[0])
	}
	return strings.trim_space(strings.to_string(b)), true
}
