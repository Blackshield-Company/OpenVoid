package tools

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:time"

import "../config"
import "../interrupt"
import "../permissions"
import "../sandbox"
import "../textutil"

// Errors tend to be at the end of the output, so most of the room is there.
MAX_OUTPUT_HEAD :: 8 * 1024
MAX_OUTPUT_TAIL :: 24 * 1024
COMMAND_TIMEOUT     :: 120
MAX_COMMAND_TIMEOUT :: 600

// The first and the last part of a stream.
@(private)
Output :: struct {
	head, tail: [dynamic]byte, // the tail may be up to twice as long as shown
	total:      int,
}

@(private)
run_command :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result {
	command, ok := textutil.string_field(args, "command")
	if !ok || strings.trim_space(command) == "" {
		return failure(allocator, "missing string argument \"command\"")
	}
	seconds, valid_timeout := count_argument(args, "timeout", COMMAND_TIMEOUT)
	if !valid_timeout {
		return failure(allocator, "timeout must be a positive number of seconds")
	}
	if denied, allowed := approve_command(gate, command, "", allocator); !allowed {
		return denied
	}
	return shell(gate.root, command, time.Duration(min(seconds, MAX_COMMAND_TIMEOUT)) * time.Second, allocator, gate.isolation, permissions.wrapper(gate))
}

@(private)
approve_command :: proc(gate: ^permissions.Gate, command, how: string, allocator: runtime.Allocator) -> (refusal: Result, allowed: bool) {
	if strings.trim_space(command) == "" {
		return failure(allocator, "the command is empty"), false
	}
	// The shell would stop reading here, so the user would approve other text.
	if strings.contains_rune(command, 0) {
		return failure(allocator, "command contains a NUL byte"), false
	}
	danger := permissions.wipe_reason(command, gate.root, gate.home) if gate.full_access else permissions.destructive_reason(command, gate.root, gate.home)
	place := ""
	switch gate.isolation {
	case .Sandboxed:
	case .Disabled:
		place = " without a sandbox"
	case .Unavailable:
		place = " without a sandbox"
		if danger == "" {
			danger = "there is no working sandbox, so this can reach all your files"
		}
	}
	question := fmt.tprintf("Run this command%s%s?\n%s", how, place, command)
	return approve(gate, permissions.COMMAND_TOOL, command, question, allocator, danger)
}

// Runs `command` in its own session, so that it cannot read from the terminal
// and the whole process group can be killed on timeout, on Ctrl-C, and when
// the shell exits but leaves background processes. `wrapper` starts the
// sandbox and is only used with `.Sandboxed`. The command reads `input`.
shell :: proc(
	dir, command: string,
	timeout: time.Duration,
	allocator := context.allocator,
	isolation := permissions.Isolation.Disabled,
	wrapper: []string = nil,
	input := "",
) -> Result {
	process, reader, problem := start_shell(dir, command, isolation, wrapper, input)
	if problem != "" {
		return failure(allocator, "%s", problem)
	}
	defer os.close(reader)

	output: Output
	output.head = make([dynamic]byte, context.temp_allocator)
	output.tail = make([dynamic]byte, context.temp_allocator)
	start := time.tick_now()
	timed_out, cancelled: bool
	state: os.Process_State

	for !state.exited {
		if !drain(reader, &output) {
			err: os.Error
			state, err = os.process_wait(process, 20 * time.Millisecond)
			if err != nil && err != .Timeout {
				kill_group(process)
				return failure(allocator, "lost track of the command: %s", os.error_string(err))
			}
		}
		timed_out = timed_out || time.tick_since(start) > timeout
		cancelled = cancelled || interrupt.requested()
		if !state.exited && (timed_out || cancelled) {
			kill_running(process)
			state, _ = os.process_wait(process)
			break
		}
	}
	kill_group(process)

	// Collect what is left in the pipe. Bounded, because a process that left
	// the group could keep writing.
	drain_start := time.tick_now()
	for drain(reader, &output) && time.tick_since(drain_start) < time.Second {}

	b := strings.builder_make(allocator)
	switch {
	case cancelled:
		strings.write_string(&b, "command was cancelled by the user\n")
	case timed_out:
		fmt.sbprintf(&b, "command was killed after %v\n", timeout)
	case:
		fmt.sbprintf(&b, "exit code: %d\n", state.exit_code)
	}
	strings.write_bytes(&b, output.head[:])
	tail := output.tail[max(len(output.tail) - MAX_OUTPUT_TAIL, 0):]
	if left_out := output.total - len(output.head) - len(tail); left_out > 0 {
		fmt.sbprintf(&b, "\n[%d bytes left out]\n", left_out)
	}
	strings.write_bytes(&b, tail)
	return {output = strings.to_string(b), failed = cancelled || timed_out || !state.success}
}

// Starts the shell and returns the end of the pipe that its output comes from.
@(private)
start_shell :: proc(dir, command: string, isolation: permissions.Isolation, wrapper: []string, input: string) -> (process: os.Process, reader: ^os.File, problem: string) {
	setsid, found := sandbox.find_program("setsid", context.temp_allocator)
	if !found {
		return {}, nil, "cannot start the command: setsid is not installed"
	}
	arguments := make([dynamic]string, context.temp_allocator)
	append(&arguments, setsid)
	if isolation == .Sandboxed {
		if len(wrapper) == 0 {
			return {}, nil, "cannot start the command: the sandbox is not set up"
		}
		append(&arguments, ..wrapper)
	}
	append(&arguments, "/bin/sh", "-c", command)

	input_end, writer, pipe_err := os.pipe()
	if pipe_err != nil {
		return {}, nil, fmt.tprintf("cannot create a pipe: %s", os.error_string(pipe_err))
	}

	stdin: ^os.File
	defer if stdin != nil {
		os.close(stdin)
	}
	if input != "" {
		if stdin, problem = file_in_memory(input); problem != "" {
			os.close(writer)
			os.close(input_end)
			return {}, nil, fmt.tprintf("cannot start the command: %s", problem)
		}
	}
	start_err: os.Error
	process, start_err = os.process_start({
		stdin       = stdin,
		working_dir = dir,
		command     = arguments[:],
		env         = child_environment(isolation, context.temp_allocator),
		stdout      = writer,
		stderr      = writer,
	})
	os.close(writer)
	if start_err != nil {
		os.close(input_end)
		return {}, nil, fmt.tprintf("cannot start the command: %s", os.error_string(start_err))
	}
	interrupt.add_group(process.pid)
	return process, input_end, ""
}

// Unlike a pipe, this never waits for the reader.
@(private)
file_in_memory :: proc(content: string) -> (file: ^os.File, problem: string) {
	fd, err := linux.memfd_create("input", {.CLOEXEC})
	if err != .NONE {
		return nil, "cannot create its input"
	}
	file = os.new_file(uintptr(fd), "input")
	_, write_err := os.write_string(file, content)
	_, seek_err := os.seek(file, 0, .Start)
	if write_err != nil || seek_err != nil {
		os.close(file)
		return nil, "cannot write its input"
	}
	return file, ""
}

// Reads one block if one is ready. Forgets the middle of a long output, so a
// chatty command neither blocks on a full pipe nor uses much memory.
@(private)
drain :: proc(reader: ^os.File, output: ^Output) -> (read_any: bool) {
	ready, _ := os.pipe_has_data(reader)
	if !ready {
		return false
	}
	block: [4096]byte
	count, _ := os.read(reader, block[:])
	if count <= 0 {
		return false
	}
	output.total += count
	room := min(count, MAX_OUTPUT_HEAD - len(output.head))
	append(&output.head, ..block[:room])
	append(&output.tail, ..block[room:count])
	if len(output.tail) > 2 * MAX_OUTPUT_TAIL {
		surplus := len(output.tail) - MAX_OUTPUT_TAIL
		copy(output.tail[:], output.tail[surplus:])
		resize(&output.tail, MAX_OUTPUT_TAIL)
	}
	return true
}

// setsid makes the child a group leader, so its pid is also the group id.
@(private)
kill_group :: proc(process: os.Process) {
	posix.killpg(posix.pid_t(process.pid), .SIGKILL)
	interrupt.remove_group(process.pid)
}

// For a child that has not been waited for. In the moment before setsid runs,
// there is no group yet, and only the child itself can be hit.
@(private)
kill_running :: proc(process: os.Process) {
	if posix.killpg(posix.pid_t(process.pid), .SIGKILL) != .OK {
		posix.kill(posix.pid_t(process.pid), .SIGKILL)
	}
}

// The environment without the API keys, which commands have no use for. Unless
// the user turned the sandbox off, everything that looks secret goes as well.
child_environment :: proc(isolation: permissions.Isolation, allocator: runtime.Allocator) -> []string {
	inherited, _ := os.environ(allocator)
	kept := make([dynamic]string, 0, len(inherited), allocator)
	for entry in inherited {
		name, _, value := strings.partition(entry, "=")
		switch name {
		case "", config.ENV_API_KEY, config.ENV_ANTHROPIC_API_KEY:
		case:
			if isolation != .Disabled && sandbox.is_secret_variable(name, value) {
				continue
			}
			if isolation == .Sandboxed && sandbox.is_stale_variable(name) {
				continue
			}
			append(&kept, entry)
		}
	}
	return kept[:]
}
