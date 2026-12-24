package tests

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/qr"

// Another program must be able to read what we draw.
@(test)
qr_codes_can_be_read :: proc(t: ^testing.T) {
	READER :: "/usr/bin/zbarimg"
	_, fits := qr.encode(strings.repeat("x", 214, context.temp_allocator))
	testing.expect(t, !fits)
	if !os.exists(READER) {
		log.warn("not tested: there is no", READER)
		return
	}
	home, _ := make_project(t)
	command := make([dynamic]string, context.temp_allocator)
	expected := strings.builder_make(context.temp_allocator)
	append(&command, READER, "--quiet", "--raw", "-Sdisable", "-Sqrcode.enable")
	// The longest text of each version, and one more.
	for length in ([]int{1, 14, 15, 26, 42, 62, 84, 106, 122, 152, 180, 181, 213}) {
		text := strings.concatenate({"https://a.b/#token=", strings.repeat("0123456789abcdef", 14, context.temp_allocator)}, context.temp_allocator)[:length]
		code, ok := qr.encode(text)
		testing.expect(t, ok)
		SCALE :: 4
		side := (code.size + 2 * qr.QUIET) * SCALE
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "P5 %d %d 255\n", side, side)
		for y in 0 ..< side {
			for x in 0 ..< side {
				row, column := y / SCALE - qr.QUIET, x / SCALE - qr.QUIET
				dark := row >= 0 && column >= 0 && row < code.size && column < code.size && code.dark[row][column]
				strings.write_byte(&b, 0 if dark else 255)
			}
		}
		path := fmt.tprintf("%s/%03d.pgm", home, length)
		testing.expect_value(t, os.write_entire_file(path, b.buf[:]), nil)
		append(&command, path)
		fmt.sbprintln(&expected, text)
	}
	_, stdout, stderr, err := os.process_exec({command = command[:]}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect(t, string(stdout) == strings.to_string(expected), fmt.tprintf("%s\n%s", string(stdout), string(stderr)))
}
