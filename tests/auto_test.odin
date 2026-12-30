package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "../src/config"

@(test)
auto_is_a_setting_of_the_user :: proc(t: ^testing.T) {
	home := make_dir(t)
	folder := join(home, ".config/openvoid")
	path := join(folder, "config.json")
	testing.expect_value(t, os.make_directory_all(folder), nil)
	put(t, path, `{"auto":true}`)
	cfg, problem := config.load(home, {}, {}, context.temp_allocator)
	testing.expect(t, problem == "" && cfg.auto && !cfg.full_access, problem)
	testing.expect_value(t, os.chmod(path, os.perm(0o666)), nil)
	cfg, problem = config.load(home, {}, {}, context.temp_allocator)
	testing.expect(t, !cfg.auto && strings.contains(problem, "auto mode"), problem)
	testing.expect_value(t, os.chmod(path, os.perm(0o600)), nil)
	put(t, path, `{"auto":"true"}`)
	_, problem = config.load(home, {}, {}, context.temp_allocator)
	testing.expect(t, strings.contains(problem, "true or false"), problem)

	// The gateway puts --no-auto before the options of the user.
	args: config.Args
	args, problem = config.parse_args({"--no-auto", "--auto"}, context.temp_allocator)
	testing.expect(t, problem == "" && args.assume_yes && !args.no_auto, problem)
	args, problem = config.parse_args({"--yes", "--no-auto"}, context.temp_allocator)
	testing.expect(t, problem == "" && !args.assume_yes && args.no_auto, problem)
}

// Without a terminal, whatever asks is refused.
@(test)
auto_in_the_program :: proc(t: ^testing.T) {
	home := make_dir(t)
	project, folder := join(home, "project"), join(home, ".config/openvoid")
	testing.expect_value(t, os.make_directory_all(project), nil)
	testing.expect_value(t, os.make_directory_all(folder), nil)
	put(t, join(folder, "config.json"), `{"auto":true}`)

	server: Fake_Server
	server_start(t, &server, {
		command_reply("touch first"), event_stream(OK_REPLY, "[DONE]"),
		command_reply("touch second"), event_stream(OK_REPLY, "[DONE]"),
		command_reply("touch third; git push --force"), event_stream(OK_REPLY, "[DONE]"),
	})
	url := fmt.tprintf("%s/v1", server.url)
	code, _, stderr := run_program(t, home, project, {}, {"--trust", "--no-sandbox", "--base-url", url, "run", "go"})
	testing.expect(t, code == 0 && strings.contains(stderr, "auto mode"), stderr)
	testing.expect(t, os.exists(join(project, "first")), stderr)
	run_program(t, home, project, {}, {"--trust", "--no-sandbox", "--no-auto", "--base-url", url, "run", "go"})
	testing.expect(t, !os.exists(join(project, "second")))
	run_program(t, home, project, {}, {"--trust", "--no-sandbox", "--base-url", url, "run", "go"})
	testing.expect(t, !os.exists(join(project, "third")))
	server_stop(&server)
}

@(test)
shift_tab_goes_through_the_modes :: proc(t: ^testing.T) {
	home, project := make_project(t)
	code, screen := converse(t, home, project, {}, {"--trust", "--no-sandbox", "--model", "m", "--base-url", "http://127.0.0.1:1/v1"}, {
		{"\n> ", "/mode\n"}, {"\n> ", "/status\n"}, {"for commands, not for edits", "/mode\n"}, {"\n> ", "/status\n"},
		{"risky actions (auto mode)", "/mode\n"}, {"plan> ", "/auto\n"}, {"Auto mode is on", "/edits\n"},
		{"Commands still need approval", "/auto\n"}, {"Auto mode is on", "/plan\n"}, {"plan> ", "/plan\n"},
		{"off, and auto mode is on", "/auto\n"}, {"Auto mode is off", "/status\n"},
		{"for every edit and command", "/exit\n"},
	})
	testing.expect(t, code == 0, screen)
}

// Neither a file of the project nor an earlier session can bring it, and an option
// that asks for less counts more than config.json.
@(test)
auto_comes_from_nowhere_else :: proc(t: ^testing.T) {
	home := make_dir(t)
	project, folder := join(home, "project"), join(home, ".config/openvoid")
	for path in ([]string{join(project, ".openvoid"), join(project, ".config/openvoid"), join(project, ".agents"), folder}) {
		testing.expect_value(t, os.make_directory_all(path), nil)
	}
	for name in ([]string{"config.json", "openvoid.json", ".openvoid/config.json", ".config/openvoid/config.json", ".agents/config.json"}) {
		put(t, join(project, name), `{"auto":true}`)
	}

	server: Fake_Server
	server_start(t, &server, {
		command_reply("touch first"), event_stream(OK_REPLY, "[DONE]"),
		command_reply("touch second"), event_stream(OK_REPLY, "[DONE]"),
		command_reply("touch third"), event_stream(OK_REPLY, "[DONE]"),
	})
	url := fmt.tprintf("%s/v1", server.url)
	_, _, stderr := run_program(t, home, project, {}, {"--trust", "--no-sandbox", "--auto", "--base-url", url, "run", "go"})
	testing.expect(t, os.exists(join(project, "first")), stderr)
	_, _, stderr = run_program(t, home, project, {}, {"--trust", "--no-sandbox", "--continue", "--base-url", url, "run", "go"})
	testing.expect(t, strings.contains(stderr, "continuing session") && !os.exists(join(project, "second")), stderr)
	put(t, join(folder, "config.json"), `{"auto":true}`)
	_, _, stderr = run_program(t, home, project, {}, {"--trust", "--no-sandbox", "--accept-edits", "--base-url", url, "run", "go"})
	testing.expect(t, !strings.contains(stderr, "auto mode") && !os.exists(join(project, "third")), stderr)
	server_stop(&server)
}

@(test)
plan_mode_comes_before_auto_mode :: proc(t: ^testing.T) {
	home, project := make_project(t)
	server: Fake_Server
	server_start(t, &server, {command_reply("touch planned"), event_stream(OK_REPLY, "[DONE]"), command_reply("touch later"), event_stream(OK_REPLY, "[DONE]")})
	code, output := drive(t, home, project, {"--trust", "--no-sandbox", "--auto", "--base-url", fmt.tprintf("%s/v1", server.url)}, {
		{`"mode":"auto"`, `{"type":"mode","text":"plan"}`},
		{`"mode":"plan"`, `{"type":"prompt","text":"go"}`},
		{`"type":"result"`, `{"type":"prompt","text":"/plan"}`}, // back to asking, not to auto
		{`Plan mode is off.`, `{"type":"prompt","text":"go"}`},
		{`"type":"question"`, `{"type":"answer","text":"n"}`},
		{`"type":"result"`, ``},
	})
	server_stop(&server)
	testing.expect_value(t, code, 0)
	testing.expect(t, !os.exists(join(project, "planned")) && !os.exists(join(project, "later")), output)
}
