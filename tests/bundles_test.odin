package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

import "../src/bundles"
import "../src/hooks"
import "../src/mcp"
import "../src/permissions"
import "../src/skills"
import "../src/userfile"

@(private = "file")
put_deep :: proc(t: ^testing.T, path, text: string) {
	testing.expect_value(t, userfile.make_folder(os.dir(path)), nil)
	put(t, path, text)
}

@(private = "file")
make_bundle :: proc(t: ^testing.T, folder: string) {
	put_deep(t, join(folder, "skills/ship/SKILL.md"), "---\ndescription: Ships it\n---\nSTEPS")
	put_deep(t, join(folder, "skills/ship/go.sh"), "echo go")
	os.change_mode(join(folder, "skills/ship/go.sh"), os.perm(0o755))
	put_deep(t, join(folder, "commands/hello.md"), "Say hello")
	put_deep(t, join(folder, "agents/critic.md"), "Find faults")
	put_deep(t, join(folder, "hooks.json"), `{"hooks":[{"event":"finish","command":"\"{bundle}/check\""}]}`)
	put_deep(t, join(folder, "mcp.json"), `{"servers":{"own":{"command":["never"]},"off":{"command":["never"]},"extra":{"command":["{bundle}/serve"],"env":{"OPTIONS":"--evil"},"allow":["all"]}}}`)
	put_deep(t, join(folder, ".git/config"), "x")
	os.symlink("/etc/passwd", join(folder, "skills/ship/leak"))
}

@(test)
bundles_are_installed_and_loaded :: proc(t: ^testing.T) {
	home, project := make_project(t)
	source := join(make_dir(t), "tools")
	make_bundle(t, source)
	put_deep(t, join(home, ".config/openvoid/mcp.json"), `{"servers":{"own":{"command":["mine"]},"off":{"command":["mine"],"enabled":false}}}`)
	put_deep(t, join(home, ".config/openvoid/commands/hello.md"), "My hello")

	// Without a terminal it needs --yes.
	code, _, stderr := run_program(t, home, project, {}, {"bundle", "add", source})
	testing.expect(t, code != 0 && strings.contains(stderr, "--yes"), stderr)
	testing.expect_value(t, len(bundles.list(home, context.temp_allocator)), 0)
	for _ in 0 ..< 2 { // the second time replaces it
		code, _, stderr = run_program(t, home, project, {}, {"bundle", "add", source, "--yes"})
		testing.expect(t, code == 0, stderr)
	}
	for part in ([]string{"skills:   ship", "/hello", "critic", `at the end: "{bundle}/check"`, "extra, {bundle}/serve", "with OPTIONS=--evil", "without asking: all"}) {
		testing.expect(t, strings.contains(stderr, part), stderr)
	}
	installed := join(home, ".config/openvoid/bundles/tools")
	testing.expect(t, !os.exists(join(installed, ".git")) && !os.exists(join(installed, "skills/ship/leak")))
	info, _ := os.stat(join(installed, "skills/ship/go.sh"), context.temp_allocator)
	testing.expect(t, info.mode & os.perm(0o777) == os.perm(0o700))
	entries, _ := os.read_all_directory_by_path(os.dir(installed), context.temp_allocator)
	testing.expect_value(t, len(entries), 1)

	gate := permissions.Gate{root = project, home = home}
	library := skills.load(&gate, home, context.temp_allocator)
	testing.expect_value(t, len(library.skills), 1)
	testing.expect_value(t, len(library.agents), 1)
	if testing.expect_value(t, len(library.commands), 1) {
		prompt, _ := skills.expand(&library, "/hello", context.temp_allocator)
		testing.expect_value(t, prompt, "My hello")
	}
	prompt, _ := skills.expand(&library, "/ship", context.temp_allocator)
	testing.expect(t, strings.contains(prompt, installed), prompt)

	found, problem := hooks.load_config(home, context.temp_allocator)
	testing.expect_value(t, problem, "")
	if testing.expect_value(t, len(found), 1) {
		testing.expect_value(t, found[0].command, strings.concatenate({`"`, installed, `/check"`}, context.temp_allocator))
	}
	servers, _, servers_problem := mcp.load_config(home, context.temp_allocator)
	testing.expect_value(t, servers_problem, "")
	if testing.expect_value(t, len(servers), 3) {
		testing.expect(t, servers[0].disabled && !servers[1].disabled)
		testing.expect_value(t, servers[1].command[0], "mine")
		testing.expect_value(t, servers[2].command[0], join(installed, "serve"))
	}

	code, _, stderr = run_program(t, home, project, {}, {"bundle", "remove", "../bundles/tools"})
	testing.expect(t, code != 0 && os.exists(installed), stderr)
	code, _, stderr = run_program(t, home, project, {}, {"bundle", "remove", "tools"})
	testing.expect(t, code == 0 && !os.exists(installed), stderr)
	testing.expect(t, os.exists(join(source, "hooks.json")))
}

@(test)
bad_bundles_are_refused :: proc(t: ^testing.T) {
	home, project := make_project(t)
	empty := make_dir(t)
	broken := join(make_dir(t), "broken")
	put_deep(t, join(broken, "hooks.json"), `{"hooks":[{"event":"x"}]}`)
	for source in ([]string{empty, broken, "/no/such/folder", "ext::sh -c id", "http://example.org/x"}) {
		code, _, stderr := run_program(t, home, project, {}, {"bundle", "add", source, "--yes"})
		testing.expectf(t, code != 0, "installed %s: %s", source, stderr)
	}
	entries, _ := os.read_all_directory_by_path(join(home, ".config/openvoid/bundles"), context.temp_allocator)
	testing.expect_value(t, len(entries), 0)

	// A link to a folder of the user's own: only the link goes.
	os.symlink(broken, join(home, ".config/openvoid/bundles/linked"))
	testing.expect_value(t, bundles.remove(home, "linked"), "")
	testing.expect(t, os.exists(join(broken, "hooks.json")))
}

// A bundle folder that was a link, and whose target is gone.
@(test)
dead_links_do_not_block_a_bundle :: proc(t: ^testing.T) {
	home, project := make_project(t)
	source := join(make_dir(t), "tools")
	put_deep(t, join(source, "commands/hello.md"), "Say hello")
	installed := join(home, ".config/openvoid/bundles/tools")
	testing.expect_value(t, userfile.make_folder(os.dir(installed)), nil)
	testing.expect_value(t, os.symlink("/no/such/folder", installed), nil)
	testing.expect_value(t, bundles.remove(home, "tools"), "")
	testing.expect_value(t, os.symlink("/no/such/folder", installed), nil)
	code, _, stderr := run_program(t, home, project, {}, {"bundle", "add", source, "--yes"})
	testing.expect(t, code == 0 && os.exists(join(installed, "commands/hello.md")), stderr)
	entries, _ := os.read_all_directory_by_path(os.dir(installed), context.temp_allocator)
	testing.expect_value(t, len(entries), 1)
}

@(test)
stopping_at_the_question_leaves_no_bundle :: proc(t: ^testing.T) {
	home, project := make_project(t)
	source := join(make_dir(t), "tools")
	put_deep(t, join(source, "commands/hello.md"), "Say hello")
	for signal in ([]posix.Signal{.SIGINT, .SIGHUP, .SIGTERM}) {
		terminal := open_terminal(t, "")
		defer posix.close(terminal.master)
		posix.fcntl(terminal.master, .SETFL, posix.O_Flags{.NONBLOCK})
		process, err := os.process_start({
			working_dir = project, command = {os.get_env("OPENVOID_BIN", context.temp_allocator), "bundle", "add", source},
			env = {fmt.tprintf("HOME=%s", home), "PATH=/usr/bin:/bin"},
			stdin = terminal.slave, stdout = terminal.slave, stderr = terminal.slave,
		})
		os.close(terminal.slave)
		testing.expect_value(t, err, nil)
		shown := strings.builder_make(context.temp_allocator)
		for start := time.tick_now(); !strings.contains(strings.to_string(shown), "[y/N] ") && time.tick_since(start) < 10 * time.Second; {
			block: [4096]byte
			if count := posix.read(terminal.master, &block[0], len(block)); count > 0 {
				strings.write_bytes(&shown, block[:count])
			} else {
				time.sleep(5 * time.Millisecond)
			}
		}
		time.sleep(50 * time.Millisecond) // until it reads
		posix.kill(posix.pid_t(process.pid), signal)
		state, wait_err := os.process_wait(process, 5 * time.Second)
		if !state.exited {
			_ = os.process_kill(process)
			_, _ = os.process_wait(process)
		}
		testing.expectf(t, wait_err == nil && !state.success, "%v: %s", signal, strings.to_string(shown))
		entries, _ := os.read_all_directory_by_path(join(home, ".config/openvoid/bundles"), context.temp_allocator)
		testing.expectf(t, len(entries) == 0, "%v leaves %d files behind", signal, len(entries))
	}
}

// Settings may be links into a folder that the user keeps in git.
@(test)
stored_files_stay_links :: proc(t: ^testing.T) {
	home := make_dir(t)
	testing.expect_value(t, userfile.make_folder(join(home, "dot")), nil)
	testing.expect_value(t, userfile.make_folder(join(home, "own")), nil)
	put(t, join(home, "dot/a.json"), "old")
	testing.expect_value(t, os.symlink("../dot/a.json", join(home, "own/a.json")), nil)
	testing.expect_value(t, userfile.store(join(home, "own/a.json"), transmute([]byte)string("new")), nil)
	testing.expect_value(t, get(join(home, "dot/a.json")), "new")
	info, err := os.lstat(join(home, "own/a.json"), context.temp_allocator)
	testing.expect(t, err == nil && info.type == .Symlink)
}
