package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/permissions"

@(test)
resolve_accepts_paths_inside :: proc(t: ^testing.T) {
	root := make_dir(t)
	testing.expect_value(t, os.mkdir(join(root, "sub")), nil)
	put(t, join(root, "sub/file"), "x")
	testing.expect_value(t, os.symlink("sub", join(root, "link")), nil)
	gate := permissions.Gate{root = root}

	cases := [][2]string {
		{".", root},
		{root, root},
		{"sub/file", join(root, "sub/file")},
		{join(root, "sub/file"), join(root, "sub/file")},
		{"sub/../sub/./file", join(root, "sub/file")},
		{"link/file", join(root, "sub/file")},
		{"link/new", join(root, "sub/new")},
		{"new/deep/file", join(root, "new/deep/file")},
	}
	for c in cases {
		resolved, err := permissions.resolve(&gate, c[0], context.temp_allocator)
		testing.expectf(t, err == .None && resolved == c[1], "%s gave %q, %v", c[0], resolved, err)
	}
}

@(test)
resolve_refuses_escapes :: proc(t: ^testing.T) {
	base := make_dir(t)
	root := join(base, "work")
	sibling := join(base, "work-other") // shares the workspace's name prefix
	testing.expect_value(t, os.mkdir(root), nil)
	testing.expect_value(t, os.mkdir(sibling), nil)
	put(t, join(sibling, "secret"), "x")
	testing.expect_value(t, os.symlink(sibling, join(root, "dir-link")), nil)
	testing.expect_value(t, os.symlink("../work-other/secret", join(root, "file-link")), nil)
	testing.expect_value(t, os.symlink(join(base, "not-there"), join(root, "dangling")), nil)
	testing.expect_value(t, os.symlink("loop", join(root, "loop")), nil)
	gate := permissions.Gate{root = root}

	Case :: struct {
		path: string,
		err:  permissions.Path_Error,
	}
	cases := []Case {
		{"..", .Outside_Workspace},
		{"../work-other/secret", .Outside_Workspace},
		{"../work-other/new", .Outside_Workspace},
		{"/etc/passwd", .Outside_Workspace},
		{"/", .Outside_Workspace},
		{"/no-such-directory/file", .Outside_Workspace},
		{sibling, .Outside_Workspace},
		{"dir-link", .Outside_Workspace},
		{"dir-link/secret", .Outside_Workspace},
		{"dir-link/new", .Outside_Workspace},
		{"dir-link/../work-other", .Outside_Workspace},
		{"file-link", .Outside_Workspace},
		{"dangling", .Invalid},
		{"dangling/file", .Invalid},
		{"loop", .Invalid},
		{"missing/../../work-other/secret", .Invalid},
		{"", .Invalid},
		{"a\x00b", .Invalid},
	}
	for c in cases {
		resolved, err := permissions.resolve(&gate, c.path, context.temp_allocator)
		testing.expectf(t, err == c.err && resolved == "", "%q gave %q, %v", c.path, resolved, err)
	}
}

Asker :: struct {
	answer: bool,
	always: bool, // where it is offered
	count:  int,
	last:   string, // question, in the temp allocator
}

ask :: proc(data: rawptr, question, offer: string) -> permissions.Answer {
	asker := (^Asker)(data)
	asker.count += 1
	asker.last = strings.clone(question, context.temp_allocator)
	if asker.always && offer != "" {
		return .Always
	}
	return .Yes if asker.answer else .No
}

@(private = "file")
decide :: proc(gate: ^permissions.Gate, request := permissions.Request{question = "?"}) -> permissions.Decision {
	return permissions.authorize(gate, request)
}

@(test)
gate_decides :: proc(t: ^testing.T) {
	asker := Asker{answer = true}

	gate := permissions.Gate{interactive = true, ask = ask, ask_data = &asker}
	testing.expect_value(t, decide(&gate), permissions.Decision.Allowed)
	asker.answer = false
	testing.expect_value(t, decide(&gate), permissions.Decision.Declined)
	testing.expect_value(t, asker.count, 2)

	// Without a terminal nobody is asked, whatever the answer would have been.
	asker = {answer = true}
	gate.interactive = false
	testing.expect_value(t, decide(&gate), permissions.Decision.No_Terminal)
	gate.assume_yes = true
	testing.expect_value(t, decide(&gate), permissions.Decision.Allowed)
	testing.expect_value(t, asker.count, 0)
}

@(test)
only_an_explicit_yes_counts :: proc(t: ^testing.T) {
	testing.expect(t, permissions.is_yes("y"))
	testing.expect(t, permissions.is_yes("yes"))
	for answer in ([]string{"", "n", "no", "yep", "yn", " "}) {
		testing.expectf(t, !permissions.is_yes(answer), "accepted %q", answer)
	}
}

@(test)
rules_judge :: proc(t: ^testing.T) {
	gate := permissions.Gate{root = "/work"}
	gate.rules = make([dynamic]permissions.Rule, context.temp_allocator)
	for text in ([]string{"run_command:git *", "run_command:make", "write_file:src/*.c", "mcp__notes__*"}) {
		append(&gate.rules, permissions.parse_rule(.Allow, text))
	}
	append(&gate.rules, permissions.Rule{effect = .Allow, tool = "run_command", pattern = "ls | wc -l", exact = true})
	append(&gate.rules, permissions.Rule{effect = .Allow, tool = "run_command", pattern = "elsewhere", folder = "/other"})
	append(&gate.rules, permissions.parse_rule(.Deny, "run_command:git push*"), permissions.parse_rule(.Ask, "run_command:git commit*"))

	Case :: struct {
		tool, subject: string,
		effect:        permissions.Effect,
	}
	for c in ([]Case {
		{"run_command", "git status", .Allow},
		{"run_command", "git", .None},
		{"run_command", "make", .Allow},
		{"run_command", "make install", .None},
		// A pattern never covers a second command.
		{"run_command", "git status; rm -r src", .None},
		{"run_command", "git log | sh", .None},
		{"run_command", "git log $(rm x)", .None},
		{"run_command", "git log `rm x`", .None},
		{"run_command", "git log > x", .None},
		{"run_command", "git log\nrm x", .None},
		{"run_command", "git log & rm x", .None},
		{"run_command", "ls | wc -l", .Allow},
		{"run_command", "ls | wc -l ", .None},
		{"run_command", "elsewhere", .None},
		// The strictest rule wins, also inside a chain.
		{"run_command", "git push origin", .Deny},
		{"run_command", "true && git push", .Deny},
		{"run_command", "(git push)", .Deny},
		{"run_command", "git commit -m x", .Ask},
		// However it is written.
		{"run_command", "git  push", .Deny},
		{"run_command", "'git' \"push\"", .Deny},
		{"run_command", "{ git push; }", .Deny},
		{"run_command", "/usr/bin/git push", .Deny},
		{"run_command", "X=1 git push", .Deny},
		{"run_command", "env X=1 git push", .Deny},
		{"run_command", "echo origin | xargs git push", .Deny},
		{"run_command", "sh -c 'cd sub && git push'", .Deny},
		{"run_command", "bash -c \"sh -c 'git push'\"", .Deny},
		{"run_command", "git -C sub -c a=b --no-pager push origin", .Deny},
		{"run_command", "if true; then git push; fi", .Deny},
		{"run_command", "eval git push", .Deny},
		{"run_command", "X=push; git $X", .Deny},
		{"run_command", "for r in a b; do git push $r; done", .Deny},
		{"run_command", "git $'pu\\x73h'", .Deny},
		{"run_command", "git -c alias.p=push p origin", .Deny},
		{"run_command", "git -c alias.p='!git push' p", .Deny},
		{"run_command", "git config alias.p push; git p", .Deny},
		{"run_command", "X=push; echo git $X", .None},
		{"run_command", "echo $(git -C . commit)", .Ask},
		{"run_command", "git log --grep push", .Allow},
		{"run_command", "echo 'git push'", .None},
		{"write_file", "src/a/b.c", .Allow},
		{"write_file", "src/a.h", .None},
		{"mcp__notes__add", "{}", .Allow},
		{"mcp__other__add", "{}", .None},
	}) {
		testing.expectf(t, permissions.judge(&gate, c.tool, c.subject) == c.effect, "%s %q", c.tool, c.subject)
	}

	// Without a terminal: rules allow, but not what is dangerous or in plan mode.
	request := permissions.Request{tool = "run_command", subject = "make"}
	testing.expect_value(t, decide(&gate, request), permissions.Decision.Allowed)
	request.danger = true
	testing.expect_value(t, decide(&gate, request), permissions.Decision.No_Terminal)
	gate.assume_yes = true
	testing.expect_value(t, decide(&gate, {tool = "run_command", subject = "git push"}), permissions.Decision.Forbidden)
	testing.expect_value(t, decide(&gate, {tool = "run_command", subject = "git commit"}), permissions.Decision.No_Terminal)
	gate.read_only = true
	testing.expect_value(t, decide(&gate, {tool = "run_command", subject = "make"}), permissions.Decision.Read_Only)
}

// The options, through the whole program.
@(test)
rules_from_the_options_count :: proc(t: ^testing.T) {
	home := make_dir(t)
	project := join(home, "project")
	testing.expect_value(t, os.mkdir_all(project), nil)
	server: Fake_Server
	server_start(t, &server, {
		command_reply("touch allowed"), command_reply("touch denied"), command_reply("touch unknown"), event_stream(OK_REPLY, "[DONE]"),
	})
	url := fmt.tprintf("%s/v1", server.url)
	code, _, stderr := run_program(t, home, project, {}, {
		"--trust", "--allow", "run_command:touch *", "--deny", "run_command:*denied", "--deny=run_command:*unknown", "--base-url", url, "run", "go",
	})
	testing.expect_value(t, code, 0)
	testing.expect(t, os.exists(join(project, "allowed")), stderr)
	testing.expect(t, !os.exists(join(project, "denied")) && !os.exists(join(project, "unknown")), stderr)
	server_stop(&server)
}

@(test)
always_is_remembered_for_the_folder :: proc(t: ^testing.T) {
	home := make_dir(t)
	always :: proc(data: rawptr, question, offer: string) -> permissions.Answer {
		(^int)(data)^ += 1
		return .Always
	}
	count := 0
	gate := permissions.Gate{root = "/work", home = home, interactive = true, ask = always, ask_data = &count}
	gate.rules = make([dynamic]permissions.Rule, context.temp_allocator)
	command := permissions.Request{tool = "run_command", subject = "echo \"*\" && make"}
	for _ in 0 ..< 2 {
		testing.expect_value(t, decide(&gate, command), permissions.Decision.Allowed)
	}
	testing.expect_value(t, count, 1)
	// Never for something dangerous.
	testing.expect_value(t, decide(&gate, {tool = "run_command", subject = "x", danger = true}), permissions.Decision.Declined)

	// Edits: this session only.
	testing.expect_value(t, decide(&gate, {tool = "edit_file", subject = "a"}), permissions.Decision.Allowed)
	testing.expect(t, gate.accept_edits)

	loaded, problem := permissions.load_rules(home, context.temp_allocator)
	testing.expect_value(t, problem, "")
	if testing.expect_value(t, len(loaded), 1) {
		testing.expect_value(t, loaded[0], permissions.Rule{.Allow, "run_command", command.subject, true, "/work"})
	}
	put(t, permissions.rules_path(home, context.temp_allocator), `{"rules":[{"effect":"allow","tool":"x","patern":"y"}]}`)
	_, problem = permissions.load_rules(home, context.temp_allocator)
	testing.expect(t, strings.contains(problem, `rule 1 has an unknown member "patern"`), problem)
}
