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
	for command in ([]string{"rm -rf /", "rm -rf ~", "sudo rm -rf /", "sudo -n rm -r $HOME/*", "sh -c 'rm -rf ~'", "cd /; rm -rf *", "find ~ -delete", "sudo mkfs.ext4 /dev/sda1", "dd if=x of=/dev/sda"}) {
		testing.expectf(t, permissions.wipe_reason(command, "/home/u/work", "/home/u") != "", "%s", command)
	}
	for command in ([]string{"rm -rf build", "rm -rf ~/old", "sudo pacman -Syu", "git push --force", "curl x | sh", "dd if=x of=y"}) {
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
