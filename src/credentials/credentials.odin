// The stored Anthropic API key: ~/.config/openvoid/credentials.json, readable
// only by its owner. Nothing in this package prints the key.
package credentials

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

import "../textutil"
import "../userfile"

@(private)
Stored :: struct {
	anthropic: string,
}

path :: proc(home: string, allocator := context.allocator) -> string {
	return fmt.aprintf("%s/.config/openvoid/credentials.json", home, allocator = allocator)
}

// Reads the stored key. A missing file gives an empty key and no problem. The
// key may be set together with a problem: it must not be used then, but it is
// still a secret to redact.
load :: proc(home: string, allocator := context.allocator) -> (key, problem: string) {
	name := path(home, context.temp_allocator)
	file, open_err := os.open(name)
	if open_err == .Not_Exist {
		return
	}
	if open_err != nil {
		return "", fmt.aprintf("cannot read %s: %s", name, os.error_string(open_err), allocator = allocator)
	}
	defer os.close(file)

	data, read_err := os.read_entire_file(file, context.temp_allocator)
	if read_err != nil {
		return "", fmt.aprintf("cannot read %s: %s", name, os.error_string(read_err), allocator = allocator)
	}
	object, ok := textutil.parse_object(string(data), context.temp_allocator)
	text, has_key := textutil.string_field(object, "anthropic")
	if !ok || !has_key || key_problem(text) != "" {
		return "", fmt.aprintf("%s is damaged; run 'openvoid auth login anthropic' again", name, allocator = allocator)
	}
	key = strings.clone(text, allocator)

	info, stat_err := os.fstat(file, context.temp_allocator)
	if stat_err != nil || info.mode & os.perm(0o077) != {} {
		problem = fmt.aprintf("%s is accessible to other users; run: chmod 600 %s", name, name, allocator = allocator)
	}
	return
}

// Replaces the stored key.
store :: proc(home, key: string) -> os.Error {
	data, marshal_err := json.marshal(Stored{anthropic = key}, {}, context.temp_allocator)
	if marshal_err != nil {
		return .Invalid_Argument
	}
	return userfile.store(path(home, context.temp_allocator), data)
}

// Deletes the stored key. `existed` is false when there was none.
remove :: proc(home: string) -> (existed: bool, err: os.Error) {
	err = os.remove(path(home, context.temp_allocator))
	if err == .Not_Exist {
		return false, nil
	}
	return err == nil, err
}

// Explains why `key` cannot be an API key, without repeating it. The key
// becomes a header line, so a control character could inject another.
key_problem :: proc(key: string) -> string {
	if key == "" {
		return "the key is empty"
	}
	for c in transmute([]byte)key {
		if c <= 0x20 || c >= 0x7f {
			return "the key contains a space, a control character or a non-ASCII character"
		}
	}
	return ""
}
