package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

import "../src/credentials"
import "../src/permissions"

mode_of :: proc(t: ^testing.T, path: string) -> os.Permissions {
	info, err := os.stat(path, context.temp_allocator)
	testing.expect_value(t, err, nil)
	return info.mode
}

@(test)
credentials_are_private :: proc(t: ^testing.T) {
	home := make_dir(t)
	path := credentials.path(home, context.temp_allocator)

	key, problem := credentials.load(home, context.temp_allocator)
	testing.expect_value(t, key, "")
	testing.expect_value(t, problem, "")

	testing.expect_value(t, credentials.store(home, FAKE_KEY), nil)
	testing.expect_value(t, mode_of(t, path), os.perm(0o600))
	testing.expect_value(t, mode_of(t, os.dir(path)), os.perm(0o700))
	key, problem = credentials.load(home, context.temp_allocator)
	testing.expect_value(t, key, FAKE_KEY)
	testing.expect_value(t, problem, "")

	// Storing again repairs loose permissions and leaves nothing behind.
	testing.expect_value(t, os.change_mode(path, os.perm(0o644)), nil)
	testing.expect_value(t, os.change_mode(os.dir(path), os.perm(0o755)), nil)
	key, problem = credentials.load(home, context.temp_allocator)
	testing.expect_value(t, key, FAKE_KEY) // still known, to be redacted
	testing.expect(t, strings.contains(problem, "chmod 600"), problem)
	testing.expect(t, !strings.contains(problem, FAKE_KEY))
	testing.expect_value(t, credentials.store(home, "second"), nil)
	testing.expect_value(t, mode_of(t, path), os.perm(0o600))
	testing.expect_value(t, mode_of(t, os.dir(path)), os.perm(0o700))
	entries, _ := os.read_all_directory_by_path(os.dir(path), context.temp_allocator)
	testing.expect_value(t, len(entries), 1)

	existed, err := credentials.remove(home)
	testing.expect(t, existed && err == nil)
	testing.expect(t, !os.exists(path))
	existed, err = credentials.remove(home)
	testing.expect(t, !existed && err == nil)
}

@(test)
credentials_reject_damage :: proc(t: ^testing.T) {
	home := make_dir(t)
	testing.expect_value(t, credentials.store(home, "x"), nil)
	path := credentials.path(home, context.temp_allocator)
	for content in ([]string{"", "{", `{}`, `{"anthropic":""}`, `{"anthropic":1}`, `{"anthropic":"a\r\nX-Other: 1"}`}) {
		put(t, path, content)
		key, problem := credentials.load(home, context.temp_allocator)
		testing.expectf(t, key == "" && problem != "", "accepted %q", content)
	}
}

@(test)
credentials_file_is_off_limits_for_tools :: proc(t: ^testing.T) {
	home := make_dir(t)
	path := credentials.path(home, context.temp_allocator)
	put(t, join(home, "plain"), "ok")
	// The home directory itself is the workspace, reached through a link.
	alias := fmt.tprintf("%s-alias", home)
	testing.expect_value(t, os.symlink(home, alias), nil)

	for spelling in ([]string{home, alias}) {
		gate := permissions.Gate{root = home, assume_yes = true, credentials = credentials.path(spelling, context.temp_allocator)}

		// It cannot be planted either.
		result := run_tool(&gate, "write_file", `{"path":".config/openvoid/credentials.json","content":"x"}`)
		testing.expect(t, result.failed && strings.contains(result.output, "credentials"), result.output)
		testing.expect(t, !os.exists(path))

		testing.expect_value(t, credentials.store(home, FAKE_KEY), nil)
		testing.expect_value(t, os.symlink(path, join(home, "soft")), nil)
		testing.expect_value(t, os.link(path, join(home, "hard")), nil)
		for name in ([]string{".config/openvoid/credentials.json", ".config/../.config/openvoid/./credentials.json", "soft", "hard", path}) {
			result = run_tool(&gate, "read_file", fmt.tprintf(`{{"path":"%s"}}`, name))
			testing.expectf(t, result.failed && strings.contains(result.output, "credentials"), "read %s: %s", name, result.output)
			result = run_tool(&gate, "write_file", fmt.tprintf(`{{"path":"%s","content":"x"}}`, name))
			testing.expectf(t, result.failed && strings.contains(result.output, "credentials"), "write %s: %s", name, result.output)
		}
		key, _ := credentials.load(home, context.temp_allocator)
		testing.expect_value(t, key, FAKE_KEY)
		testing.expect_value(t, run_tool(&gate, "read_file", `{"path":"plain"}`).output, "ok")

		credentials.remove(home)
		os.remove(join(home, "soft"))
		os.remove(join(home, "hard"))
	}
}

Terminal :: struct {
	master: posix.FD,
	slave:  ^os.File,
	typed:  string,
}

open_terminal :: proc(t: ^testing.T, typed: string) -> (terminal: Terminal) {
	terminal.master = posix.posix_openpt({.RDWR, .NOCTTY})
	testing.expect(t, posix.grantpt(terminal.master) == .OK && posix.unlockpt(terminal.master) == .OK)
	slave := posix.open(posix.ptsname(terminal.master), {.RDWR, .NOCTTY})
	testing.expect(t, terminal.master >= 0 && slave >= 0)
	terminal.slave = os.new_file(uintptr(slave), "terminal")
	terminal.typed = typed
	return
}

has_echo :: proc(terminal: ^Terminal) -> bool {
	settings: posix.termios
	posix.tcgetattr(posix.FD(os.fd(terminal.slave)), &settings)
	return .ECHO in settings.c_lflag
}

// Types once echo is off, or after two seconds if that never happens.
type_when_quiet :: proc(terminal: ^Terminal) {
	for _ in 0 ..< 200 {
		if !has_echo(terminal) {
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	// The prompt follows shortly after echo goes off.
	time.sleep(50 * time.Millisecond)
	posix.write(terminal.master, raw_data(terminal.typed), len(terminal.typed))
}

// Everything the terminal displayed so far.
displayed :: proc(terminal: ^Terminal) -> string {
	posix.fcntl(terminal.master, .SETFL, posix.O_Flags{.NONBLOCK})
	buffer := make([]byte, 4096, context.temp_allocator)
	count := posix.read(terminal.master, raw_data(buffer), len(buffer))
	return string(buffer[:max(count, 0)])
}

@(test)
secret_prompt_does_not_echo :: proc(t: ^testing.T) {
	terminal := open_terminal(t, "  " + FAKE_KEY + " \nsecond line\n")
	defer posix.close(terminal.master)
	defer os.close(terminal.slave)
	testing.expect(t, has_echo(&terminal))

	typist := thread.create_and_start_with_poly_data(&terminal, type_when_quiet)
	secret, ok := credentials.read_secret(terminal.slave, terminal.slave, "Key: ", context.temp_allocator)
	thread.join(typist)
	thread.destroy(typist)

	testing.expect(t, ok)
	testing.expect_value(t, secret, FAKE_KEY)
	testing.expect_value(t, displayed(&terminal), "Key: \r\n")
	testing.expect(t, has_echo(&terminal), "echo was not restored")
}

@(test)
secret_prompt_needs_a_terminal :: proc(t: ^testing.T) {
	path := join(make_dir(t), "input")
	put(t, path, FAKE_KEY + "\n")
	file, err := os.open(path)
	testing.expect_value(t, err, nil)
	defer os.close(file)
	secret, ok := credentials.read_secret(file, file, "Key: ", context.temp_allocator)
	testing.expect(t, !ok && secret == "")
}
