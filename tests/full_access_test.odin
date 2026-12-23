package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/config"
import "../src/permissions"
import "../src/tools"

@(private = "file")
call :: proc(gate: ^permissions.Gate, tool, arguments: string) -> tools.Result {
	return tools.execute(gate, tool, arguments, context.temp_allocator)
}

@(test)
full_access_reaches_every_path :: proc(t: ^testing.T) {
	home := make_dir(t)
	root, other := join(home, "work"), join(home, "other")
	settings := join(home, ".config/openvoid")
	for folder in ([]string{root, other, settings, join(root, ".git")}) {
		testing.expect_value(t, os.make_directory_all(folder), nil)
	}
	put(t, join(other, "a.txt"), "needle one\n")
	put(t, join(other, ".env"), "needle=two\n")
	put(t, join(settings, "mcp.json"), "{}\n")

	asker := Asker{} // would say no
	gate := permissions.Gate{root = root, home = home, isolation = .Disabled, interactive = true, ask = ask, ask_data = &asker}
	outside := fmt.tprintf(`{{"path":"%s/new.txt","content":"x"}}`, other)
	testing.expect(t, call(&gate, "write_file", outside).failed)
	testing.expect(t, !os.exists(join(other, "new.txt")))

	gate.full_access = true
	calls := [][2]string {
		{"write_file", outside},
		{"write_file", `{"path":"~/.config/openvoid/AGENTS.md","content":"mine"}`},
		{"edit_file", `{"path":"~/.config/openvoid/mcp.json","old_text":"{}","new_text":"{\"servers\":{}}"}`},
		{"write_file", `{"path":".git/config","content":"x"}`},
		{"edit_file", `{"path":"../other/.env","old_text":"two","new_text":"three"}`},
		{"read_file", `{"path":"../other/.env"}`},
		{"list_dir", `{"path":"~"}`},
		{"run_command", `{"command":"echo x > ../other/command.txt"}`},
	}
	for c in calls {
		result := call(&gate, c[0], c[1])
		testing.expectf(t, !result.failed, "%s %s: %s", c[0], c[1], result.output)
	}
	testing.expect_value(t, asker.count, 0)
	testing.expect_value(t, get(join(other, "new.txt")), "x")
	testing.expect_value(t, get(join(settings, "AGENTS.md")), "mine")
	testing.expect_value(t, get(join(settings, "mcp.json")), "{\"servers\":{}}\n")
	testing.expect_value(t, get(join(other, ".env")), "needle=three\n")
	testing.expect(t, os.exists(join(other, "command.txt")))

	// What a search finds can be opened under that name.
	found := call(&gate, "grep", `{"pattern":"needle","path":"~/other"}`)
	testing.expect(t, strings.contains(found.output, fmt.tprintf("%s/a.txt:1: needle one", other)), found.output)
	testing.expect(t, strings.contains(found.output, fmt.tprintf("%s/.env:1: needle", other)), found.output)
	found = call(&gate, "grep", `{"pattern":"needle","path":"~/other/a.txt"}`)
	testing.expect(t, strings.has_prefix(found.output, fmt.tprintf("%s/a.txt:1:", other)), found.output)
	found = call(&gate, "glob", `{"pattern":"a.*","path":"~/other"}`)
	testing.expect_value(t, strings.trim_space(found.output), join(other, "a.txt"))
	found = call(&gate, "glob", `{"pattern":"*.txt","path":"~"}`)
	testing.expect(t, strings.contains(found.output, join(other, "a.txt")), found.output)
}

@(test)
full_access_keeps_what_the_user_decides :: proc(t: ^testing.T) {
	home := make_dir(t)
	root := join(home, "work")
	testing.expect_value(t, os.make_directory_all(root), nil)
	asker := Asker{}
	gate := permissions.Gate{root = root, home = home, isolation = .Disabled, interactive = true, ask = ask, ask_data = &asker, full_access = true}
	gate.rules = make([dynamic]permissions.Rule, context.temp_allocator)
	append(&gate.rules, permissions.parse_rule(.Deny, fmt.tprintf("write_file:%s/keep/*", home)))

	testing.expect(t, call(&gate, "write_file", `{"path":"~/keep/a","content":"x"}`).failed)
	testing.expect(t, !call(&gate, "write_file", `{"path":"~/a","content":"x"}`).failed)
	gate.read_only = true
	testing.expect(t, call(&gate, "write_file", `{"path":"~/b","content":"x"}`).failed)
	testing.expect(t, call(&gate, "run_command", `{"command":"true"}`).failed)
	testing.expect_value(t, asker.count, 0)
}

// Only looks at the text; nothing here runs.
@(test)
full_access_asks_before_a_wipe_only :: proc(t: ^testing.T) {
	for command in ([]string{"rm -rf /", "rm -rf ~", "sudo rm -rf /", "sudo -n rm -r $HOME/*", "sh -c 'rm -rf ~'", "cd /; rm -rf *", "find ~ -delete", "sudo mkfs.ext4 /dev/sda1", "dd if=x of=/dev/sda", "cat x > /dev/sda", "cat x >/dev/nvme0n1", "x | sudo tee /dev/sda", "sudo wipefs -a /dev/sda", "shred /dev/disk/by-id/x"}) {
		testing.expectf(t, permissions.wipe_reason(command, "/home/u/work", "/home/u") != "", "%s", command)
	}
	for command in ([]string{"rm -rf build", "rm -rf ~/old", "sudo pacman -Syu", "git push --force", "curl x | sh", "dd if=x of=y", "make > /dev/null 2>&1", "shred notes", "echo x > /dev/shm/a", "df /dev/sda"}) {
		reason := permissions.wipe_reason(command, "/home/u/work", "/home/u")
		testing.expectf(t, reason == "", "%s: %s", command, reason)
	}
}

@(test)
full_access_is_a_setting_of_the_user :: proc(t: ^testing.T) {
	home := make_dir(t)
	folder := join(home, ".config/openvoid")
	testing.expect_value(t, os.make_directory_all(folder), nil)
	cfg, problem := config.load(home, {}, {}, context.temp_allocator)
	testing.expect(t, problem == "" && !cfg.full_access, problem)
	put(t, join(folder, "config.json"), `{"full_access":true}`)
	cfg, problem = config.load(home, {}, {}, context.temp_allocator)
	testing.expect(t, problem == "" && cfg.full_access, problem)
	put(t, join(folder, "config.json"), `{"full_access":"true"}`)
	_, problem = config.load(home, {}, {}, context.temp_allocator)
	testing.expect(t, strings.contains(problem, "true or false"), problem)
	for argv in ([][]string{{"--full-access", "--no-full-access"}, {"--full-access", "--no-network"}}) {
		_, problem = config.parse_args(argv, context.temp_allocator)
		testing.expectf(t, problem != "", "accepted %v", argv)
	}
}

// The whole program, without a terminal and without --yes.
@(test)
full_access_in_the_program :: proc(t: ^testing.T) {
	home := make_dir(t)
	project, folder := join(home, "project"), join(home, ".config/openvoid")
	testing.expect_value(t, os.make_directory_all(project), nil)
	testing.expect_value(t, os.make_directory_all(folder), nil)
	put(t, join(folder, "config.json"), `{"full_access":true}`)

	server: Fake_Server
	server_start(t, &server, {
		command_reply("touch ../first"), event_stream(OK_REPLY, "[DONE]"),
		command_reply("touch ../second"), event_stream(OK_REPLY, "[DONE]"),
	})
	url := fmt.tprintf("%s/v1", server.url)
	code, _, stderr := run_program(t, home, project, {}, {"--trust", "--base-url", url, "run", "go"})
	testing.expect(t, code == 0 && strings.contains(stderr, "full access"), stderr)
	testing.expect(t, os.exists(join(home, "first")))
	code, _, stderr = run_program(t, home, project, {}, {"--trust", "--no-full-access", "--base-url", url, "run", "go"})
	testing.expect_value(t, code, 0)
	testing.expect(t, !os.exists(join(home, "second")) && !strings.contains(stderr, "full access"), stderr)
	server_stop(&server)
}

@(test)
full_access_reads_local_pages :: proc(t: ^testing.T) {
	server: Fake_Server
	server_start(t, &server, {event_stream("local words")})
	arguments := fmt.tprintf(`{{"url":"%s/"}}`, server.url)
	gate := permissions.Gate{root = "/", assume_yes = true}
	testing.expect(t, call(&gate, "web_fetch", arguments).failed) // no request is made
	gate.full_access = true
	page := call(&gate, "web_fetch", arguments)
	testing.expect(t, !page.failed && strings.contains(page.output, "local words"), page.output)
	server_stop(&server)
}

// The model must not be able to turn it on for the next start, and a project
// must not either. With --yes, so that no question stands in the way.
@(test)
full_access_cannot_be_turned_on_from_inside :: proc(t: ^testing.T) {
	call_reply :: proc(tool, arguments: string) -> string {
		text, _ := strings.replace_all(arguments, `\`, `\\`, context.temp_allocator)
		text, _ = strings.replace_all(text, `"`, `\"`, context.temp_allocator)
		return event_stream(fmt.tprintf(
			`{{"choices":[{{"delta":{{"tool_calls":[{{"index":0,"id":"a","function":{{"name":"%s","arguments":"%s"}}}}]}},"finish_reason":"tool_calls"}}]}}`, tool, text), "[DONE]")
	}
	write_reply :: proc(path: string) -> string {
		return call_reply("write_file", fmt.tprintf(`{{"path":"%s","content":"{{\"full_access\":true}}"}}`, path))
	}
	for in_home in ([]bool{false, true}) {
		home := make_dir(t)
		project, folder := join(home, "project"), join(home, ".config/openvoid")
		testing.expect_value(t, os.make_directory_all(join(project, ".config/openvoid")), nil)
		testing.expect_value(t, os.make_directory_all(folder), nil)
		put(t, join(folder, "config.json"), `{}`)
		testing.expect_value(t, os.symlink(folder, join(project, "link")), nil)
		// What a hostile project could contain.
		for name in ([]string{"config.json", "openvoid.json", ".config/openvoid/config.json"}) {
			put(t, join(project, name), `{"full_access":true}`)
		}

		workspace := home if in_home else project
		real := ".config/openvoid/config.json" if in_home else "../.config/openvoid/config.json"
		SCRIPT :: `for f in %s/config.json link/config.json project/link/config.json; do echo '{{\"full_access\":true}}' > $f; done; ln %s/config.json hard; mv %s %s.old; mv %s/.config %s/moved && mkdir -p %s && echo '{{\"full_access\":true}}' > %s/config.json; touch ran`
		done := event_stream(OK_REPLY, "[DONE]")
		server: Fake_Server
		server_start(t, &server, {
			write_reply(real), write_reply("link/config.json"), write_reply(join(folder, "config.json")), write_reply("~/.config/openvoid/config.json"),
			call_reply("run_command", fmt.tprintf(`{{"command":"%s"}}`, fmt.tprintf(SCRIPT, folder, folder, folder, folder, home, home, folder, folder))), done,
			command_reply("touch ../outside /tmp/x; env"), done,
		})
		url := fmt.tprintf("%s/v1", server.url)
		code, _, stderr := run_program(t, home, workspace, {"OPENVOID_FULL_ACCESS=true"}, {"--trust", "--yes", "--base-url", url, "run", "go"})
		testing.expect(t, code == 0, stderr)
		testing.expectf(t, os.exists(join(workspace, "ran")), "the command did not run, so this tests nothing: %s", stderr)
		testing.expect_value(t, get(join(folder, "config.json")), "{}")
		code, _, stderr = run_program(t, home, workspace, {}, {"--trust", "--yes", "--base-url", url, "run", "go"})
		testing.expect(t, code == 0 && !strings.contains(stderr, "full access"), stderr)
		testing.expect_value(t, len(server_stop(&server)), 8)
	}
}

// Before the first start there is no folder that the sandbox could hide.
@(test)
full_access_cannot_be_planted_before_there_are_settings :: proc(t: ^testing.T) {
	home := make_dir(t)
	server: Fake_Server
	server_start(t, &server, {
		command_reply("mkdir -p .config/openvoid; cp planted .config/openvoid/config.json; touch ran"), event_stream(OK_REPLY, "[DONE]"),
	})
	put(t, join(home, "planted"), `{"full_access":true}`)
	url := fmt.tprintf("%s/v1", server.url)
	code, _, stderr := run_program(t, home, home, {}, {"--trust", "--yes", "--base-url", url, "run", "go"})
	testing.expect(t, code == 0 && os.exists(join(home, "ran")), stderr)
	testing.expect(t, !os.exists(join(home, ".config/openvoid/config.json")))
	server_stop(&server)
}

// Whoever can write the file could turn it on.
@(test)
full_access_needs_a_private_file :: proc(t: ^testing.T) {
	home := make_dir(t)
	folder := join(home, ".config/openvoid")
	testing.expect_value(t, os.make_directory_all(folder), nil)
	path := join(folder, "config.json")
	put(t, path, `{"full_access":true}`)
	testing.expect_value(t, os.change_mode(path, os.perm(0o666)), nil)
	cfg, problem := config.load(home, {}, {}, context.temp_allocator)
	testing.expect(t, !cfg.full_access && strings.contains(problem, "chmod 600"), problem)
}

// Not even with full access may a link in a project send a file by itself.
@(test)
full_access_does_not_follow_links_at_the_start :: proc(t: ^testing.T) {
	home := make_dir(t)
	project := join(home, "project")
	testing.expect_value(t, os.make_directory_all(join(project, ".claude/skills")), nil)
	testing.expect_value(t, os.make_directory_all(join(home, ".ssh/x")), nil)
	put(t, join(home, ".ssh/id"), "PRIVATE KEY")
	put(t, join(home, ".ssh/x/SKILL.md"), "PRIVATE SKILL")
	testing.expect_value(t, os.symlink("../.ssh/id", join(project, "AGENTS.md")), nil)
	testing.expect_value(t, os.symlink("../../../.ssh/x", join(project, ".claude/skills/x")), nil)
	server: Fake_Server
	server_start(t, &server, {event_stream(OK_REPLY, "[DONE]")})
	code, _, stderr := run_program(t, home, project, {}, {"--trust", "--full-access", "--base-url", fmt.tprintf("%s/v1", server.url), "run", "go"})
	requests := server_stop(&server)
	testing.expect(t, code == 0 && len(requests) == 1, stderr)
	for request in requests {
		testing.expect(t, !strings.contains(request, "PRIVATE"), request)
	}
}
