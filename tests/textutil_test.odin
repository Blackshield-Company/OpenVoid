package tests

import "core:encoding/json"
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

@(test)
parse_object_accepts_only_strict_objects :: proc(t: ^testing.T) {
	object, ok := textutil.parse_object(`{"s":"a\"b\/c\\d\b\f\n\r\t","u":"\u00e9","n":null,"wrong":4}` + " \r\n\t", context.temp_allocator)
	if !testing.expect(t, ok) {
		return
	}
	value, found := textutil.string_field(object, "s")
	testing.expect(t, found)
	testing.expect_value(t, value, "a\"b/c\\d\b\f\n\r\t")
	value, found = textutil.string_field(object, "u")
	testing.expect(t, found)
	testing.expect_value(t, value, "é")
	_, found = textutil.string_field(object, "missing")
	testing.expect(t, !found)
	_, found = textutil.string_field(object, "wrong")
	testing.expect(t, !found)

	invalid := []string{
		`[]`,
		`null`,
		`{"a":1} {"b":2}`,
		`{"a":1}x`,
		`{"a":"\x"}`,
		`{"a":"\u12xz"}`,
		"{\"a\":\"raw\nline\"}",
		`{"a":"unterminated}`,
	}
	for data in invalid {
		_, valid := textutil.parse_object(data, context.temp_allocator)
		testing.expectf(t, !valid, "accepted %q", data)
	}
}

@(test)
whole_numbers_convert_nested_integral_floats :: proc(t: ^testing.T) {
	object, ok := textutil.parse_object(`{"whole":2,"negative":-3,"fraction":1.25,"large":9007199254740992,"nested":[4,4.5]}`, context.temp_allocator)
	if !testing.expect(t, ok) {
		return
	}
	_ = textutil.whole_numbers(object)
	whole, whole_ok := object["whole"].(json.Integer)
	testing.expect(t, whole_ok && whole == 2)
	negative, negative_ok := object["negative"].(json.Integer)
	testing.expect(t, negative_ok && negative == -3)
	fraction, fraction_ok := object["fraction"].(json.Float)
	testing.expect(t, fraction_ok && fraction == 1.25)
	large, large_ok := object["large"].(json.Float)
	testing.expect(t, large_ok && large == 9007199254740992)
	nested, is_array := object["nested"].(json.Array)
	if testing.expect(t, is_array) && testing.expect_value(t, len(nested), 2) {
		nested_whole, nested_whole_ok := nested[0].(json.Integer)
		testing.expect(t, nested_whole_ok && nested_whole == 4)
		nested_fraction, nested_fraction_ok := nested[1].(json.Float)
		testing.expect(t, nested_fraction_ok && nested_fraction == 4.5)
	}
}

@(test)
redact_replaces_every_nonempty_secret :: proc(t: ^testing.T) {
	result := textutil.redact("alpha token token omega", {"", "token", "alpha"}, context.temp_allocator)
	testing.expect_value(t, result, "[redacted] [redacted] [redacted] omega")
	testing.expect_value(t, textutil.redact("unchanged", {"missing"}, context.temp_allocator), "unchanged")
}

@(test)
cut_text_never_splits_utf8_characters :: proc(t: ^testing.T) {
	Case :: struct {
		limit:    int,
		expected: string,
	}
	text := "aé😀b"
	cases := []Case{{0, ""}, {1, "a"}, {2, "a"}, {3, "aé"}, {4, "aé"}, {6, "aé"}, {7, "aé😀"}, {8, text}, {20, text}}
	for c in cases {
		testing.expect_value(t, textutil.cut_text(text, c.limit), c.expected)
	}
}
