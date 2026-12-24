package tests

import "core:os"
import "core:strings"
import "core:testing"

import "../src/gateway"

@(test)
gateway_answers_chats :: proc(t: ^testing.T) {
	home, project := make_project(t)
	program := os.get_env("OPENVOID_BIN", context.temp_allocator)
	state, stdout, stderr, err := os.process_exec({command = {"/usr/bin/python3", #directory + "gateway_check.py", program, home, project}}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expectf(t, state.exit_code == 0, "%s%s", string(stdout), string(stderr))
}

@(test)
gateway_splits_long_texts :: proc(t: ^testing.T) {
	part, rest := gateway.split("short", 100)
	testing.expect_value(t, part, "short")
	testing.expect_value(t, rest, "")

	part, rest = gateway.split("one two three four five", 22) // room for 14
	testing.expect_value(t, part, "one two three")
	testing.expect_value(t, rest, "four five")
	part, rest = gateway.split("first line\nsecond line", 24)
	testing.expect_value(t, part, "first line")
	testing.expect_value(t, rest, "second line")

	// Both halves of a code block are one.
	part, rest = gateway.split("```\nalpha\nbeta\ngamma\n```", 23)
	testing.expect_value(t, part, "```\nalpha\nbeta\n```")
	testing.expect_value(t, rest, "```\ngamma\n```")

	// Every piece fits, also where a character counts twice, and nothing is lost.
	text := strings.repeat("\U0001f3b9", 1000, context.temp_allocator)
	pieces := 0
	for rest = text; rest != ""; pieces += 1 {
		part, rest = gateway.split(rest, 100)
		testing.expect(t, strings.rune_count(part) <= 46 && len(part) > 0)
	}
	testing.expect_value(t, pieces, 22)
}

@(test)
gateway_checks_its_settings :: proc(t: ^testing.T) {
	home := make_dir(t)
	testing.expect(t, os.mkdir_all(join(home, ".config/openvoid")) == nil)
	path := gateway.path(home)
	problem_of :: proc(t: ^testing.T, home, path, text: string) -> string {
		put(t, path, text)
		testing.expect(t, os.change_mode(path, os.perm(0o600)) == nil)
		_, problem := gateway.load(home, context.temp_allocator)
		return problem
	}
	good :: `{"folder": "~", "telegram": {"token": "1:x", "users": [5000000001, "7"]}}`
	testing.expect_value(t, problem_of(t, home, path, good), "")
	config, _ := gateway.load(home, context.temp_allocator)
	testing.expect_value(t, config.channels[0].users[0], "5000000001")
	testing.expect_value(t, config.full_access, false)
	testing.expect(t, os.change_mode(path, os.perm(0o644)) == nil)
	_, problem := gateway.load(home, context.temp_allocator)
	testing.expect(t, strings.contains(problem, "chmod 600"), problem)

	Case :: struct {
		text, problem: string,
	}
	for c in ([]Case{
		{`[]`, "not a JSON object"},
		{`{"folder": "~"}`, "no channel"},
		{`{"telegram": {"token": "x", "users": []}}`, "folder"},
		{`{"folder": "/no/such", "telegram": {"token": "x", "users": []}}`, "folder"},
		{`{"folder": "~", "telegram": {"token": "x"}}`, "users"},
		{`{"folder": "~", "telegram": {"token": "x", "users": "me"}}`, "users"},
		{`{"folder": "~", "telegram": {"token": "x", "users": [""]}}`, "users"},
		{`{"folder": "~", "telegram": {"token": "se cret", "users": []}}`, "token"},
		{`{"folder": "~", "telegram": {"tokn": "secret", "users": []}}`, "token"},
		{`{"folder": "~", "slack": {"token": "secret", "users": []}}`, "app_token"},
		{`{"folder": "~", "full_access": "yes", "telegram": {"token": "x", "users": []}}`, "full_access"},
		{`{"folder": "~", "telgram": {"token": "x", "users": []}}`, "telgram"},
	}) {
		text := problem_of(t, home, path, c.text)
		testing.expectf(t, strings.contains(text, c.problem), "%s: %s", c.text, text)
		testing.expect(t, !strings.contains(text, "cret"), text)
	}

	// Adding one keeps the others.
	problem_of(t, home, path, good)
	values := make(map[string]string, context.temp_allocator)
	values["token"] = "d"
	testing.expect_value(t, gateway.store(home, "/", {"discord", {"42"}, values}), "")
	config, problem = gateway.load(home, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(config.channels), 2)
	testing.expect_value(t, config.folder, home)
}
