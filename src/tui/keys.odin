// A full-screen terminal interface. Everything except terminal.odin works on
// plain data, so it can be tested without a terminal.
package tui

import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

MAX_PASTE :: 1024 * 1024

Key_Kind :: enum {
	Unknown,
	Text, // typed characters
	Paste,
	Paste_Image,
	Enter,
	Newline,
	Tab,
	Back_Tab,
	Backspace,
	Delete,
	Delete_Word,
	Delete_To_Start,
	Delete_To_End,
	Left,
	Right,
	Up,
	Down,
	Word_Left,
	Word_Right,
	Home,
	End,
	Page_Up,
	Page_Down,
	Wheel_Up,
	Wheel_Down,
	Escape,
	Interrupt,
	End_Of_Input,
	Details,
	Redraw,
	Suspend,
	History,
	Open_Editor,
	Mouse_Down, // the main button
	Mouse_Drag,
	Mouse_Up,
	Focus,
	Blur,
}

Key :: struct {
	kind: Key_Kind,
	text: string, // Text and Paste
	row, column: int, // of the mouse, from 0
}

// Turns the bytes of the terminal into keys.
Decoder :: struct {
	buffer:  [dynamic]byte,
	pasting: bool,
	own:     [32]Key_Kind, // what Ctrl and a letter does instead, by its code
}

decoder_destroy :: proc(d: ^Decoder) {
	delete(d.buffer)
	d^ = {}
}

feed :: proc(d: ^Decoder, data: []byte) {
	append(&d.buffer, ..data)
}

// The next key, if a whole one is there. An escape sequence can arrive in
// pieces; `quiet` says that nothing followed for a while, so a lone escape is
// the key. Text is in the temp allocator.
next_key :: proc(d: ^Decoder, quiet: bool) -> (key: Key, ok: bool) {
	for len(d.buffer) > 0 {
		length: int
		key, length = decode(d, d.buffer[:], quiet)
		if length == 0 {
			return {}, false
		}
		key.text = strings.clone(key.text, context.temp_allocator)
		remove_range(&d.buffer, 0, length)
		if key.kind != .Unknown {
			return key, true
		}
	}
	return {}, false
}

// Length 0: wait for more.
@(private)
decode :: proc(d: ^Decoder, data: []byte, quiet: bool) -> (key: Key, length: int) {
	if d.pasting {
		END :: "\x1b[201~"
		if at := strings.index(string(data), END); at >= 0 {
			d.pasting = false
			return {kind = .Paste, text = string(data[:at])}, at + len(END)
		}
		// In pieces, but still a paste: as keys, its lines would be sent and run.
		if len(data) > MAX_PASTE {
			end := len(data) - (len(END) - 1)
			for i := 0; i < 3 && data[end] & 0xc0 == 0x80; i += 1 {
				end -= 1
			}
			return {kind = .Paste, text = string(data[:end])}, end
		}
		return
	}
	if c := data[0]; c < 0x20 && d.own[c] != .Unknown {
		return {kind = d.own[c]}, 1
	}
	switch c := data[0]; c {
	case 0x07: return {kind = .Open_Editor}, 1
	case 0x12: return {kind = .History}, 1
	case 0x1b:
		return decode_escape(d, data, quiet)
	case 0x01: return {kind = .Home}, 1
	case 0x02: return {kind = .Left}, 1
	case 0x03: return {kind = .Interrupt}, 1
	case 0x04: return {kind = .End_Of_Input}, 1
	case 0x05: return {kind = .End}, 1
	case 0x06: return {kind = .Right}, 1
	case 0x08, 0x7f: return {kind = .Backspace}, 1
	case 0x09: return {kind = .Tab}, 1
	case 0x0a: return {kind = .Newline}, 1
	case 0x0b: return {kind = .Delete_To_End}, 1
	case 0x0c: return {kind = .Redraw}, 1
	case 0x0d: return {kind = .Enter}, 1
	case 0x0e: return {kind = .Down}, 1
	case 0x0f: return {kind = .Details}, 1
	case 0x10: return {kind = .Up}, 1
	case 0x15: return {kind = .Delete_To_Start}, 1
	case 0x16: return {kind = .Paste_Image}, 1
	case 0x17: return {kind = .Delete_Word}, 1
	case 0x1a: return {kind = .Suspend}, 1
	case 0x00 ..< 0x20: return {}, 1
	}

	end := 0
	for end < len(data) && data[end] >= 0x20 && data[end] != 0x7f {
		if !utf8.full_rune(data[end:]) {
			break
		}
		r, size := utf8.decode_rune(data[end:])
		if r == utf8.RUNE_ERROR && size <= 1 || r >= 0x80 && r < 0xa0 {
			break
		}
		end += size
	}
	if end > 0 {
		return {kind = .Text, text = string(data[:end])}, end
	}
	// An unfinished character, or a byte that is none.
	if !utf8.full_rune(data) && !quiet {
		return {}, 0
	}
	return {}, 1
}

@(private)
decode_escape :: proc(d: ^Decoder, data: []byte, quiet: bool) -> (key: Key, length: int) {
	if len(data) == 1 {
		return {kind = .Escape}, 1 if quiet else 0
	}
	switch data[1] {
	case '[':
		end := 2
		for end < len(data) && (data[end] < 0x40 || data[end] > 0x7e) {
			end += 1
		}
		if end == len(data) {
			return {}, len(data) if quiet else 0
		}
		if data[2] == '<' {
			return mouse(string(data[3:end]), data[end]), end + 1
		}
		return {kind = control_sequence(d, string(data[2:end]), data[end])}, end + 1
	case 'O':
		if len(data) == 2 {
			return {}, 2 if quiet else 0
		}
		return {kind = control_sequence(d, "", data[2])}, 3
	case 0x1b:       return {kind = .Escape}, 1
	case '\r', '\n': return {kind = .Newline}, 2
	case 0x7f, 0x08: return {kind = .Delete_Word}, 2
	case 'b':        return {kind = .Word_Left}, 2
	case 'f':        return {kind = .Word_Right}, 2
	}
	return {}, 2
}

@(private)
control_sequence :: proc(d: ^Decoder, parameters: string, final: byte) -> Key_Kind {
	modified := strings.contains(parameters, ";")
	switch final {
	case 'A': return .Up
	case 'B': return .Down
	case 'C': return .Word_Right if modified else .Right
	case 'D': return .Word_Left if modified else .Left
	case 'H': return .Home
	case 'F': return .End
	case 'Z': return .Back_Tab
	case 'I': return .Focus
	case 'O': return .Blur
	case 'u':
		return .Newline if strings.has_prefix(parameters, "13;") else .Unknown
	case '~':
		number, _, _ := strings.partition(parameters, ";")
		switch number {
		case "1", "7": return .Home
		case "4", "8": return .End
		case "3":      return .Delete
		case "5":      return .Page_Up
		case "6":      return .Page_Down
		case "200":    d.pasting = true
		}
	}
	return .Unknown
}

// "button;column;row", from 1. Large letter: pressed, small: released.
@(private)
mouse :: proc(parameters: string, final: byte) -> (key: Key) {
	numbers: [3]int
	rest := parameters
	for &number in numbers {
		text, _, after := strings.partition(rest, ";")
		number, _ = strconv.parse_int(text, 10)
		rest = after
	}
	key.column, key.row = max(numbers[1] - 1, 0), max(numbers[2] - 1, 0)
	switch numbers[0] {
	case 0:  key.kind = .Mouse_Down if final == 'M' else .Mouse_Up
	case 32: key.kind = .Mouse_Drag
	case 64: key.kind = .Wheel_Up
	case 65: key.kind = .Wheel_Down
	}
	return
}

// What a key in the settings can do.
BINDABLE := [?]struct{name: string, kind: Key_Kind} {
	{"details", .Details}, {"history", .History}, {"editor", .Open_Editor}, {"paste_image", .Paste_Image},
	{"redraw", .Redraw}, {"suspend", .Suspend}, {"newline", .Newline}, {"mode", .Back_Tab}, {"stop", .Interrupt},
	{"page_up", .Page_Up}, {"page_down", .Page_Down}, {"delete_word", .Delete_Word}, {"word_left", .Word_Left}, {"word_right", .Word_Right},
}

// Such as "ctrl-t" and "details". Ctrl with C, D, I, J, M and [ stays as it is:
// they are also Enter, Tab and Escape, or the way out.
bind :: proc(d: ^Decoder, key, action: string) -> bool {
	letter := strings.trim_prefix(key, "ctrl-")
	if len(letter) != 1 || len(key) != 6 || letter[0] < 'a' || letter[0] > 'z' || strings.contains("cdijm", letter) {
		return false
	}
	for each in BINDABLE {
		if each.name == action {
			d.own[letter[0] - 'a' + 1] = each.kind
			return true
		}
	}
	return false
}
