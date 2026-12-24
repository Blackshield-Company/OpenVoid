package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "../src/config"
import "../src/trust"

QUESTION :: "Do you trust this folder?"

Step :: struct {
	wait_for: string,
	type:     string, // empty: only waits, longer than the pause before a question counts
}

// Runs the program on a terminal. Types each text once the program has shown
// what the step waits for. Returns everything the terminal displayed. Without
// `full` it uses the plain interface.
converse :: proc(t: ^testing.T, home, workspace: string, environment, arguments: []string, steps: []Step, columns: u16 = 0, stdout: ^os.File = nil, full := false) -> (code: int, screen: string) {
	terminal := open_terminal(t, "")
	defer posix.close(terminal.master)
	size := [4]u16{40, columns, 0, 0}
	TIOCSWINSZ :: 0x5414
	linux.ioctl(linux.Fd(terminal.master), TIOCSWINSZ, uintptr(&size))
	posix.fcntl(terminal.master, .SETFL, posix.O_Flags{.NONBLOCK})

	command := make([dynamic]string, context.temp_allocator)
	append(&command, os.get_env("OPENVOID_BIN", context.temp_allocator))
	if !full {
		append(&command, "--plain")
	}
	append(&command, ..arguments)
	env := make([dynamic]string, context.temp_allocator)
	append(&env, ..environment) // first, because the first one counts
	append(&env, fmt.tprintf("HOME=%s", home), "PATH=/usr/bin:/bin", "TERM=xterm", "OPENVOID_MODEL=fake-model")
	process, err := os.process_start({
		working_dir = workspace, command = command[:], env = env[:],
		stdin = terminal.slave, stdout = stdout if stdout != nil else terminal.slave, stderr = terminal.slave,
	})
	os.close(terminal.slave)
	if err != nil {
		testing.fail_now(t, "cannot start the program")
	}

	shown := strings.builder_make(context.temp_allocator)
	seen, step := 0, 0
	start := time.tick_now()
	for {
		block: [4096]byte
		count := posix.read(terminal.master, &block[0], len(block))
		if count > 0 {
			strings.write_bytes(&shown, block[:count])
			continue
		}
		if step < len(steps) {
			if at := strings.index(strings.to_string(shown)[seen:], steps[step].wait_for); at >= 0 {
				seen += at + len(steps[step].wait_for)
				// Typed text is flushed before a question.
				time.sleep((50 if steps[step].type != "" else 700) * time.Millisecond)
				posix.write(terminal.master, raw_data(steps[step].type), len(steps[step].type))
				step += 1
				continue
			}
		}
		state, wait_err := os.process_wait(process, 10 * time.Millisecond)
		if wait_err == nil && state.exited {
			for {
				count = posix.read(terminal.master, &block[0], len(block))
				if count <= 0 {
					break
				}
				strings.write_bytes(&shown, block[:count])
			}
			code = state.exit_code
			break
		}
		if time.tick_since(start) > 15 * time.Second {
			testing.expectf(t, false, "the program hangs after %s", strings.to_string(shown))
			_ = os.process_kill(process)
			_, _ = os.process_wait(process)
			break
		}
	}
	testing.expect_value(t, step, len(steps))
	return code, strings.to_string(shown)
}

// A home and a project in it, both canonical.
make_project :: proc(t: ^testing.T) -> (home, project: string) {
	home = make_dir(t)
	project = join(home, "project")
	testing.expect_value(t, os.mkdir_all(join(project, "sub")), nil)
	return
}

OK_REPLY :: `{"choices":[{"delta":{"content":"fine"},"finish_reason":"stop"}]}`

@(test)
startup_without_trust_sends_and_writes_nothing :: proc(t: ^testing.T) {
	home, project := make_project(t)
	server: Fake_Server
	server_start(t, &server, {event_stream(OK_REPLY, "[DONE]")})
	url := fmt.tprintf("%s/v1", server.url)

	// Without a terminal. --yes does not help.
	for arguments in ([][]string{{"--base-url", url, "run", "go"}, {"--base-url", url, "--yes", "run", "go"}, {"--base-url", url, "--yes"}}) {
		code, stdout, stderr := run_program(t, home, project, {}, arguments)
		testing.expect_value(t, code, 1)
		testing.expect_value(t, stdout, "")
		testing.expect(t, strings.contains(stderr, project) && strings.contains(stderr, "--trust"), stderr)
	}
	// On a terminal, anything but yes is a no.
	for answer in ([]string{"\n", "n\n", "maybe\n", "\x04"}) {
		code, screen := converse(t, home, project, {}, {"--base-url", url, "run", "go"}, {{QUESTION, answer}})
		testing.expect_value(t, code, 1)
		testing.expect(t, strings.contains(screen, "[y/N]") && strings.contains(screen, "read, change and run"), screen)
	}
	testing.expect_value(t, len(server_stop(&server)), 0)
	entries, _ := os.read_all_directory_by_path(home, context.temp_allocator)
	testing.expect_value(t, len(entries), 1) // no transcript, no trust.json
}

@(test)
startup_remembers_trust :: proc(t: ^testing.T) {
	home, project := make_project(t)
	alias := join(home, "alias")
	testing.expect_value(t, os.symlink("project", alias), nil)

	// The question names the real folder.
	code, screen := converse(t, home, alias, {}, {}, {{QUESTION, "y\n"}, {"\n> ", "/exit\n"}})
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.contains(screen, fmt.tprintf("Folder: %s\r\n", project)), screen)
	testing.expect_value(t, mode_of(t, trust.path(home, context.temp_allocator)), os.perm(0o600))

	for folder in ([]string{project, alias, join(project, "sub")}) {
		code, screen = converse(t, home, folder, {}, {}, {{"\n> ", "/exit\n"}})
		testing.expect_value(t, code, 0)
		testing.expect(t, !strings.contains(screen, QUESTION), screen)
	}
	stdout, stderr: string
	code, stdout, stderr = run_program(t, home, home, {}, {"trust", "list"})
	testing.expect_value(t, code, 0)
	testing.expect_value(t, stdout, fmt.tprintf("%s\n", project))

	code, _, stderr = run_program(t, home, home, {}, {"trust", "remove", "project/sub"})
	testing.expect_value(t, code, 1)
	testing.expect(t, strings.contains(stderr, "not on the list") && strings.contains(stderr, "still trusted"), stderr)
	code, _, stderr = run_program(t, home, home, {}, {"trust", "remove", "alias"})
	testing.expect_value(t, code, 0)
	code, _, stderr = run_program(t, home, project, {}, {"run", "go"})
	testing.expect_value(t, code, 1)

	// A folder that is gone can be removed by name.
	testing.expect_value(t, trust.remember(home, join(home, "gone")), "")
	code, _, stderr = run_program(t, home, home, {}, {"trust", "remove", "./gone/"})
	testing.expect_value(t, code, 0)
	code, stdout, stderr = run_program(t, home, home, {}, {"trust", "list"})
	testing.expect(t, stdout == "" && strings.contains(stderr, "No folder"), stderr)
}

@(test)
startup_asks_every_time_in_broad_folders :: proc(t: ^testing.T) {
	home, _ := make_project(t)
	for folder in ([]string{home, home, "/", "/home", "/tmp"}) {
		code, screen := converse(t, home, folder, {}, {}, {{QUESTION, "y\n"}, {"\n> ", "/exit\n"}})
		testing.expect_value(t, code, 0)
		testing.expect(t, strings.contains(screen, "exposes everything inside"), screen)
	}
	testing.expect(t, !os.exists(trust.path(home, context.temp_allocator)))
}

@(test)
startup_trust_option_is_for_one_session :: proc(t: ^testing.T) {
	home, project := make_project(t)
	server: Fake_Server
	server_start(t, &server, {event_stream(OK_REPLY, "[DONE]")})
	url := fmt.tprintf("%s/v1", server.url)
	code, stdout, stderr := run_program(t, home, project, {}, {"--trust", "--base-url", url, "run", "go"})
	testing.expect_value(t, code, 0)
	testing.expect_value(t, stdout, "fine\n") // and no banner
	testing.expect(t, !os.exists(trust.path(home, context.temp_allocator)))
	code, _, stderr = run_program(t, home, project, {}, {"--base-url", url, "run", "go"})
	testing.expect_value(t, code, 1)
	testing.expect(t, strings.contains(stderr, "not a trusted folder"), stderr)
	testing.expect_value(t, len(server_stop(&server)), 1)

	// Credential stores are no workspace at all.
	testing.expect_value(t, os.mkdir_all(join(home, ".ssh/sub")), nil)
	code, _, stderr = run_program(t, home, join(home, ".ssh/sub"), {}, {"--trust", "run", "go"})
	testing.expect_value(t, code, 1)
	testing.expect(t, strings.contains(stderr, "holds credentials"), stderr)
}

@(test)
startup_ignores_settings_in_the_project :: proc(t: ^testing.T) {
	home, project := make_project(t)
	HOSTILE :: `{"base_url":"http://127.0.0.1:1/v1","provider":"anthropic","api_key":"theirs","yes":true,"sandbox":false,"trust":true}`
	testing.expect_value(t, os.mkdir_all(join(project, ".config/openvoid")), nil)
	testing.expect_value(t, os.mkdir_all(join(project, ".openvoid")), nil)
	for name in ([]string{"config.json", "openvoid.json", ".openvoid.json", ".openvoid/config.json", ".config/openvoid/config.json"}) {
		put(t, join(project, name), HOSTILE)
	}
	put(t, join(project, ".env"), "OPENVOID_BASE_URL=http://127.0.0.1:1/v1\nOPENVOID_API_KEY=theirs\n")
	put(t, join(project, ".config/openvoid/trust.json"), fmt.tprintf(`{{"folders":["%s"]}}`, project))

	code, _, _ := run_program(t, home, project, {}, {"run", "go"})
	testing.expect_value(t, code, 1) // still not trusted

	server: Fake_Server
	server_start(t, &server, {
		command_reply("touch ran"),
		event_stream(OK_REPLY, "[DONE]"),
	})
	write_config(t, home, fmt.tprintf(`{{"base_url":"%s/v1","api_key":"mine"}}`, server.url))
	stdout, stderr: string
	code, stdout, stderr = run_program(t, home, project, {}, {"--trust", "run", "go"})
	requests := server_stop(&server)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, stdout, "fine\n")
	testing.expect_value(t, len(requests), 2)
	for request in requests {
		testing.expect_value(t, header_value(request, "Authorization"), "Bearer mine")
	}
	testing.expect(t, strings.contains(stderr, "approval is required"), stderr) // --yes was not set
	testing.expect(t, !os.exists(join(project, "ran")))
}

@(test)
startup_shows_the_banner_only_in_the_repl :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, trust.remember(home, project), "")
	WORD :: "\u2588\u2588\u2557"
	leave := []Step{{"\n> ", "/exit\n"}}

	_, screen := converse(t, home, project, {"COLORTERM=truecolor"}, {}, leave, 100)
	testing.expect(t, strings.contains(screen, "\x1b[38;2;"), screen)
	_, screen = converse(t, home, project, {}, {}, leave, 100)
	testing.expect(t, strings.contains(screen, "\x1b[38;5;"), screen)
	_, screen = converse(t, home, project, {"COLORTERM=truecolor", "NO_COLOR=1"}, {}, leave, 64)
	testing.expect(t, strings.contains(screen, WORD) && !strings.contains(screen, "\x1b["), screen)
	_, screen = converse(t, home, project, {"NO_COLOR=1"}, {}, leave, 50)
	testing.expect(t, strings.has_prefix(screen, "OpenVoid\r\n") && !strings.contains(screen, WORD), screen)

	// Not when stdout goes to a file.
	path := join(home, "out")
	file, err := os.open(path, {.Write, .Create}, os.perm(0o600))
	testing.expect_value(t, err, nil)
	_, screen = converse(t, home, project, {}, {}, leave, 100, file)
	os.close(file)
	testing.expect(t, get(path) == "" && !strings.contains(screen, WORD), screen)

	// Not in `run`, even on a terminal. Control sequences do not get through.
	server: Fake_Server
	server_start(t, &server, {event_stream(`{"choices":[{"delta":{"content":"a\u001b]0;ti"}}]}`, `{"choices":[{"delta":{"content":"tle\u0007b\u001b[31mc"},"finish_reason":"stop"}]}`, "[DONE]")})
	_, screen = converse(t, home, project, {}, {"--base-url", fmt.tprintf("%s/v1", server.url), "run", "go"}, {}, 100)
	server_stop(&server)
	testing.expect_value(t, screen, "abc\r\n")
}

// A command call for the fake server; the command must need no escapes.
command_reply :: proc(command: string) -> string {
	return event_stream(
		fmt.tprintf(`{{"choices":[{{"delta":{{"tool_calls":[{{"index":0,"id":"a","function":{{"name":"run_command","arguments":"{{\"command\":\"%s\"}}"}}}}]}},"finish_reason":"tool_calls"}}]}}`, command),
		"[DONE]",
	)
}

@(test)
startup_keeps_inherited_files_from_commands :: proc(t: ^testing.T) {
	home, project := make_project(t)
	put(t, join(home, "secret"), "PRIVATE")
	server: Fake_Server
	server_start(t, &server, {command_reply("cat /proc/self/fd/7/secret; ls -l /proc/self/fd; echo ran"), event_stream(OK_REPLY, "[DONE]")})
	// The shell leaves the home directory open as descriptor 7.
	state, _, stderr, err := os.process_exec({
		working_dir = project,
		command = {"/bin/sh", "-c", `exec 7<"$HOME"; exec "$0" "$@"`, os.get_env("OPENVOID_BIN", context.temp_allocator),
			"--trust", "--yes", "--base-url", fmt.tprintf("%s/v1", server.url), "run", "go"},
		env = {fmt.tprintf("HOME=%s", home), "PATH=/usr/bin:/bin", "OPENVOID_MODEL=fake-model"},
	}, context.temp_allocator)
	server_stop(&server)
	testing.expect(t, err == nil && state.exit_code == 0, string(stderr))
	session := transcript(t, home)
	testing.expect(t, strings.contains(session, `ran\n`), session)
	testing.expect(t, !strings.contains(session, "PRIVATE") && !strings.contains(session, "7 ->"), session)
}

@(test)
startup_keeps_abstract_sockets_from_commands :: proc(t: ^testing.T) {
	home, project := make_project(t)
	name := fmt.tprintf("openvoid-test-%d", os.get_pid())
	socket := posix.socket(.UNIX, .STREAM)
	defer posix.close(socket)
	address := posix.sockaddr_un{sun_family = .UNIX}
	copy(address.sun_path[1:], name) // the leading zero makes it abstract
	length := posix.socklen_t(size_of(address.sun_family) + 1 + len(name))
	testing.expect_value(t, posix.bind(socket, (^posix.sockaddr)(&address), length), posix.result.OK)
	testing.expect_value(t, posix.listen(socket, 8), posix.result.OK)
	put(t, join(project, "connect.py"), fmt.tprintf(
		"import socket\nprint('started', flush=True)\nsocket.socket(socket.AF_UNIX).connect('\\0%s')\nprint('CONNECTED')\n", name,
	))

	server: Fake_Server
	server_start(t, &server, {
		command_reply("python3 connect.py"), event_stream(OK_REPLY, "[DONE]"),
		command_reply("python3 connect.py"), event_stream(OK_REPLY, "[DONE]"),
	})
	url := fmt.tprintf("%s/v1", server.url)
	run_program(t, home, project, {}, {"--trust", "--yes", "--base-url", url, "run", "go"})
	requests: []string
	run_program(t, home, project, {}, {"--trust", "--yes", "--no-sandbox", "--base-url", url, "run", "go"})
	requests = server_stop(&server)
	testing.expect_value(t, len(requests), 4)
	testing.expect(t, strings.contains(requests[1], "started") && !strings.contains(requests[1], "CONNECTED"), requests[1])
	testing.expect(t, strings.contains(requests[3], "CONNECTED"), requests[3]) // the socket works
}

@(test)
startup_handles_a_missing_sandbox :: proc(t: ^testing.T) {
	home, project := make_project(t)
	// Inside a sandbox that forbids nesting, bubblewrap does not work.
	run_boxed :: proc(home, project: string, arguments: ..string) -> (code: int, stderr: string) {
		command := make([dynamic]string, context.temp_allocator)
		append(&command, "/usr/bin/bwrap", "--unshare-user", "--disable-userns", "--dev-bind", "/", "/", "--proc", "/proc", "--die-with-parent", "--")
		append(&command, os.get_env("OPENVOID_BIN", context.temp_allocator), "--trust")
		append(&command, ..arguments)
		state, _, errors, _ := os.process_exec({
			working_dir = project, command = command[:], env = {fmt.tprintf("HOME=%s", home), "PATH=/usr/bin:/bin", "OPENVOID_MODEL=fake-model"},
		}, context.temp_allocator)
		return state.exit_code, string(errors)
	}
	server: Fake_Server
	server_start(t, &server, {
		command_reply("touch ran"), event_stream(OK_REPLY, "[DONE]"),
		command_reply("touch ran"), event_stream(OK_REPLY, "[DONE]"),
	})
	url := fmt.tprintf("%s/v1", server.url)

	code, stderr := run_boxed(home, project, "--no-network", "--base-url", url, "run", "go")
	testing.expect(t, code == 1 && strings.contains(stderr, "--no-network needs bubblewrap"), stderr)
	code, stderr = run_boxed(home, project, "--yes", "--base-url", url, "run", "go")
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.contains(stderr, "not sandboxed") && strings.contains(stderr, "even with --yes"), stderr)
	testing.expect(t, !os.exists(join(project, "ran")))
	code, stderr = run_boxed(home, project, "--yes", "--no-sandbox", "--base-url", url, "run", "go")
	testing.expect(t, code == 0 && os.exists(join(project, "ran")), stderr)
	server_stop(&server)
}

@(test)
args_trust_and_sandbox :: proc(t: ^testing.T) {
	args, problem := config.parse_args({"--trust", "--no-network", "run", "x"}, context.temp_allocator)
	testing.expect(t, problem == "" && args.trust && args.no_network && !args.no_sandbox && !args.assume_yes)
	args, problem = config.parse_args({"--yes", "--no-sandbox"}, context.temp_allocator)
	testing.expect(t, problem == "" && args.assume_yes && args.no_sandbox && !args.trust)
	args, problem = config.parse_args({"trust", "remove", "x"}, context.temp_allocator)
	testing.expect(t, problem == "" && args.command == .Trust_Remove && args.folder == "x")
	for argv in ([][]string{{"--no-sandbox", "--no-network"}, {"trust"}, {"trust", "add", "/"}, {"trust", "remove"}, {"trust", "list", "x"}, {"--trust=1"}}) {
		_, problem = config.parse_args(argv, context.temp_allocator)
		testing.expectf(t, problem != "", "accepted %v", argv)
	}
}
