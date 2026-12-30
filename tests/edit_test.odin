package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/permissions"
import "../src/tools"

@(test)
edit_finds_the_place :: proc(t: ^testing.T) {
	Case :: struct {
		text, old, new: string,
		all:            bool,
		after:          string, // "" if it must fail
		says:           string,
	}
	cases := []Case {
		{"a\nb\nc\n", "b", "X", false, "a\nX\nc\n", ""},
		{"a\nb\nc\n", "b\n", "", false, "a\nc\n", ""},
		{"x x\nx", "x", "y", true, "y y\ny", ""},
		{"x x\nx", "x", "y", false, "", "occurs 3 times, in lines 1, 1, 2"},
		{"a\n", "zebra", "y", false, "", "not found"},
		// Wrong indentation in old_text: new_text follows the file.
		{"if a {\n\t\tone()\n\t\ttwo()\n}\n", "one()\ntwo()\n", "one()\nif b {\n\ttwo()\n}\n", false, "if a {\n\t\tone()\n\t\tif b {\n\t\t\ttwo()\n\t\t}\n}\n", ""},
		{"def f():\n    a = 1\n    b = 2\n", "  a = 1\n  b = 2", "  a = 3\n\n  b = 2", false, "def f():\n    a = 3\n\n    b = 2\n", ""},
		// Tabs in the file, spaces from the model, at two depths.
		{"\tif x {\n\t\ty()\n\t}\n", "    if x {\n        y()\n    }", "    if x {\n        z()\n    }", false, "\tif x {\n\t\tz()\n\t}\n", ""},
		{"a  \nb\n", "a\nb", "c", false, "c\n", ""},
		{"a\r\nb\r\n", "a\nb\n", "c\nd\n", false, "c\r\nd\r\n", ""},
		{"a\r\nb\r\nc\r\n", "b", "b1\nb2", false, "a\r\nb1\r\nb2\r\nc\r\n", ""},
		{"a\r\nb", "b", "b1\nb2", false, "a\r\nb1\r\nb2", ""},
		{"a\r\nb", "a\nb", "a\nc", false, "a\r\nc", ""},
		{"a\r\nb\nc\n", "b\nc", "x\ny", false, "a\r\nx\ny\n", ""}, // both kinds in one file
		{"\ta\n  a\n", " a", "b", false, "\ta\n b\n", ""}, // exact beats loose
		{"\tq\n  q\n", "    q", "b", false, "", "ignoring white space it occurs 2 times"},
		{"one\ntwo\nthree\n", "two\nthrex", "x", false, "", "lines 2-3, which contain:\ntwo\nthree"},
		{"a\n\n\nb", " ", "x", false, "", "not found"},
		{"short", "a\nb\nc\nd", "x", false, "", "not found"},
	}
	for c in cases {
		edit, problem := tools.find_edit(c.text, c.old, c.new, c.all)
		if c.after != "" {
			testing.expectf(t, problem == "" && edit.after == c.after, "%q in %q gave %q %s", c.old, c.text, edit.after, problem)
		} else {
			testing.expectf(t, strings.contains(problem, c.says), "%q in %q gave %q %q", c.old, c.text, edit.after, problem)
		}
	}
}

Changes :: struct {
	count: int,
	last:  permissions.Change,
}

@(test)
edit_file_asks_with_the_change_and_keeps_the_mode :: proc(t: ^testing.T) {
	root := make_dir(t)
	put(t, join(root, "run.sh"), "echo old\n")
	testing.expect_value(t, os.change_mode(join(root, "run.sh"), os.perm(0o750)), nil)
	asker := Asker{answer = false}
	changes: Changes
	gate := permissions.Gate {
		root = root, interactive = true, ask = ask, ask_data = &asker, changed_data = &changes,
		changed = proc(data: rawptr, change: permissions.Change) {
			(^Changes)(data).count += 1
			(^Changes)(data).last = change
		},
	}
	EDIT :: `{"path":"run.sh","old_text":"old","new_text":"new"}`
	testing.expect(t, run_tool(&gate, "edit_file", EDIT).failed)
	testing.expect(t, strings.contains(asker.last, "line 1:\n- old\n+ new"), asker.last)
	testing.expect_value(t, get(join(root, "run.sh")), "echo old\n")
	testing.expect_value(t, changes.count, 0)

	asker.answer = true
	testing.expect_value(t, run_tool(&gate, "edit_file", EDIT).output, "replaced lines 1-1. The file now has:\n1: echo new\n")
	testing.expect_value(t, get(join(root, "run.sh")), "echo new\n")
	testing.expect_value(t, mode_of(t, join(root, "run.sh")), os.perm(0o750))
	testing.expect(t, changes.count == 1 && changes.last.existed && changes.last.before == "echo old\n" && changes.last.after == "echo new\n")

	gate.assume_yes = true
	entries, _ := os.read_all_directory_by_path(root, context.temp_allocator)
	testing.expect_value(t, len(entries), 1) // no temporary file

	put(t, join(root, ".env"), "SECRET=1")
	put(t, join(root, "binary"), "a\x00b")
	testing.expect_value(t, os.mkdir(join(root, ".git")), nil)
	put(t, join(root, ".git/config"), "a")
	count := asker.count
	asker.answer = false
	for arguments in ([]string {
		`{"path":".env","old_text":"nope","new_text":"x"}`, `{"path":"binary","old_text":"a","new_text":"x"}`, `{"path":".","old_text":"a","new_text":"x"}`,
		`{"path":"missing","old_text":"a","new_text":"x"}`, `{"path":"run.sh","old_text":"","new_text":"x"}`, `{"path":"run.sh","old_text":"new","new_text":"new"}`,
		`{"path":"run.sh","old_text":"new"}`, `{"path":"../x","old_text":"new","new_text":"x"}`, `{"path":".git/config","old_text":"a","new_text":"x"}`,
	}) {
		result := run_tool(&gate, "edit_file", arguments)
		testing.expectf(t, result.failed && !strings.contains(result.output, "SECRET"), "%s gave %s", arguments, result.output)
	}
	testing.expect_value(t, asker.count, count + 1) // for .git

	// Plan mode refuses, whatever else is set.
	gate.read_only = true
	for call in ([][2]string{{"edit_file", EDIT}, {"write_file", `{"path":"n","content":""}`}, {"run_command", `{"command":"true"}`}}) {
		put(t, join(root, "run.sh"), "old")
		result := run_tool(&gate, call[0], call[1])
		testing.expect(t, result.failed && strings.contains(result.output, "plan mode"), result.output)
	}
	testing.expect(t, !os.exists(join(root, "n")))
}

@(test)
edit_file_shows_the_result :: proc(t: ^testing.T) {
	root := make_dir(t)
	gate := permissions.Gate{root = root, assume_yes = true}
	put(t, join(root, "f"), "1\n2\n3\n4\n5\n6\n7\n8\n9\n")
	result := run_tool(&gate, "edit_file", `{"path":"f","old_text":"5\n","new_text":""}`)
	testing.expect_value(t, result.output, "replaced lines 5-5. The file now has:\n2: 2\n3: 3\n4: 4\n5: 6\n6: 7\n7: 8\n8: 9\n")

	long := strings.repeat("line\\n", 1000, context.temp_allocator)
	result = run_tool(&gate, "edit_file", fmt.tprintf(`{{"path":"f","old_text":"4\n","new_text":"%s%s\n"}}`, long, strings.repeat("x", 5000, context.temp_allocator)))
	testing.expect(t, strings.contains(result.output, "\n15: line\n...\n993: line\n"), result.output)
	testing.expect(t, len(result.output) < 1000 && strings.has_suffix(result.output, "x...\n1005: 6\n1006: 7\n1007: 8\n"), result.output)
}

@(test)
read_file_pages_through_long_files :: proc(t: ^testing.T) {
	root := make_dir(t)
	put(t, join(root, "f"), "1\n2\n3\n4\n5")
	gate := permissions.Gate{root = root}
	for c in ([][2]string {
		{`{"path":"f","offset":2,"limit":2}`, "2\n3\n[truncated: lines 2-3 of 5; continue with offset 4]"},
		{`{"path":"f","offset":4}`, "4\n5"},
		{`{"path":"f","offset":5,"limit":9}`, "5"},
		{`{"path":"f","offset":6}`, "[the file has fewer than 6 lines]"},
	}) {
		testing.expect_value(t, run_tool(&gate, "read_file", c[0]).output, c[1])
	}
	for arguments in ([]string{`{"path":"f","offset":0}`, `{"path":"f","offset":1.5}`, `{"path":"f","limit":"2"}`}) {
		testing.expect(t, run_tool(&gate, "read_file", arguments).failed)
	}
	put(t, join(root, "long"), strings.repeat("0123456789abcde\n", 5000, context.temp_allocator))
	result := run_tool(&gate, "read_file", `{"path":"long"}`)
	testing.expect(t, strings.has_suffix(result.output, "e\n[truncated: lines 1-4096 of 5000; continue with offset 4097]"))
}

// A question can stay open for hours.
@(test)
files_changed_during_the_question_are_kept :: proc(t: ^testing.T) {
	root := make_dir(t)
	put(t, join(root, "old"), "a")
	gate := permissions.Gate{root = root, interactive = true, ask_data = &root, ask = proc(data: rawptr, question, _: string) -> permissions.Answer {
		root := (^string)(data)^
		name := "new" if strings.contains(question, "/new") else "old"
		_ = os.write_entire_file(join(root, name), "a, and what the user typed")
		return .Yes
	}}
	for arguments in ([]string{`{"path":"old","content":"b"}`, `{"path":"new","content":"b"}`}) {
		result := run_tool(&gate, "write_file", arguments)
		testing.expect(t, result.failed && strings.contains(result.output, "changed in the meantime"), result.output)
	}
	put(t, join(root, "old"), "a")
	testing.expect(t, run_tool(&gate, "edit_file", `{"path":"old","old_text":"a","new_text":"b"}`).failed)
	for name in ([]string{"old", "new"}) {
		testing.expect_value(t, get(join(root, name)), "a, and what the user typed")
	}
}
