// Small text helpers shared by the other packages: strict JSON objects,
// secret redaction, and making untrusted text safe to print.
package textutil

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// Parses exactly one strict JSON object. core:encoding/json accepts trailing
// data after the first value, so the end of input is checked here.
parse_object :: proc(data: string, allocator := context.allocator) -> (object: json.Object, ok: bool) {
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

// Returns the string at `key`, or false when it is absent or another type.
string_field :: proc(object: json.Object, key: string) -> (value: string, ok: bool) {
	return object[key].(json.String)
}

// Replaces every occurrence of `secret`. Always returns a new allocation.
redact :: proc(s, secret: string, allocator := context.allocator) -> string {
	if secret == "" {
		return strings.clone(s, allocator)
	}
	replaced, was_allocation := strings.replace_all(s, secret, "[redacted]", allocator)
	return replaced if was_allocation else strings.clone(s, allocator)
}

// Makes text from the model or a tool safe to show: control characters and
// bidirectional overrides become visible escapes, so output cannot drive the
// terminal or disguise a command in a permission prompt.
printable :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for r in s {
		switch r {
		case '\n', '\t':
			strings.write_rune(&b, r)
		case 0 ..< 0x20, 0x7f ..< 0xa0:
			fmt.sbprintf(&b, "\\x%02x", int(r))
		case 0x200e, 0x200f, 0x202a ..= 0x202e, 0x2066 ..= 0x2069:
			fmt.sbprintf(&b, "\\u%04x", int(r))
		case:
			strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b)
}
