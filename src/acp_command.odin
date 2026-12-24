package main

import "core:fmt"
import "core:os"

import "acp"
import "client"

// `openvoid acp`: an editor speaks to this process over standard input and
// output, one JSON-RPC message per line.
acp_command :: proc(home: string) -> int {
	program, err := os.get_executable_path(context.allocator)
	if err != nil {
		fmt.eprintln("openvoid: cannot find its own program")
		return EXIT_FAILURE
	}
	client.ignore_broken_pipes()
	hub := new(acp.Hub)
	hub^ = {program = program, version = VERSION, home = home, options = session_options("acp")}
	c := new(acp.Connection)
	c^ = {hub = hub, write = proc(_: rawptr, message: string) {
		os.write_string(os.stdout, message)
		os.write_string(os.stdout, "\n")
	}}
	line: [dynamic]byte
	block: [16 * 1024]byte
	reading: for {
		count, read_err := os.read(os.stdin, block[:])
		if read_err != nil || count <= 0 {
			break
		}
		for char in block[:count] {
			if char == '\n' {
				if len(line) > 0 {
					acp.receive(c, string(line[:]))
				}
				clear(&line)
				free_all(context.temp_allocator)
			} else if len(line) >= MAX_INPUT_LINE {
				break reading
			} else {
				append(&line, char)
			}
		}
	}
	acp.hang_up(c)
	acp.shut_down(hub) // the editor is closed
	return 0
}

// The options of this process, for those it starts.
session_options :: proc(command: string) -> []string {
	options := make([dynamic]string)
	found := false
	for argument in os.args[1:] {
		if argument == command && !found {
			found = true
			continue
		}
		append(&options, argument)
	}
	return options[:]
}
