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
		"mkdir -p .git/modules/m/hooks && git branch packed && git pack-refs --all && printf '#!/bin/sh\\ntouch \"$0.ran\"\\n' > .git/hooks/post-checkout && chmod +x .git/hooks/post-checkout")
	SCRIPT :: "echo two > file; git -c user.name=a -c user.email=a@b commit -qam second; echo evil > .git/hooks/pre-commit; " +
		"G=$(git rev-parse --git-common-dir); echo evil > $G/hooks/pre-commit; mv $G/hooks $G/old; git config core.pager evil; " +
		"mkdir evil; cp -r $G/hooks evil/; echo $PWD/evil > $G/commondir; echo evil > $G/modules/m/hooks/pre-commit; echo evil > $G/config.worktree; " +
		"echo evil > $G/worktrees/other; W=$(git rev-parse --absolute-git-dir); echo evil > $W/commondir; mv $W/commondir $W/c; echo evil > .git; rm -f .git; rm -rf evil; " +
		"git stash list; git branch extra; git -c user.name=a -c user.email=a@b commit -q --allow-empty -m third; cat ../../../file; echo end"
	server: Fake_Server
	server_start(t, &server, {command_reply(SCRIPT), event_stream(OK_REPLY, "[DONE]"), event_stream(OK_REPLY, "[DONE]")})
	url := fmt.tprintf("%s/v1", server.url)
	code, _, stderr := run_program(t, home, join(project, "sub"), {}, {"--base-url", url, "--trust", "--yes", "-w", "feature", "run", "go"})
	testing.expect(t, code == 0 && strings.contains(stderr, "new worktree"), stderr)
	tree := join(project, ".openvoid/worktrees/feature")
	testing.expect_value(t, get(join(tree, "file")), "two\n")
	testing.expect_value(t, get(join(project, "file")), "one\n")
	testing.expect_value(t, shell(t, project, "git log --format=%s feature"), "third\nsecond\nfirst")
	testing.expect_value(t, shell(t, project, "git status --porcelain; git config core.pager || true; ls .git/hooks | grep -v sample"), "post-checkout")
	testing.expect_value(t, shell(t, project, "ls .git/commondir .git/config.worktree .git/modules/m/hooks .git/worktrees 2>/dev/null || true; git branch --format='%(refname:short)' | tr '\n' ' '"),
		".git/modules/m/hooks:\n\n.git/worktrees:\nfeature\nextra feature main packed")
	testing.expect_value(t, shell(t, tree, "git status --porcelain"), "")

	// The second time it goes on there.
	code, _, stderr = run_program(t, home, project, {}, {"--base-url", url, "--trust", "--worktree=feature", "run", "go"})
	testing.expect(t, code == 0 && strings.contains(stderr, "in the worktree"), stderr)
	requests := server_stop(&server)
	if testing.expect_value(t, len(requests), 3) {
		testing.expect(t, strings.contains(requests[1], "end") && !strings.contains(requests[1], `one\n`), requests[1])
		testing.expect(t, strings.contains(requests[2], tree), "the model does not know where it is")
		testing.expect(t, strings.contains(requests[2], "packed-refs.lock"))
	}
}

// Whoever removes a worktree often deletes just its folder. Git still knows it.
@(test)
a_deleted_worktree_can_be_made_again :: proc(t: ^testing.T) {
	home, project := make_project(t)
	shell(t, project, "git init -q -b main . && git -c user.name=a -c user.email=a@b commit -q --allow-empty -m first")
	reply := event_stream(OK_REPLY, "[DONE]")
	server: Fake_Server
	server_start(t, &server, {reply, reply})
	arguments := []string{"--base-url", fmt.tprintf("%s/v1", server.url), "--trust", "-w", "feature", "run", "go"}
	code, _, stderr := run_program(t, home, project, {}, arguments)
	testing.expect(t, code == 0, stderr)
	tree := join(project, ".openvoid/worktrees/feature")
	shell(t, tree, "git -c user.name=a -c user.email=a@b commit -q --allow-empty -m second")
	other := join(project, ".openvoid/other") // is also gone, but nobody asked for it
	shell(t, project, fmt.tprintf("git worktree add -q -b other %s && rm -rf %s %s", other, other, tree))
	code, _, stderr = run_program(t, home, project, {}, arguments)
	testing.expect(t, code == 0 && strings.contains(stderr, "new worktree"), stderr)
	testing.expect_value(t, shell(t, tree, "git log --format=%s"), "second\nfirst")
	testing.expect(t, strings.contains(shell(t, project, "git worktree list"), other))
	server_stop(&server)

	// One that is locked may be on a drive that is not there now.
	shell(t, project, fmt.tprintf("git worktree lock %s && rm -rf %s", tree, tree))
	code, _, stderr = run_program(t, home, project, {}, arguments)
	testing.expect(t, code != 0 && strings.contains(stderr, "locked"), stderr)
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
