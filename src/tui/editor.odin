package tui

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// The input line, which may have several lines, and its history.
Editor :: struct {
	text:    [dynamic]byte,
	cursor:  int, // byte offset, always between two graphemes
	history: [dynamic]string,
	at:      int,    // entry of the history that is shown; len(history): none
	draft:   string, // what was there before going into the history
}

editor_destroy :: proc(e: ^Editor) {
	delete(e.text)
	for entry in e.history {
		delete(entry)
	}
	delete(e.history)
	delete(e.draft)
	e^ = {}
}

editor_text :: proc(e: ^Editor) -> string {
	return string(e.text[:])
}

editor_set :: proc(e: ^Editor, text: string) {
	clear(&e.text)
	append(&e.text, text)
	e.cursor = len(e.text)
}

// Remembers a prompt, but not the same one twice in a row.
editor_remember :: proc(e: ^Editor, text: string) {
	if text != "" && (len(e.history) == 0 || e.history[len(e.history) - 1] != text) {
		append(&e.history, strings.clone(text))
	}
	e.at = len(e.history)
}

editor_insert :: proc(e: ^Editor, text: string) {
	inject_at(&e.text, e.cursor, text)
	e.cursor += len(text)
}

// Pasted text may hold anything. Keeps line breaks and turns tabs into spaces.
editor_paste :: proc(e: ^Editor, text: string) {
	b := strings.builder_make(context.temp_allocator)
	unix, _ := strings.replace_all(text, "\r\n", "\n", context.temp_allocator)
	for r in strings.to_valid_utf8(unix, "", context.temp_allocator) {
		switch {
		case r == '\n', r == '\r': strings.write_byte(&b, '\n')
		case r == '\t':            strings.write_string(&b, "    ")
		case r < 0x20, r >= 0x7f && r < 0xa0:
		case:                      strings.write_rune(&b, r)
		}
	}
	editor_insert(e, strings.to_string(b))
}

// Handles the keys for editing. Returns false for all others, and for Up and
// Down when there is nowhere to go.
editor_key :: proc(e: ^Editor, key: Key) -> bool {
	#partial switch key.kind {
	case .Text:            editor_insert(e, key.text)
	case .Paste:           editor_paste(e, key.text)
	case .Newline:         editor_insert(e, "\n")
	case .Left:            e.cursor = previous(e, e.cursor)
	case .Right:           e.cursor = following(e, e.cursor)
	case .Word_Left:       e.cursor = word_left(e)
	case .Word_Right:      e.cursor = word_right(e)
	case .Home:            e.cursor = line_start(e, e.cursor)
	case .End:             e.cursor = line_end(e, e.cursor)
	case .Backspace:       cut(e, previous(e, e.cursor), e.cursor)
	case .Delete:          cut(e, e.cursor, following(e, e.cursor))
	case .Delete_Word:     cut(e, word_left(e), e.cursor)
	case .Delete_To_Start: cut(e, line_start(e, e.cursor), e.cursor)
	case .Delete_To_End:   cut(e, e.cursor, line_end(e, e.cursor))
	case .Up:              return move_up(e)
	case .Down:            return move_down(e)
	case:                  return false
	}
	return true
}

@(private)
cut :: proc(e: ^Editor, from, to: int) {
	if to > from {
		remove_range(&e.text, from, to)
	}
	e.cursor = from
}

@(private)
previous :: proc(e: ^Editor, from: int) -> int {
	start := line_start(e, from)
	if start == from {
		return max(from - 1, 0) // the line break
	}
	last := start
	it := utf8.decode_grapheme_iterator_make(string(e.text[start:from]))
	for _, grapheme in utf8.decode_grapheme_iterate(&it) {
		last = start + grapheme.byte_index
	}
	return last
}

@(private)
following :: proc(e: ^Editor, from: int) -> int {
	end := line_end(e, from)
	if end == from {
		return min(from + 1, len(e.text))
	}
	it := utf8.decode_grapheme_iterator_make(string(e.text[from:end]))
	text, _, _ := utf8.decode_grapheme_iterate(&it)
	return from + max(len(text), 1)
}

@(private)
is_word :: proc(e: ^Editor, at: int) -> bool {
	r, _ := utf8.decode_rune(e.text[at:])
	return r == '_' || unicode.is_letter(r) || unicode.is_digit(r)
}

@(private)
word_left :: proc(e: ^Editor) -> int {
	at := e.cursor
	for at > 0 && !is_word(e, previous(e, at)) {
		at = previous(e, at)
	}
	for at > 0 && is_word(e, previous(e, at)) {
		at = previous(e, at)
	}
	return at
}

@(private)
word_right :: proc(e: ^Editor) -> int {
	at := e.cursor
	for at < len(e.text) && !is_word(e, at) {
		at = following(e, at)
	}
	for at < len(e.text) && is_word(e, at) {
		at = following(e, at)
	}
	return at
}

@(private)
line_start :: proc(e: ^Editor, at: int) -> int {
	return strings.last_index_byte(string(e.text[:at]), '\n') + 1
}

@(private)
line_end :: proc(e: ^Editor, at: int) -> int {
	end := strings.index_byte(string(e.text[at:]), '\n')
	return len(e.text) if end < 0 else at + end
}

// To the line above, or to the entry before in the history.
@(private)
move_up :: proc(e: ^Editor) -> bool {
	start := line_start(e, e.cursor)
	if start > 0 {
		above := line_start(e, start - 1)
		e.cursor = at_column(e, above, start - 1, column(e, start, e.cursor))
		return true
	}
	if e.at == 0 || len(e.history) == 0 {
		return false
	}
	if e.at >= len(e.history) {
		delete(e.draft)
		e.draft = strings.clone(editor_text(e))
		e.at = len(e.history)
	}
	e.at -= 1
	editor_set(e, e.history[e.at])
	return true
}

@(private)
move_down :: proc(e: ^Editor) -> bool {
	end := line_end(e, e.cursor)
	if end < len(e.text) {
		start := line_start(e, e.cursor)
		e.cursor = at_column(e, end + 1, line_end(e, end + 1), column(e, start, e.cursor))
		return true
	}
	if e.at >= len(e.history) {
		return false
	}
	e.at += 1
	editor_set(e, e.history[e.at] if e.at < len(e.history) else e.draft)
	return true
}

@(private)
column :: proc(e: ^Editor, start, at: int) -> int {
	count, _, _ := utf8.grapheme_count(string(e.text[start:at]))
	return count
}

@(private)
at_column :: proc(e: ^Editor, start, end, column: int) -> int {
	at := start
	for _ in 0 ..< column {
		if at >= end {
			break
		}
		at = following(e, at)
	}
	return at
}
