package credentials

import "core:os"
import "core:strings"
import "core:sys/posix"

// Asks for a secret on a terminal with echo off. Returns false if `input` is
// not a terminal, if echo cannot be turned off, or if nothing was entered
// before end of input or Ctrl-C.
read_secret :: proc(input, output: ^os.File, prompt: string, allocator := context.allocator) -> (secret: string, ok: bool) {
	fd := posix.FD(os.fd(input))
	saved, quiet: posix.termios
	if posix.tcgetattr(fd, &saved) != .OK {
		return
	}
	quiet = saved
	quiet.c_lflag -= {.ECHO, .ECHONL}
	// Flushing also drops what was typed, visibly, before the prompt, and
	// afterwards the rest of a paste with several lines.
	defer posix.tcsetattr(fd, .TCSAFLUSH, &saved)
	if posix.tcsetattr(fd, .TCSAFLUSH, &quiet) != .OK {
		return
	}
	// tcsetattr succeeds if it could make any of the changes.
	if posix.tcgetattr(fd, &quiet) != .OK || .ECHO in quiet.c_lflag {
		return
	}

	os.write_string(output, prompt)
	defer os.write_string(output, "\n") // the user's Enter was not shown

	b := strings.builder_make(context.temp_allocator)
	for {
		c: [1]byte
		count, err := os.read(input, c[:])
		if err != nil || count == 0 {
			return
		}
		if c[0] == '\n' {
			break
		}
		strings.write_byte(&b, c[0])
	}
	return strings.clone(strings.trim_space(strings.to_string(b)), allocator), true
}
