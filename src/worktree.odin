package main

import "core:fmt"
import "core:os"
import "core:strings"

import "permissions"
import "sandbox"

// A folder with a checkout of its own, for work next to other work in the same
// repository.
Worktree :: struct {
	root:    string, // canonical
	main:    string, // the folder of the repository's first checkout
	git:     string, // the repository itself, which all of them share
	git_own: string, // the folder in it that is only for this worktree
	branch:  string,
	fresh:   bool,
}

// Where the worktree `name` belongs. The folder must be trusted: git reads the
// settings of the repository.
worktree_find :: proc(folder, name: string, allocator := context.allocator) -> (w: Worktree, problem: string) {
	if !worktree_name_ok(name) {
		return {}, "the name of a worktree has at most 64 letters, digits, - and _"
	}
	output, ok := git(folder, {"rev-parse", "--path-format=absolute", "--git-common-dir"}, allocator)
	if !ok {
		return {}, "--worktree needs a git repository"
	}
	exists: bool
	if w.git, exists = permissions.canonical(output, allocator); !exists || os.base(w.git) != ".git" {
		return {}, "--worktree does not work in this kind of repository"
	}
	w.main = strings.clone(os.dir(w.git), allocator)
	w.root = fmt.aprintf("%s/.openvoid/worktrees/%s", w.main, name, allocator = allocator)
	w.branch = strings.clone(name, allocator)
	return
}

// Makes it, unless it is there. Runs no hooks.
worktree_open :: proc(w: ^Worktree, allocator := context.allocator) -> (problem: string) {
	parent := os.dir(w.root)
	// A project could have put a link there, to somewhere else.
	for path in ([]string{os.dir(parent), parent, w.root}) {
		if info, err := os.lstat(path, context.temp_allocator); err == nil && info.type != .Directory {
			return fmt.tprintf("%s is not a folder", path)
		}
	}
	if os.exists(w.root) {
		output, ok := git(w.root, {"rev-parse", "--path-format=absolute", "--git-common-dir"}, context.temp_allocator)
		real, _ := permissions.canonical(output, context.temp_allocator)
		if !ok || real != w.git {
			return fmt.tprintf("%s is there already and is no worktree of this repository", w.root)
		}
		w.branch, _ = git(w.root, {"branch", "--show-current"}, allocator)
		return worktree_own_folder(w, allocator)
	}
	if err := os.mkdir_all(parent); err != nil && err != .Exist {
		return fmt.tprintf("cannot create %s", parent)
	}
	// Keeps the worktrees out of the first checkout.
	if ignore := fmt.tprintf("%s/.gitignore", parent); !os.exists(ignore) {
		_ = os.write_entire_file(ignore, "*\n")
	}
	// If someone deleted just the folder, git still counts it and would not make it
	// again. This forgets only that one, and not if it is locked.
	_, _ = git(w.main, {"worktree", "remove", w.root}, context.temp_allocator)
	_, known := git(w.main, {"show-ref", "--verify", "--quiet", fmt.tprintf("refs/heads/%s", w.branch)}, context.temp_allocator)
	output: string
	made: bool
	if known {
		output, made = git(w.main, {"worktree", "add", "--quiet", w.root, w.branch}, context.temp_allocator)
	} else {
		output, made = git(w.main, {"worktree", "add", "--quiet", "-b", w.branch, w.root}, context.temp_allocator)
	}
	if !made {
		return fmt.tprintf("git cannot make the worktree: %s", output)
	}
	w.fresh = true
	return worktree_own_folder(w, allocator)
}

@(private = "file")
worktree_own_folder :: proc(w: ^Worktree, allocator := context.allocator) -> (problem: string) {
	output, ok := git(w.root, {"rev-parse", "--absolute-git-dir"}, context.temp_allocator)
	exists: bool
	if w.git_own, exists = permissions.canonical(output, allocator); !ok || !exists || os.dir(w.git_own) != fmt.tprintf("%s/worktrees", w.git) {
		return fmt.tprintf("%s is not a worktree of its own", w.root)
	}
	return ""
}

@(private = "file")
worktree_name_ok :: proc(name: string) -> bool {
	for c in name {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		case:
			return false
		}
	}
	return name != "" && len(name) <= 64 && name[0] != '-'
}

// What it said, without the line break: its errors if it failed.
@(private = "file")
git :: proc(folder: string, arguments: []string, allocator := context.allocator) -> (output: string, ok: bool) {
	program, found := sandbox.find_program("git", context.temp_allocator)
	if !found {
		return "git is not installed", false
	}
	command := make([dynamic]string, context.temp_allocator)
	append(&command, program, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false")
	append(&command, ..arguments)
	state, stdout, stderr, err := os.process_exec({command = command[:], working_dir = folder}, context.temp_allocator)
	if err != nil {
		return "it cannot be started", false
	}
	text := stdout if state.success else stderr
	return strings.clone(strings.trim_space(string(text)), allocator), state.success
}
