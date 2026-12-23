package tests

import "core:os"
import "core:strings"
import "core:testing"

import "../src/permissions"

// Creates an empty directory below HOME, which build.sh points at a
// temporary directory. Returns its canonical path in the temp allocator.
make_dir :: proc(t: ^testing.T) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	if !strings.contains(home, "test-home") {
		testing.fail_now(t, "HOME is not a temporary directory; run ./build.sh test")
	}
	dir, err := os.make_directory_temp(home, "case-*", context.temp_allocator)
	testing.expect_value(t, err, nil)
	resolved, ok := permissions.canonical(dir, context.temp_allocator)
	testing.expect(t, ok)
	return resolved
}

join :: proc(parts: ..string) -> string {
	return strings.join(parts, "/", context.temp_allocator)
}

put :: proc(t: ^testing.T, path, content: string) {
	testing.expect_value(t, os.write_entire_file(path, content), nil)
}

get :: proc(path: string) -> string {
	data, _ := os.read_entire_file(path, context.temp_allocator)
	return string(data)
}
