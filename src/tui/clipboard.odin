package tui

import "core:encoding/base64"
import "core:os"
import "core:strings"
import "core:time"

import "../sandbox"

// Terminals take only so much.
@(private)
MAX_OSC_52 :: 100_000

// Puts text into the clipboard: with a program of the desktop, or, over SSH and
// without one, through the terminal.
copy_text :: proc(text: string) -> bool {
	remote := os.get_env("SSH_TTY", context.temp_allocator) != ""
	if !remote {
		if os.get_env("WAYLAND_DISPLAY", context.temp_allocator) != "" && pipe_to({"wl-copy", "--type", "text/plain;charset=utf-8"}, text) {
			return true
		}
		if os.get_env("DISPLAY", context.temp_allocator) != "" && pipe_to({"xclip", "-selection", "clipboard", "-in"}, text) {
			return true
		}
	}
	if len(text) > MAX_OSC_52 {
		return false
	}
	encoded, err := base64.encode(transmute([]byte)text, allocator = context.temp_allocator)
	if err != nil {
		return false
	}
	write_all(strings.concatenate({"\x1b]52;c;", encoded, "\x1b\\"}, context.temp_allocator))
	return true
}

// Tells someone who looks at something else. Without a sound.
notify :: proc(text: string) {
	write_all(strings.concatenate({"\x1b]9;", text, "\x1b\\"}, context.temp_allocator))
}

// The text of the last answer, "" if there is none.
last_answer :: proc(v: ^View) -> string {
	#reverse for block in v.blocks {
		if block.kind == .Answer {
			return strings.trim_space(strings.to_string(block.text))
		}
	}
	return ""
}

// Gives a program of the system text to read. It may stay running afterwards.
pipe_to :: proc(command: []string, text: string) -> bool {
	program, found := sandbox.find_program(command[0], context.temp_allocator)
	if !found {
		return false
	}
	// A file, not a pipe: these programs stay in the background, and nothing
	// here may wait for them.
	file, err := os.create_temp_file("", "openvoid-copy-*")
	if err != nil {
		return false
	}
	name := strings.clone(os.name(file), context.temp_allocator)
	defer os.close(file)
	os.remove(name)
	if _, write_err := os.write_string(file, text); write_err != nil {
		return false
	}
	os.seek(file, 0, .Start)
	nothing, null_err := os.open("/dev/null", {.Read, .Write})
	if null_err != nil {
		return false
	}
	defer os.close(nothing)
	argv := make([]string, len(command), context.temp_allocator)
	copy(argv, command)
	argv[0] = program
	process, start_err := os.process_start({command = argv, stdin = file, stdout = nothing, stderr = nothing})
	if start_err != nil {
		return false
	}
	state, wait_err := os.process_wait(process, 2 * time.Second)
	return wait_err == nil && state.success
}
