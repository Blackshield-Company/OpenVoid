package tui

import "core:fmt"
import "core:strings"

import "../textutil"

// What the screen shows.
View :: struct {
	blocks:   [dynamic]^Block,
	editor:   Editor,
	answer:   Editor, // to a question
	asking:   bool,
	open_question: bool, // any text is an answer
	offer:    bool, // "always" is a possible answer
	color:    bool,
	details:  bool,
	scroll:   int, // rows between the end of the conversation and the lower edge
	status:   string, // left end of the status line
	hint:     string, // right end
	queued:   int,
	total:    int, // rows of the conversation in the last frame
	page:     int, // rows of the conversation on the screen
	open:     ^Block, // where streamed text goes
	strip:    textutil.Strip_State,
	first:    int, // the row of the conversation at the top, below 0 if it is short
	selection: Selection,
	menu:     [dynamic]Menu_Item,
	menu_at:  int,
	menu_title: string, // literal: the prompt while something is searched, or ""
}

Frame :: struct {
	rows:           []string,
	cursor_row:     int, // from 0
	cursor_column:  int,
}

view_destroy :: proc(v: ^View) {
	for block in v.blocks {
		block_destroy(block)
	}
	delete(v.blocks)
	clear_menu(v)
	delete(v.menu)
	editor_destroy(&v.editor)
	editor_destroy(&v.answer)
	delete(v.status)
	delete(v.hint)
	v^ = {}
}

// Adds a finished block. The text is cleaned here.
add_text :: proc(v: ^View, kind: Block_Kind, text: string) {
	finish_open(v)
	add_block(v, kind, clean(text, context.temp_allocator)).state = .Done
}

// Only for the banner of OpenVoid itself.
add_banner :: proc(v: ^View, text: string) {
	add_block(v, .Banner, text).state = .Done
}

// Adds streamed text to the open block of this kind, or starts one.
stream_text :: proc(v: ^View, kind: Block_Kind, text: string) {
	if v.open != nil && v.open.kind != kind {
		finish_open(v)
	}
	safe := expand_tabs(textutil.strip_controls(&v.strip, text, context.temp_allocator), context.temp_allocator)
	if v.open == nil {
		if strings.trim_space(safe) == "" {
			return
		}
		v.open = add_block(v, kind, "")
	}
	strings.write_string(&v.open.text, safe)
	touch(v, v.open)
}

add_tool :: proc(v: ^View, name, arguments: string, id := "") {
	finish_open(v)
	subject, detail := describe_call(name, arguments)
	block := add_block(v, .Tool, subject)
	delete(subject)
	block.title = clean(name)
	block.id = strings.clone(id)
	block.detail = detail
}

// The result belongs to the latest tool that has none and the same id.
end_tool :: proc(v: ^View, result: string, failed: bool, id := "") {
	#reverse for block in v.blocks {
		if block.kind == .Tool && block.state == .Open && block.id == id {
			block.result = clean(result)
			block.state = .Failed if failed else .Done
			touch(v, block)
			return
		}
	}
}

remove_question :: proc(v: ^View) {
	if last := len(v.blocks) - 1; last >= 0 && v.blocks[last].kind == .Question {
		block_destroy(pop(&v.blocks))
	}
}

finish_open :: proc(v: ^View) {
	if v.open != nil {
		v.open.state = .Done
		touch(v, v.open)
	}
	v.open = nil
	v.strip = {}
}

// A tool that was interrupted never gets a result.
finish_tools :: proc(v: ^View) {
	finish_open(v)
	for block in v.blocks {
		if block.kind == .Tool && block.state == .Open {
			block.state = .Failed
			touch(v, block)
		}
	}
}

clear_blocks :: proc(v: ^View) {
	for block in v.blocks {
		block_destroy(block)
	}
	clear(&v.blocks)
	v.open, v.scroll, v.total = nil, 0, 0
	clear_selection(v)
}

set_status :: proc(v: ^View, status, hint: string) {
	delete(v.status)
	delete(v.hint)
	v.status, v.hint = strings.clone(status), strings.clone(hint)
}

// Positive: up, to older text.
scroll_by :: proc(v: ^View, rows: int) {
	v.scroll = clamp(v.scroll + rows, 0, max(v.total - v.page, 0))
}

@(private)
add_block :: proc(v: ^View, kind: Block_Kind, text: string) -> ^Block {
	block := new(Block)
	block.kind = kind
	strings.write_string(&block.text, text)
	append(&v.blocks, block)
	return block
}

// The rows of the block will change. Who has scrolled up keeps their place,
// because `render` works from the top then.
@(private)
touch :: proc(_: ^View, block: ^Block) {
	block.fresh = false
}

// Draws everything into rows of at most `columns` columns. In the temp
// allocator.
render :: proc(v: ^View, rows, columns: int) -> (frame: Frame) {
	// The last column stays free: some terminals wrap there.
	width := max(columns - 1, 4)
	out := make([dynamic]string, context.temp_allocator)

	editor := &v.answer if v.asking else &v.editor
	prompt := v.menu_title if v.menu_title != "" else "> "
	if v.asking {
		prompt = "allow? [y/N/a] " if v.offer else "allow? [y/N] "
		if v.open_question {
			prompt = "answer: "
		}
	}
	input, cursor_row, cursor_column := editor_rows(editor, prompt, width, max(rows / 3, 1), v.color)

	menu: []string
	if !v.asking {
		menu = menu_rows(v, width, rows - len(input) - 3)
	}
	v.page = max(rows - len(input) - len(menu) - 1, 0)
	total := 0
	for block in v.blocks {
		total += len(block_rows(block, width, v.details, v.color))
	}
	if v.scroll > 0 {
		v.scroll += total - v.total // new text must not move what is read
	}
	v.total = total
	v.scroll = clamp(v.scroll, 0, max(total - v.page, 0))

	last := total - v.scroll
	first := last - v.page
	v.first = first
	for _ in first ..< min(0, last) {
		append(&out, "")
	}
	at := 0
	for block in v.blocks {
		block_lines := block.rows[:]
		from, to := max(first - at, 0), min(last - at, len(block_lines))
		if from < to {
			append(&out, ..block_lines[from:to])
		}
		at += len(block_lines)
	}
	for len(out) < v.page {
		inject_at(&out, 0, "")
	}
	if v.selection.active {
		from, to := selection_ends(v)
		for &row, i in out {
			if number := first + i; number >= from.row && number <= to.row {
				row = highlight(row, from.column if number == from.row else 0, to.column if number == to.row else max(int))
			}
		}
	}
	append(&out, status_row(v, width))
	frame.cursor_row = len(out) + cursor_row
	frame.cursor_column = cursor_column
	append(&out, ..input)
	append(&out, ..menu)
	frame.rows = out[max(len(out) - rows, 0):]
	frame.cursor_row = clamp(frame.cursor_row - max(len(out) - rows, 0), 0, max(rows - 1, 0))
	return
}

@(private)
status_row :: proc(v: ^View, width: int) -> string {
	hint := v.hint
	if v.scroll > 0 {
		hint = fmt.tprintf("%d rows below", v.scroll)
	} else if v.queued > 0 {
		hint = fmt.tprintf("%d queued", v.queued)
	}
	left := fit(v.status, max(width - 2, 0))
	right := hint if text_width(left) + text_width(hint) + 5 <= width else ""
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, code(.Accent, v.color))
	strings.write_string(&b, "\u2500 ")
	strings.write_string(&b, left)
	fill := width - 2 - text_width(left)
	if right != "" {
		fill -= text_width(right) + 1
	}
	if fill > 0 {
		strings.write_byte(&b, ' ')
		for _ in 1 ..< fill {
			strings.write_string(&b, "\u2500")
		}
	}
	if right != "" {
		strings.write_byte(&b, ' ')
		strings.write_string(&b, right)
	}
	if code(.Accent, v.color) != "" {
		strings.write_string(&b, "\x1b[0m")
	}
	return strings.to_string(b)
}

// The input with its cursor. A long one scrolls inside `limit` rows.
@(private)
editor_rows :: proc(e: ^Editor, prompt: string, width, limit: int, color: bool) -> (rows: []string, cursor_row, cursor_column: int) {
	all := make([dynamic]string, context.temp_allocator)
	indent := len(prompt) if len(prompt) < width / 2 else 0
	prefix := prompt[:indent]
	room := max(width - indent, 2)
	text := editor_text(e)
	at := 0
	for {
		end := strings.index_byte(text[at:], '\n')
		line := text[at:] if end < 0 else text[at:][:end]
		// Pieces that fit. The cursor may also stand behind the last one.
		piece := 0
		for {
			part := fit(line[piece:], room)
			if part == "" && piece < len(line) {
				part = line[piece:] // cannot happen with room for two columns
			}
			start := at + piece
			is_last := piece + len(part) >= len(line)
			if e.cursor >= start && (e.cursor < start + len(part) || is_last && e.cursor <= start + len(part)) {
				cursor_row = len(all)
				cursor_column = indent + text_width(text[start:e.cursor])
			}
			append(&all, strings.concatenate({code(.User, color) if len(all) == 0 else "", prefix, "\x1b[0m" if len(all) == 0 && code(.User, color) != "" else "", part}, context.temp_allocator))
			prefix = strings.repeat(" ", indent, context.temp_allocator)
			piece += len(part)
			if is_last {
				break
			}
		}
		if end < 0 {
			break
		}
		at += end + 1
	}
	from := clamp(cursor_row - limit + 1, 0, max(len(all) - limit, 0))
	return all[from:min(from + limit, len(all))], cursor_row - from, cursor_column
}
