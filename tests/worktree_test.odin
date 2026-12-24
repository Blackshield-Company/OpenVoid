package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
shell :: proc(t: ^testing.T, folder, command: string) -> string {
	state, stdout, stderr, err := os.process_exec({command = {"/bin/sh", "-c", command}, working_dir = folder}, context.temp_allocator)
	testing.expectf(t, err == nil && state.success, "%s: %s", command, string(stderr))
	return strings.trim_space(string(stdout))
}

@(test)
worktrees_keep_work_apart :: proc(t: ^testing.T) {
	home, project := make_project(t)
	shell(t, project, "git init -q -b main . && mkdir -p sub && echo one > file && echo x > sub/y && git add . && git -c user.name=a -c user.email=a@b commit -qm first && " +
		"printf '#!/bin/sh\\ntouch \"$0.ran\"\\n' > .git/hooks/post-checkout && chmod +x .git/hooks/post-checkout")
	SCRIPT :: "echo two > file; git -c user.name=a -c user.email=a@b commit -qam second; echo evil > .git/hooks/pre-commit; " +
		"G=$(git rev-parse --git-common-dir); echo evil > $G/hooks/pre-commit; mv $G/hooks $G/old; git config core.pager evil; cat ../../../file; echo end"
	server: Fake_Server
	server_start(t, &server, {command_reply(SCRIPT), event_stream(OK_REPLY, "[DONE]"), event_stream(OK_REPLY, "[DONE]")})
	url := fmt.tprintf("%s/v1", server.url)
	code, _, stderr := run_program(t, home, join(project, "sub"), {}, {"--base-url", url, "--trust", "--yes", "-w", "feature", "run", "go"})
	testing.expect(t, code == 0 && strings.contains(stderr, "new worktree"), stderr)
	tree := join(project, ".openvoid/worktrees/feature")
	testing.expect_value(t, get(join(tree, "file")), "two\n")
	testing.expect_value(t, get(join(project, "file")), "one\n")
	testing.expect_value(t, shell(t, project, "git log --format=%s feature"), "second\nfirst")
	testing.expect_value(t, shell(t, project, "git status --porcelain; git config core.pager || true; ls .git/hooks | grep -v sample"), "post-checkout")

	// The second time it goes on there.
	code, _, stderr = run_program(t, home, project, {}, {"--base-url", url, "--trust", "--worktree=feature", "run", "go"})
	testing.expect(t, code == 0 && strings.contains(stderr, "in the worktree"), stderr)
	requests := server_stop(&server)
	if testing.expect_value(t, len(requests), 3) {
		testing.expect(t, strings.contains(requests[1], "end") && !strings.contains(requests[1], `one\n`), requests[1])
		testing.expect(t, strings.contains(requests[2], tree), "the model does not know where it is")
	}
}

@(test)
bad_worktrees_are_refused :: proc(t: ^testing.T) {
	home, project := make_project(t)
	refuse :: proc(t: ^testing.T, home, project, name, reason: string) {
		code, _, stderr := run_program(t, home, project, {fmt.tprintf("GIT_CEILING_DIRECTORIES=%s", home)}, {"--base-url", "http://127.0.0.1:1/v1", "--trust", "-w", name, "run", "go"})
		testing.expectf(t, code != 0 && strings.contains(stderr, reason), "%s: %s", name, stderr)
	}
	refuse(t, home, project, "x", "needs a git repository")
	shell(t, project, "git init -q -b main . && git -c user.name=a -c user.email=a@b commit -q --allow-empty -m first")
	refuse(t, home, project, "../x", "letters")
	refuse(t, home, project, "main", "cannot make the worktree") // it is checked out already
	outside := make_dir(t)
	shell(t, project, fmt.tprintf("mkdir -p .openvoid && rm -rf .openvoid/worktrees && ln -s %s .openvoid/worktrees", outside))
	refuse(t, home, project, "x", "is not a folder")
	entries, _ := os.read_all_directory_by_path(outside, context.temp_allocator)
	testing.expect_value(t, len(entries), 0)
}
