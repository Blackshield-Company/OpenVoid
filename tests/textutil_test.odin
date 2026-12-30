package tests

import "core:strings"
import "core:testing"

import "../src/textutil"

strip :: proc(pieces: ..string) -> string {
	state: textutil.Strip_State
	b := strings.builder_make(context.temp_allocator)
	for piece in pieces {
		strings.write_string(&b, textutil.strip_controls(&state, piece, context.temp_allocator))
	}
	return strings.to_string(b)
}

@(test)
strip_removes_control_sequences :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"plain\ttext\n\u00e9\u2502", "plain\ttext\n\u00e9\u2502"},
		{"\x1b[31mred\x1b[0m", "red"},
		{"\x1b[2J\x1b[1;1Hx", "x"},
		{"\x1b]0;title\x07x", "x"},
		{"\x1b]52;c;ZXZpbA==\x1b\\x", "x"},                  // clipboard
		{"\x1b]8;;http://evil\x1b\\link\x1b]8;;\x1b\\", "link"},
		{"\x1bP+q\x1b\\x", "x"},
		{"\x1b_G\x1b\\x", "x"},
		{"\x1bcx", "x"},                                        // terminal reset
		{"\x1b(0x", "x"},
		{"\u009b31mx", "x"},
		{"\u009d0;title\u009cx", "x"},
		{"a\rb\x08c\x00\x07\x7f", "abc"},
		{"\x1b]0;cut\x1b[31mx", "x"},
		{"\x1b]0;never closed\nvisible", "\nvisible"},
		{"\x1b[31\nvisible", "\nvisible"},
		{"\x1b\x1b[31mx", "x"},
		{"\x1b[3\x1b[31mx", "x"},
		{"a\u202eb", "a\\u202eb"},
	}
	for c in cases {
		testing.expectf(t, strip(c[0]) == c[1], "%q gave %q", c[0], strip(c[0]))

		// The same text, one rune at a time.
		pieces := make([dynamic]string, context.temp_allocator)
		for r, i in c[0] {
			_ = r
			end := i + 1
			for end < len(c[0]) && c[0][end] & 0xc0 == 0x80 {
				end += 1
			}
			append(&pieces, c[0][i:end])
		}
		testing.expectf(t, strip(..pieces[:]) == c[1], "%q in pieces gave %q", c[0], strip(..pieces[:]))
	}
}

@(test)
printable_hides_nothing :: proc(t: ^testing.T) {
	testing.expect_value(t, textutil.printable("a\x1b[2Kb\nc", context.temp_allocator), "a\\x1b[2Kb\nc")
	testing.expect_value(t, textutil.printable_line("a\nTrusted? \x1b", context.temp_allocator), "a\\x0aTrusted? \\x1b")
	// Characters that take no room, and what emoji need.
	testing.expect_value(t, textutil.printable("r\u200bm\u061c \ufeff\u2028\u2063\U000e0041", context.temp_allocator), "r\\u200bm\\u061c \\ufeff\\u2028\\u2063\\U000e0041")
	testing.expect_value(t, textutil.printable("👩\u200d💻", context.temp_allocator), "👩\u200d💻")
}

@(test)
parse_object_survives_every_cut :: proc(t: ^testing.T) {
	full := `{"a":{"b":[1,{"c":"d"}],"e":null},"f":"g"}`
	for end in 0 ..< len(full) {
		// The test runner reports memory freed with the wrong allocator. (On the
		// heap the parser would leak, but everyone passes an arena.)
		_, ok := textutil.parse_object(full[:end], context.temp_allocator)
		testing.expect(t, !ok)
	}
}

// A model that loses its way may write such a thing.
@(test)
parse_object_refuses_deep_nesting :: proc(t: ^testing.T) {
	nested :: proc(depth: int) -> bool {
		_, ok := textutil.parse_object(
			strings.concatenate({`{"[[[[":`, strings.repeat("[", depth, context.temp_allocator), strings.repeat("]", depth, context.temp_allocator), "}"}, context.temp_allocator),
			context.temp_allocator,
		)
		return ok
	}
	testing.expect(t, nested(150) && !nested(1000) && !nested(200_000))
}
