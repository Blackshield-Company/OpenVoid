package tests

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
	count:  int,
	last:   string, // question, in the temp allocator
}

ask :: proc(data: rawptr, question: string) -> bool {
	asker := (^Asker)(data)
	asker.count += 1
	asker.last = strings.clone(question, context.temp_allocator)
	return asker.answer
}

@(test)
gate_decides :: proc(t: ^testing.T) {
	asker := Asker{answer = true}

	gate := permissions.Gate{interactive = true, ask = ask, ask_data = &asker}
	testing.expect_value(t, permissions.authorize(&gate, "?"), permissions.Decision.Allowed)
	asker.answer = false
	testing.expect_value(t, permissions.authorize(&gate, "?"), permissions.Decision.Declined)
	testing.expect_value(t, asker.count, 2)

	// Without a terminal nobody is asked, whatever the answer would have been.
	asker = {answer = true}
	gate.interactive = false
	testing.expect_value(t, permissions.authorize(&gate, "?"), permissions.Decision.No_Terminal)
	gate.assume_yes = true
	testing.expect_value(t, permissions.authorize(&gate, "?"), permissions.Decision.Allowed)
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
