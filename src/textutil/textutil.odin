// Small text helpers shared by the other packages: strict JSON objects,
// secret redaction, and making untrusted text safe to print.
package textutil

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// Parses exactly one strict JSON object. core:encoding/json accepts trailing
// data after the first value, so the end of input is checked here. It also cuts
// a string short at a raw control character or a bad escape, without an error,
// and runs out of stack where brackets are nested very deeply.
parse_object :: proc(data: string, allocator := context.allocator) -> (object: json.Object, ok: bool) {
	if !can_be_parsed(data) {
		return
	}
	// The parser cleans up after a syntax error with the context's allocator,
	// not with its own, so they must be the same.
	context.allocator = allocator
	parser := json.make_parser(data, .JSON, false, allocator)
	value, err := json.parse_value(&parser)
	if err != nil || parser.curr_token.kind != .EOF {
		json.destroy_value(value, allocator)
		return nil, false
	}
	object, ok = value.(json.Object)
	if !ok {
		json.destroy_value(value, allocator)
	}
	return
}

// Turns floats without a fraction into integers, in place. The parser reads
// every number as a float, which would be written with a long tail of zeros.
whole_numbers :: proc(value: json.Value) -> json.Value {
	#partial switch v in value {
	case json.Float:
		if abs(v) < 1 << 53 && f64(i64(v)) == v {
			return json.Integer(v)
		}
	case json.Array:
		for &item in v {
			item = whole_numbers(item)
		}
	case json.Object:
		for _, &item in v {
			item = whole_numbers(item)
		}
	}
	return value
}

@(private)
can_be_parsed :: proc(data: string) -> bool {
	MAX_DEPTH :: 200
	in_string := false
	depth := 0
	for i := 0; i < len(data); i += 1 {
		switch c := data[i]; {
		case c == '"':
			in_string = !in_string
		case !in_string:
			switch c {
			case '[', '{':
				depth += 1
				if depth > MAX_DEPTH {
					return false
				}
			case ']', '}':
				depth -= 1
			}
		case c < 0x20:
			return false
		case c == '\\':
			i += 1
			if i >= len(data) {
				return false
			}
			switch data[i] {
			case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
			case 'u':
				if i + 4 >= len(data) {
					return false
				}
				for digit in data[i + 1:i + 5] {
					switch digit {
					case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
					case:
						return false
					}
				}
				i += 4
			case:
				return false
			}
		}
	}
	return true
}

// Returns the string at `key`, or false when it is absent or another type.
string_field :: proc(object: json.Object, key: string) -> (value: string, ok: bool) {
	return object[key].(json.String)
}

// Replaces every occurrence of each secret. Empty secrets are ignored. Always
// returns a new allocation.
redact :: proc(s: string, secrets: []string, allocator := context.allocator) -> string {
	result := strings.clone(s, allocator)
	for secret in secrets {
		if secret == "" {
			continue
		}
		replaced, was_allocation := strings.replace_all(result, secret, "[redacted]", allocator)
		if was_allocation {
			delete(result, allocator)
			result = replaced
		}
	}
	return result
}

// Makes text safe to show without hiding any of it: control characters,
// bidirectional overrides and invisible characters become visible escapes. For permission questions,
// where the user must see exactly what will happen. For other text from the
// model or a tool there is `strip_controls`.
printable :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for r in s {
		switch r {
		case '\n', '\t':
			strings.write_rune(&b, r)
		case 0 ..< 0x20, 0x7f ..< 0xa0:
			fmt.sbprintf(&b, "\\x%02x", int(r))
		case 0x061c, 0x200e, 0x200f, 0x2028 ..= 0x202e, 0x2066 ..= 0x2069:
			fmt.sbprintf(&b, "\\u%04x", int(r))
		// These take no room on the screen. The two joiners are left out: emoji and
		// some scripts need them.
		case 0x00ad, 0x034f, 0x115f, 0x1160, 0x180e, 0x200b, 0x2060 ..= 0x2065, 0x206a ..= 0x206f, 0x3164, 0xfeff, 0xffa0, 0xfff9 ..= 0xfffb:
			fmt.sbprintf(&b, "\\u%04x", int(r))
		case 0xe0000 ..= 0xe007f:
			fmt.sbprintf(&b, "\\U%08x", int(r))
		case:
			strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b)
}

// Like `printable`, for a name that belongs on one line. A line break in a
// file name could otherwise fake a part of the question.
printable_line :: proc(s: string, allocator := context.allocator) -> string {
	safe := printable(s, context.temp_allocator)
	line, was_allocation := strings.replace_all(safe, "\n", "\\x0a", allocator)
	return line if was_allocation else strings.clone(line, allocator)
}

// Where `strip_controls` is in a control sequence. Text arrives in pieces, and
// a sequence can start in one and end in another.
Strip_State :: enum {
	Text,
	Escape,        // after ESC
	Sequence,      // CSI: parameters, then a final letter
	String,        // OSC, DCS and similar: anything up to a terminator
	String_Escape, // after ESC in a string
}

// Removes terminal control sequences and control characters, so that text
// cannot drive the terminal. Line breaks and tabs stay. Bidirectional
// overrides become visible escapes. A line break ends an unfinished sequence,
// so one cannot swallow all text that follows.
strip_controls :: proc(state: ^Strip_State, s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for r in s {
		if r == '\n' {
			state^ = .Text
		}
		if state^ == .String_Escape {
			if r == '\\' {
				state^ = .Text
				continue
			}
			state^ = .Escape // the string was cut off by another sequence
		}

		switch state^ {
		case .Escape:
			switch r {
			case '[':
				state^ = .Sequence
				continue
			case ']', 'P', 'X', '^', '_':
				state^ = .String
				continue
			case ' ' ..= '/', 0x1b:
				continue
			case '0' ..= '~':
				state^ = .Text
				continue
			}
			state^ = .Text
		case .Sequence:
			switch r {
			case ' ' ..= '?':
				continue
			case '@' ..= '~':
				state^ = .Text
				continue
			case 0 ..< 0x1b, 0x1c ..< 0x20, 0x7f:
				continue // terminals act on these and go on with the sequence
			}
			state^ = .Text
		case .String:
			switch r {
			case 0x07, 0x9c:
				state^ = .Text
			case 0x1b:
				state^ = .String_Escape
			}
			continue
		case .Text, .String_Escape:
		}

		switch r {
		case '\n', '\t':
			strings.write_rune(&b, r)
		case 0x1b:
			state^ = .Escape
		case 0x9b:
			state^ = .Sequence
		case 0x90, 0x98, 0x9d ..= 0x9f:
			state^ = .String
		case 0 ..< 0x20, 0x7f ..< 0xa0:
		case 0x061c, 0x200e, 0x200f, 0x202a ..= 0x202e, 0x2066 ..= 0x2069:
			fmt.sbprintf(&b, "\\u%04x", int(r))
		case:
			strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b)
}

// The beginning of a text, without cutting a character apart.
cut_text :: proc(text: string, limit: int) -> string {
	if len(text) <= limit {
		return text
	}
	end := limit
	for end > 0 && text[end] & 0xc0 == 0x80 {
		end -= 1
	}
	return text[:end]
}
