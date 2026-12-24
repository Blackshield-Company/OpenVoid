package tui

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"

import "../textutil"

Block_Kind :: enum {
	Info,
	Warning,
	Error,
	User,
	Answer,
	Thought,
	Tool,
	Question,
	Banner, // has its own colors
}

// One part of the conversation. All text is cleaned before it gets here.
Block :: struct {
	kind:   Block_Kind,
	text:   strings.Builder,
	title:  string, // Tool: its name
	id:     string, // Tool: of the call
	detail: []Segment_Line, // Tool: what it is about to do
	result: string,
	state:  enum {
		Open,
		Done,
		Failed,
	},

	// The drawn rows, for the width and the setting they were made for.
	rows:    [dynamic]string,
	arena:   virtual.Arena,
	width:   int,
	details: bool,
	fresh:   bool,
}

Segment_Line :: struct {
	text:  string,
	style: Style,
}

// Rows of a result or a change that are shown without the details.
@(private)
BRIEF :: 6
@(private)
MAX_DETAILS :: 400

@(private)
block_destroy :: proc(b: ^Block) {
	strings.builder_destroy(&b.text)
	delete(b.title)
	delete(b.id)
	delete(b.result)
	for line in b.detail {
		delete(line.text)
	}
	delete(b.detail)
	virtual.arena_destroy(&b.arena)
	free(b)
}

// What a tool call is about, for its heading, and the change it makes.
describe_call :: proc(name, arguments: string, allocator := context.allocator) -> (subject: string, detail: []Segment_Line) {
	object, ok := textutil.parse_object(arguments, context.temp_allocator)
	lines := make([dynamic]Segment_Line, context.temp_allocator)
	if ok {
		for key in ([]string{"command", "url", "path", "pattern", "question", "name"}) {
			if text, found := textutil.string_field(object, key); found {
				subject = text
				break
			}
		}
		if name == "grep" || name == "glob" {
			if path, found := textutil.string_field(object, "path"); found {
				subject = fmt.tprintf("%s in %s", subject, path)
			}
		}
		add :: proc(lines: ^[dynamic]Segment_Line, object: json.Object, key, mark: string, style: Style) {
			text, _ := textutil.string_field(object, key)
			text = strings.trim_suffix(text, "\n")
			if text == "" {
				return
			}
			for line in strings.split_lines_iterator(&text) {
				append(lines, Segment_Line{fmt.tprintf("%s %s", mark, line), style})
			}
		}
		switch name {
		case "todo":
			tasks, _ := object["tasks"].(json.Array)
			for value in tasks {
				task, _ := value.(json.Object)
				task_text, _ := textutil.string_field(task, "text")
				status, _ := textutil.string_field(task, "status")
				mark, style := "[ ]", Style.Plain
				switch status {
				case "done":  mark, style = "[x]", .Added
				case "doing": mark, style = "[>]", .Bold
				}
				append(&lines, Segment_Line{fmt.tprintf("%s %s", mark, task_text), style})
			}
			subject = fmt.tprintf("%d tasks", len(tasks))
		case "edit_file":
			add(&lines, object, "old_text", "-", .Removed)
			add(&lines, object, "new_text", "+", .Added)
		case "write_file":
			add(&lines, object, "content", "+", .Added)
		}
	}
	if subject == "" && arguments != "{}" {
		subject = arguments
	}
	detail = make([]Segment_Line, len(lines), allocator)
	for line, i in lines {
		detail[i] = {clean(line.text, allocator), line.style}
	}
	return clean(subject, allocator), detail
}

// Makes text safe to draw: no control characters except line breaks.
clean :: proc(text: string, allocator := context.allocator) -> string {
	state: textutil.Strip_State
	safe := textutil.strip_controls(&state, text, context.temp_allocator)
	return expand_tabs(safe, allocator)
}

@(private)
expand_tabs :: proc(text: string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	for i in 0 ..< len(text) {
		switch text[i] {
		case '\t': strings.write_string(&b, "    ")
		case '\r', 0 ..< '\n', '\v' ..< ' ', 0x7f:
		case:      strings.write_byte(&b, text[i])
		}
	}
	return strings.to_string(b)
}

// The rows of a block, drawn again only when something changed.
@(private)
block_rows :: proc(b: ^Block, width: int, details, color: bool) -> []string {
	if b.fresh && b.width == width && b.details == details {
		return b.rows[:]
	}
	virtual.arena_free_all(&b.arena)
	allocator := virtual.arena_allocator(&b.arena)
	b.rows = make([dynamic]string, allocator)
	b.width, b.details, b.fresh = width, details, true
	text := strings.to_string(b.text)
	switch b.kind {
	case .Info:     plain(&b.rows, text, .Dim, "  ", width, color, allocator)
	case .Warning:  plain(&b.rows, text, .Warning, "! ", width, color, allocator)
	case .Error:    plain(&b.rows, text, .Error, "! ", width, color, allocator)
	case .Question: plain(&b.rows, text, .Warning, "? ", width, color, allocator)
	case .User:     plain(&b.rows, text, .User, "> ", width, color, allocator)
	case .Answer:   markdown(&b.rows, strings.trim(text, "\n"), width, color, allocator)
	case .Thought:  thought(b, text, width, details, color, allocator)
	case .Tool:     tool(b, text, width, details, color, allocator)
	case .Banner:
		rest := strings.trim_right(text, "\n")
		for line in strings.split_lines_iterator(&rest) {
			append(&b.rows, line)
		}
	}
	append(&b.rows, "")
	return b.rows[:]
}

@(private)
plain :: proc(rows: ^[dynamic]string, text: string, style: Style, mark: string, width: int, color: bool, allocator: runtime.Allocator) {
	first := mark
	rest := strings.trim_right(text, "\n")
	for line in strings.split_lines_iterator(&rest) {
		wrap(rows, {{line, style}}, width, {first, style}, {"  ", .Plain}, true, color, allocator)
		first = "  "
	}
}

@(private)
markdown :: proc(rows: ^[dynamic]string, text: string, width: int, color: bool, allocator: runtime.Allocator) {
	in_code := false
	language := ""
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		content := strings.trim_left(line, " ")
		indent := line[:len(line) - len(content)]
		if strings.has_prefix(content, "```") {
			in_code = !in_code
			language = strings.to_lower(strings.trim_space(strings.trim_left(content, "`")), context.temp_allocator)
			wrap(rows, {{line, .Dim}}, width, {}, {}, false, color, allocator)
			continue
		}
		if in_code {
			wrap(rows, code_styles(line, language), width, {}, {}, false, color, allocator)
			continue
		}
		if level := len(content) - len(strings.trim_left(content, "#")); level > 0 && level <= 6 && strings.has_prefix(content[level:], " ") {
			wrap(rows, {{content, .Heading}}, width, {}, {}, true, color, allocator)
			continue
		}
		// Rows of a list item line up behind its mark.
		hanging := indent
		for mark in ([]string{"- ", "* ", "+ "}) {
			if strings.has_prefix(content, mark) {
				hanging = strings.concatenate({indent, "  "}, context.temp_allocator)
			}
		}
		if len(hanging) > width / 2 {
			hanging = ""
		}
		wrap(rows, inline_styles(line, .Plain), width, {}, {hanging, .Plain}, true, color, allocator)
	}
}

// While the model thinks, its last lines; afterwards one line.
@(private)
thought :: proc(b: ^Block, text: string, width: int, details, color: bool, allocator: runtime.Allocator) {
	all := make([dynamic]string, context.temp_allocator)
	plain(&all, text, .Dim, "  ", width, color, allocator)
	if b.state != .Open && !details {
		heading := fmt.tprintf("  thought for %d line%s", len(all), "" if len(all) == 1 else "s")
		wrap(&b.rows, {{heading, .Dim}}, width, {}, {}, false, color, allocator)
		return
	}
	shown := all[:] if details else all[max(len(all) - 4, 0):]
	append(&b.rows, ..shown)
}

@(private)
tool :: proc(b: ^Block, subject: string, width: int, details, color: bool, allocator: runtime.Allocator) {
	mark := Segment{"* ", .Accent}
	#partial switch b.state {
	case .Done:   mark.style = .Added
	case .Failed: mark.style = .Error
	}
	limit := MAX_DETAILS if details || b.title == "todo" else BRIEF
	heading := strings.trim_space(subject)
	more := ""
	if at := strings.index_byte(heading, '\n'); at >= 0 && !details {
		heading, more = heading[:at], " ..."
	}
	first := true
	for line in strings.split_lines_iterator(&heading) {
		if first {
			wrap(&b.rows, {{b.title, .Bold}, {"  ", .Plain}, {line, .Plain}, {more, .Dim}}, width, mark, {"    ", .Plain}, true, color, allocator)
		} else {
			wrap(&b.rows, {{line, .Plain}}, width, {"    ", .Plain}, {"    ", .Plain}, false, color, allocator)
		}
		first = false
	}
	if first {
		wrap(&b.rows, {{b.title, .Bold}}, width, mark, {}, false, color, allocator)
	}

	for line, i in b.detail {
		if i == limit {
			wrap(&b.rows, {{fmt.tprintf("... %d more lines", len(b.detail) - i), .Dim}}, width, {"    ", .Plain}, {}, false, color, allocator)
			break
		}
		wrap(&b.rows, {line_segment(line)}, width, {"    ", .Plain}, {"      ", .Plain}, false, color, allocator)
	}
	// The change says more than "written". Errors always count.
	if b.state == .Open || len(b.detail) > 0 && b.state == .Done && !details {
		return
	}
	result := strings.trim_space(b.result)
	count := strings.count(result, "\n") + 1
	number := 0
	for line in strings.split_lines_iterator(&result) {
		if number == limit {
			wrap(&b.rows, {{fmt.tprintf("... %d more lines", count - number), .Dim}}, width, {"    ", .Plain}, {}, false, color, allocator)
			break
		}
		if details {
			wrap(&b.rows, {{line, .Dim}}, width, {"    ", .Plain}, {"    ", .Plain}, false, color, allocator)
		} else {
			wrap(&b.rows, {{fit(line, max(width - 4, 1)), .Dim}}, width, {"    ", .Plain}, {}, false, color, allocator)
		}
		number += 1
	}
}

@(private)
line_segment :: proc(line: Segment_Line) -> Segment {
	return {line.text, line.style}
}
