package tui

import "core:strings"
import "core:time"
import "core:unicode"
import "core:unicode/utf8"

// A place in the conversation: a row from its start, a column of the screen.
Place :: struct {
	row, column: int,
}

// Selecting with the mouse. It keeps its place when the conversation scrolls.
Selection :: struct {
	from, to: Place, // `to` is included
	active:   bool,
	held:     bool, // the button is down
	moved:    bool,
	clicks:   int,
	pressed:  time.Tick,
	at_click: Place,
}

DOUBLE_CLICK :: 400 * time.Millisecond

// What `wrap` puts, after the indent, into a row that goes on with the line
// above. Terminals see nothing in it.
@(private)
GOES_ON       :: "\x1b[0;0m"
@(private)
GOES_ON_SPACE :: "\x1b[0;0;0m" // the break took the place of a space

// The button went down at a place on the screen, both from 0.
mouse_down :: proc(v: ^View, row, column: int) {
	s := &v.selection
	if row >= v.page {
		s^ = {}
		return
	}
	place := Place{v.first + row, column}
	again := s.clicks > 0 && s.from.row == place.row && time.tick_since(s.pressed) < DOUBLE_CLICK && abs(s.at_click.column - column) <= 1
	clicks := s.clicks % 3 + 1 if again else 1
	s^ = {from = place, to = place, held = true, clicks = clicks, pressed = time.tick_now(), at_click = place}
	text := row_at(v, place.row)
	switch clicks {
	case 2:
		s.from.column, s.to.column = word_at(text, column)
		s.active = true
	case 3:
		s.from.column, s.to.column = 0, max(int)
		for goes_on(row_at(v, s.from.row)) && s.from.row > 0 {
			s.from.row -= 1
		}
		for goes_on(row_at(v, s.to.row + 1)) {
			s.to.row += 1
		}
		s.active = true
	}
}

mouse_drag :: proc(v: ^View, row, column: int) {
	s := &v.selection
	if !s.held {
		return
	}
	if row <= 0 {
		scroll_by(v, 1)
		v.first = v.total - v.scroll - v.page
	} else if row >= v.page - 1 {
		scroll_by(v, -1)
		v.first = v.total - v.scroll - v.page
	}
	place := Place{v.first + clamp(row, 0, max(v.page - 1, 0)), column}
	if s.clicks == 1 && (s.active || place != s.from) {
		s.to, s.active = place, true
	}
}

// The selected text, "" if there is none. In the temp allocator.
mouse_up :: proc(v: ^View) -> string {
	v.selection.held = false
	return selected_text(v)
}

selected_text :: proc(v: ^View) -> string {
	if !v.selection.active {
		return ""
	}
	from, to := selection_ends(v)
	b := strings.builder_make(context.temp_allocator)
	for number in max(from.row, 0) ..= min(to.row, v.total - 1) {
		row := row_at(v, number)
		start := from.column if number == from.row else 0
		end := to.column if number == to.row else max(int)
		joined := number > from.row && goes_on(row)
		if joined {
			at := strings.index(row, GOES_ON)
			if at < 0 {
				at = strings.index(row, GOES_ON_SPACE)
				strings.write_byte(&b, ' ')
			}
			start = max(start, text_width(plain_part(row[:at], 0, max(int))))
		} else if number > max(from.row, 0) {
			strings.write_byte(&b, '\n')
		}
		part := plain_part(row, start, end)
		// A long line of code is broken anywhere, also after a space.
		if number == to.row || number + 1 >= v.total || !strings.contains(row_at(v, number + 1), GOES_ON) {
			part = strings.trim_right(part, " ")
		}
		strings.write_string(&b, part)
	}
	return strings.trim_right(strings.to_string(b), "\n")
}

clear_selection :: proc(v: ^View) {
	v.selection = {}
}

@(private)
selection_ends :: proc(v: ^View) -> (from, to: Place) {
	from, to = v.selection.from, v.selection.to
	if to.row < from.row || to.row == from.row && to.column < from.column {
		from, to = to, from
	}
	return
}

@(private)
goes_on :: proc(row: string) -> bool {
	return strings.contains(row, GOES_ON) || strings.contains(row, GOES_ON_SPACE)
}

// A row of the conversation as it was last drawn.
@(private)
row_at :: proc(v: ^View, number: int) -> string {
	at := number
	for block in v.blocks {
		if at < 0 {
			break
		}
		if at < len(block.rows) {
			return block.rows[at]
		}
		at -= len(block.rows)
	}
	return ""
}

// Reads a drawn row: an escape sequence, or a character with its width.
@(private)
Row_Reader :: struct {
	rest: string,
}

@(private)
read_part :: proc(r: ^Row_Reader) -> (text: string, width: int, is_style, ok: bool) {
	if r.rest == "" {
		return
	}
	if r.rest[0] == 0x1b {
		end := 1
		for end < len(r.rest) && !(end > 1 && r.rest[end] >= 0x40 && r.rest[end] <= 0x7e) {
			end += 1
		}
		end = min(end + 1, len(r.rest))
		text, r.rest = r.rest[:end], r.rest[end:]
		return text, 0, true, true
	}
	it := utf8.decode_grapheme_iterator_make(r.rest)
	part, grapheme, _ := utf8.decode_grapheme_iterate(&it)
	size := clamp(len(part), 1, len(r.rest))
	text, r.rest = r.rest[:size], r.rest[size:]
	return text, grapheme.width, false, true
}

// The text between two columns, without the styles.
@(private)
plain_part :: proc(row: string, from, to: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	reader := Row_Reader{row}
	column := 0
	for {
		text, width, is_style := read_part(&reader) or_break
		if is_style {
			continue
		}
		if column + max(width, 1) > from && column <= to {
			strings.write_string(&b, text)
		}
		column += width
	}
	return strings.to_string(b)
}

// Shows the part between two columns in reverse.
@(private)
highlight :: proc(row: string, from, to: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	reader := Row_Reader{row}
	column, inside := 0, false
	for {
		text, width, is_style := read_part(&reader) or_break
		if is_style {
			strings.write_string(&b, text)
			if inside {
				strings.write_string(&b, "\x1b[7m") // a style may have reset it
			}
			continue
		}
		within := column + max(width, 1) > from && column <= to
		if within != inside {
			strings.write_string(&b, "\x1b[7m" if within else "\x1b[27m")
			inside = within
		}
		strings.write_string(&b, text)
		column += width
	}
	if inside {
		strings.write_string(&b, "\x1b[27m")
	}
	return strings.to_string(b)
}

// The columns of the word, path or number around a column.
@(private)
word_at :: proc(row: string, column: int) -> (from, to: int) {
	reader := Row_Reader{row}
	at := 0
	from = -1
	for {
		text, width, is_style := read_part(&reader) or_break
		if is_style {
			continue
		}
		r, _ := utf8.decode_rune(text)
		if unicode.is_letter(r) || unicode.is_digit(r) || strings.contains_rune("_-./~:@", r) {
			if from < 0 {
				from = at
			}
			to = at + max(width - 1, 0)
		} else {
			if from >= 0 && column >= from && column <= to {
				return
			}
			from = -1
		}
		at += width
	}
	if from >= 0 && column >= from && column <= to {
		return
	}
	return column, column
}
