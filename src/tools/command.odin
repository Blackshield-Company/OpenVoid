package tools

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import "../config"
import "../interrupt"
import "../permissions"
import "../sandbox"
import "../textutil"

MAX_COMMAND_OUTPUT :: 32 * 1024
COMMAND_TIMEOUT    :: 120 * time.Second

@(private)
run_command :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result {
	command, ok := textutil.string_field(args, "command")
	if !ok || strings.trim_space(command) == "" {
		return failure(allocator, "missing string argument \"command\"")
	}
	// The shell would stop reading here, so the user would approve other text.
	if strings.contains_rune(command, 0) {
		return failure(allocator, "command contains a NUL byte")
	}
	danger := permissions.destructive_reason(command, gate.root, gate.home)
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
	question := fmt.tprintf("Run this command%s?\n%s", place, command)
	if denied, allowed := approve(gate, question, allocator, danger); !allowed {
		return denied
	}
	return shell(gate.root, command, COMMAND_TIMEOUT, allocator, gate.isolation, gate.wrapper)
}

// Runs `command` in its own session, so that it cannot read from the terminal
// and the whole process group can be killed on timeout, on Ctrl-C, and when
// the shell exits but leaves background processes. `wrapper` starts the
// sandbox and is only used with `.Sandboxed`.
shell :: proc(
	dir, command: string,
	timeout: time.Duration,
	allocator := context.allocator,
	isolation := permissions.Isolation.Disabled,
	wrapper: []string = nil,
) -> Result {
	setsid, found := sandbox.find_program("setsid", context.temp_allocator)
	if !found {
		return failure(allocator, "cannot start the command: setsid is not installed")
	}
	arguments := make([dynamic]string, context.temp_allocator)
	append(&arguments, setsid)
	if isolation == .Sandboxed {
		if len(wrapper) == 0 {
			return failure(allocator, "cannot start the command: the sandbox is not set up")
		}
		append(&arguments, ..wrapper)
	}
	append(&arguments, "/bin/sh", "-c", command)

	reader, writer, pipe_err := os.pipe()
	if pipe_err != nil {
		return failure(allocator, "cannot create a pipe: %s", os.error_string(pipe_err))
	}
	defer os.close(reader)

	process, start_err := os.process_start({
		working_dir = dir,
		command     = arguments[:],
		env         = child_environment(isolation, context.temp_allocator),
		stdout      = writer,
		stderr      = writer,
	})
	os.close(writer)
	if start_err != nil {
		return failure(allocator, "cannot start the command: %s", os.error_string(start_err))
	}

	output := make([dynamic]byte, context.temp_allocator)
	total := 0
	start := time.tick_now()
	timed_out, cancelled: bool
	state: os.Process_State

	for !state.exited {
		if !drain(reader, &output, &total) {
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
			kill_group(process)
			state, _ = os.process_wait(process)
			break
		}
	}
	kill_group(process)

	// Collect what is left in the pipe. Bounded, because a process that left
	// the group could keep writing.
	drain_start := time.tick_now()
	for drain(reader, &output, &total) && time.tick_since(drain_start) < time.Second {}

	b := strings.builder_make(allocator)
	switch {
	case cancelled:
		strings.write_string(&b, "command was cancelled by the user\n")
	case timed_out:
		fmt.sbprintf(&b, "command was killed after %v\n", timeout)
	case:
		fmt.sbprintf(&b, "exit code: %d\n", state.exit_code)
	}
	strings.write_bytes(&b, output[:])
	if total > len(output) {
		fmt.sbprintf(&b, "\n[truncated: first %d of %d bytes]", len(output), total)
	}
	return {output = strings.to_string(b), failed = cancelled || timed_out || !state.success}
}

// Reads one block if one is ready. Keeps up to the cap and discards the rest,
// so a chatty command does not block on a full pipe.
@(private)
drain :: proc(reader: ^os.File, output: ^[dynamic]byte, total: ^int) -> (read_any: bool) {
	ready, _ := os.pipe_has_data(reader)
	if !ready {
		return false
	}
	block: [4096]byte
	count, _ := os.read(reader, block[:])
	total^ += count
	room := MAX_COMMAND_OUTPUT - len(output)
	append(output, ..block[:min(count, room)])
	return count > 0
}

// setsid makes the child a group leader, so its pid is also the group id.
@(private)
kill_group :: proc(process: os.Process) {
	posix.killpg(posix.pid_t(process.pid), .SIGKILL)
}

// The environment without the API keys, which commands have no use for. Unless
// the user turned the sandbox off, everything that looks secret goes as well.
@(private)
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
