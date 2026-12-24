package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/permissions"
import "../src/tools"

run_tool :: proc(gate: ^permissions.Gate, name, arguments: string) -> tools.Result {
	return tools.execute(gate, name, arguments, context.temp_allocator)
}

@(test)
tools_read_list_and_write :: proc(t: ^testing.T) {
	root := make_dir(t)
	gate := permissions.Gate{root = root, assume_yes = true}

	result := run_tool(&gate, "list_dir", `{"path":"."}`)
	testing.expect_value(t, result.output, "(empty directory)")
	testing.expect(t, !result.failed)

	result = run_tool(&gate, "write_file", `{"path":"sub/b.txt","content":"long content"}`)
	testing.expect(t, !result.failed, result.output)
	result = run_tool(&gate, "write_file", `{"path":"sub/b.txt","content":"short"}`)
	testing.expect(t, !result.failed, result.output)
	testing.expect_value(t, get(join(root, "sub/b.txt")), "short")

	put(t, join(root, "a.txt"), "hello")
	result = run_tool(&gate, "list_dir", `{"path":"."}`)
	testing.expect_value(t, result.output, "a.txt\nsub/\n")
	testing.expect(t, !result.failed)
	result = run_tool(&gate, "read_file", `{"path":"a.txt"}`)
	testing.expect_value(t, result.output, "hello")
	testing.expect(t, !result.failed)
}

@(test)
tools_need_permission_for_side_effects :: proc(t: ^testing.T) {
	root := make_dir(t)
	put(t, join(root, "keep"), "old")
	asker := Asker{answer = false}
	gate := permissions.Gate{root = root, interactive = true, ask = ask, ask_data = &asker}

	for interactive in ([]bool{true, false}) {
		gate.interactive = interactive
		testing.expect(t, run_tool(&gate, "write_file", `{"path":"keep","content":"new"}`).failed)
		testing.expect(t, run_tool(&gate, "write_file", `{"path":"new/file","content":"new"}`).failed)
		testing.expect(t, run_tool(&gate, "run_command", `{"command":"touch made"}`).failed)
	}
	testing.expect_value(t, asker.count, 3)
	testing.expect_value(t, get(join(root, "keep")), "old")
	testing.expect(t, !os.exists(join(root, "new")))
	testing.expect(t, !os.exists(join(root, "made")))

	// Reading needs no approval.
	testing.expect_value(t, run_tool(&gate, "read_file", `{"path":"keep"}`).output, "old")
}

@(test)
tools_stay_in_the_workspace_even_with_yes :: proc(t: ^testing.T) {
	base := make_dir(t)
	root := join(base, "work")
	testing.expect_value(t, os.mkdir(root), nil)
	put(t, join(base, "secret"), "secret")
	testing.expect_value(t, os.symlink("../secret", join(root, "link")), nil)
	gate := permissions.Gate{root = root, assume_yes = true}

	for path in ([]string{"../secret", "link"}) {
		result := run_tool(&gate, "read_file", fmt.tprintf(`{{"path":"%s"}}`, path))
		testing.expect(t, result.failed && !strings.contains(result.output, "secret"), result.output)
		result = run_tool(&gate, "write_file", fmt.tprintf(`{{"path":"%s","content":"x"}}`, path))
		testing.expect(t, result.failed, result.output)
	}
	testing.expect(t, run_tool(&gate, "list_dir", `{"path":".."}`).failed)
	testing.expect_value(t, get(join(base, "secret")), "secret")
}

@(test)
tools_report_bad_calls :: proc(t: ^testing.T) {
	root := make_dir(t)
	put(t, join(root, "binary"), "a\x00b")
	gate := permissions.Gate{root = root, assume_yes = true}

	cases := [][2]string {
		{"no_such_tool", `{}`},
		{"read_file", `{"path":`},
		{"read_file", `[]`},
		{"read_file", `{}`},
		{"read_file", `{"path":1}`},
		{"read_file", `{"path":"missing"}`},
		{"read_file", `{"path":"."}`},
		{"read_file", `{"path":"binary"}`},
		{"list_dir", `{"path":"binary"}`},
		{"write_file", `{"path":"x"}`},
		{"write_file", `{"path":".","content":""}`},
		// The core parser would cut these short and report success.
		{"write_file", "{\"path\":\"cut\",\"content\":\"a\tb\"}"},
		{"write_file", `{"path":"cut","content":"a\qb"}`},
		{"write_file", `{"path":"cut","content":"a\u12"}`},
		{"run_command", `{"command":" "}`},
		{"run_command", `{"command":"true\u0000; false"}`},
	}
	for c in cases {
		result := run_tool(&gate, c[0], c[1])
		testing.expectf(t, result.failed && result.output != "", "%s %s gave %v", c[0], c[1], result)
	}
	testing.expect(t, !os.exists(join(root, "cut")))
}

@(test)
tools_cap_large_reads :: proc(t: ^testing.T) {
	root := make_dir(t)
	put(t, join(root, "exact"), strings.repeat("x", tools.MAX_READ_BYTES, context.temp_allocator))
	put(t, join(root, "large"), strings.repeat("x", tools.MAX_READ_BYTES + 10, context.temp_allocator))
	gate := permissions.Gate{root = root}

	result := run_tool(&gate, "read_file", `{"path":"exact"}`)
	testing.expect_value(t, len(result.output), tools.MAX_READ_BYTES)
	result = run_tool(&gate, "read_file", `{"path":"large"}`)
	testing.expect(t, strings.has_suffix(result.output, "x\n[truncated: first 65536 bytes of line 1; use run_command for the rest]"))
}

@(test)
command_returns_output_and_exit_code :: proc(t: ^testing.T) {
	root := make_dir(t)
	gate := permissions.Gate{root = root, assume_yes = true, isolation = .Disabled}
	result := run_tool(&gate, "run_command", `{"command":"pwd; echo problem >&2; exit 3"}`)
	testing.expect(t, result.failed)
	testing.expect_value(t, result.output, fmt.tprintf("exit code: 3\n%s\nproblem\n", root))
}

@(test)
command_output_is_capped :: proc(t: ^testing.T) {
	result := tools.shell(make_dir(t), "head -c 1000000 /dev/zero | tr '\\0' x", 20 * time.Second, context.temp_allocator)
	testing.expect(t, !result.failed)
	testing.expect(t, len(result.output) < tools.MAX_OUTPUT_HEAD + tools.MAX_OUTPUT_TAIL + 100)
	testing.expect(t, strings.contains(result.output, "[967232 bytes left out]"))
	result = tools.shell(make_dir(t), "echo first; seq 100000; echo last", 20 * time.Second, context.temp_allocator)
	testing.expect(t, strings.has_prefix(result.output, "exit code: 0\nfirst\n1\n") && strings.has_suffix(result.output, "\n100000\nlast\n"))
}

@(test)
command_timeout_kills_the_whole_group :: proc(t: ^testing.T) {
	root := make_dir(t)
	start := time.tick_now()
	result := tools.shell(root, "(sleep 2; touch survived) & sleep 30", 200 * time.Millisecond, context.temp_allocator)
	testing.expect(t, result.failed)
	testing.expect(t, strings.has_prefix(result.output, "command was killed after"), result.output)
	testing.expect(t, time.tick_since(start) < 2 * time.Second)
	time.sleep(2500 * time.Millisecond)
	testing.expect(t, !os.exists(join(root, "survived")))
}

@(test)
command_does_not_wait_for_background_processes :: proc(t: ^testing.T) {
	start := time.tick_now()
	result := tools.shell(make_dir(t), "sleep 30 & echo done", 20 * time.Second, context.temp_allocator)
	testing.expect_value(t, result.output, "exit code: 0\ndone\n")
	testing.expect(t, !result.failed)
	testing.expect(t, time.tick_since(start) < 5 * time.Second)
}

@(test)
command_does_not_inherit_the_api_key :: proc(t: ^testing.T) {
	for name in ([]string{"OPENVOID_API_KEY", "ANTHROPIC_API_KEY"}) {
		os.set_env(name, "sk-secret")
		defer os.unset_env(name)
		result := tools.shell(make_dir(t), "env | grep -c sk-secret", 20 * time.Second, context.temp_allocator)
		testing.expect_value(t, result.output, "exit code: 1\n0\n")
	}
}
