package search

import "base:intrinsics"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/linux"

import "../permissions"

@(private)
Rule :: struct {
	glob:         Glob,
	base:         string, // directory of the .gitignore, "" or "dir/"
	negated:      bool,
	folders_only: bool,
	anchored:     bool, // compared with the path from `base`, not with the name
}

File :: struct {
	path: string, // absolute and canonical
	name: string, // relative to the workspace
}

Walk :: struct {
	gate:    ^permissions.Gate,
	visit:   proc(data: rawptr, file: File) -> bool, // false stops the walk
	stop:    proc(data: rawptr) -> bool,             // asked in every directory
	data:    rawptr,
	guard:   permissions.Guard,
	rules:   [dynamic]Rule,
	stopped: bool,
}

MAX_IGNORE_FILE :: 256 * 1024

// Visits the regular files below `start`, a canonical path in the workspace,
// sorted by name. Skips .git, what .gitignore files in the workspace exclude,
// and credentials. Never follows links. Everything is in the temp allocator.
walk :: proc(w: ^Walk, start: string) {
	w.guard = permissions.make_guard(w.gate)
	w.rules = make([dynamic]Rule, context.temp_allocator)

	// Rules above the start directory count too.
	root := w.gate.root
	relative := strings.trim_prefix(start[len(root) if root != "/" else 0:], "/")
	above := ""
	for part in strings.split_iterator(&relative, "/") {
		if part == "" {
			continue
		}
		read_rules(w, above)
		above = strings.concatenate({above, part, "/"}, context.temp_allocator)
	}
	visit_folder(w, above)
}

@(private)
full_path :: proc(w: ^Walk, relative: string) -> string {
	root := w.gate.root if w.gate.root != "/" else ""
	return strings.concatenate({root, "/", strings.trim_suffix(relative, "/")}, context.temp_allocator)
}

@(private)
visit_folder :: proc(w: ^Walk, folder: string) {
	if w.stopped || w.stop != nil && w.stop(w.data) {
		w.stopped = true
		return
	}
	outer := len(w.rules)
	read_rules(w, folder)
	defer resize(&w.rules, outer)

	for entry in read_folder(full_path(w, folder)) {
		if w.stopped {
			return
		}
		if entry.name == ".git" {
			continue
		}
		name := strings.concatenate({folder, entry.name}, context.temp_allocator)
		if ignored(w.rules[:], name, entry.is_folder) {
			continue
		}
		full := full_path(w, name)
		info: os.File_Info
		if w.guard.inode != 0 && u128(entry.inode) == w.guard.inode {
			info, _ = os.lstat(full, context.temp_allocator) // for the device
		}
		if permissions.guarded(w.guard, full, info) {
			continue
		}
		if entry.is_folder {
			visit_folder(w, strings.concatenate({name, "/"}, context.temp_allocator))
		} else if !w.visit(w.data, {full, name}) {
			w.stopped = true
		}
	}
}

@(private)
Entry :: struct {
	name:      string,
	inode:     u64,
	is_folder: bool,
}

// The folders and regular files in a directory, sorted by name; none if it
// cannot be read. core:os opens every entry to describe it, which is far too
// slow for a big project.
@(private)
read_folder :: proc(path: string) -> []Entry {
	fd, ok := open_exactly(path, {.DIRECTORY})
	if !ok {
		return nil
	}
	defer linux.close(fd)
	entries := make([dynamic]Entry, context.temp_allocator)
	block: [16 * 1024]byte
	for {
		size, err := linux.getdents(fd, block[:])
		if err != .NONE || size <= 0 {
			break
		}
		offset := 0
		for item in linux.dirent_iterate_buf(block[:size], &offset) {
			name := linux.dirent_name(item)
			if name == "." || name == ".." {
				continue
			}
			kind := item.type
			if kind == .UNKNOWN { // some file systems do not say
				info, stat_err := os.lstat(strings.concatenate({path, "/", name}, context.temp_allocator), context.temp_allocator)
				if stat_err == nil {
					#partial switch info.type {
					case .Regular:   kind = .REG
					case .Directory: kind = .DIR
					}
				}
			}
			if kind == .REG || kind == .DIR {
				append(&entries, Entry{strings.clone(name, context.temp_allocator), u64(item.ino), kind == .DIR})
			}
		}
	}
	slice.sort_by(entries[:], proc(a, b: Entry) -> bool { return a.name < b.name })
	return entries[:]
}

// Opens a canonical path for reading. Fails if any part of it has become a
// link since it was resolved. Does not wait for a named pipe.
open_exactly :: proc(path: string, flags: linux.Open_Flags = {}) -> (fd: linux.Fd, ok: bool) {
	SYS_OPENAT2 :: 437 // the same on every architecture
	RESOLVE_NO_SYMLINKS :: 4
	How :: struct {
		flags, mode, resolve: u64,
	}
	all := flags + {.CLOEXEC, .NONBLOCK}
	how := How{flags = u64(transmute(u32)all), resolve = RESOLVE_NO_SYMLINKS}
	name := strings.clone_to_cstring(path, context.temp_allocator)
	result := int(intrinsics.syscall(uintptr(SYS_OPENAT2), ~uintptr(99), uintptr(rawptr(name)), uintptr(&how), size_of(how))) // -100: AT_FDCWD
	return linux.Fd(result), result >= 0
}

// Adds the rules of the .gitignore in `folder`, if there is one.
@(private)
read_rules :: proc(w: ^Walk, folder: string) {
	path := full_path(w, strings.concatenate({folder, ".gitignore"}, context.temp_allocator))
	info, err := os.lstat(path, context.temp_allocator)
	if err != nil || info.type != .Regular || info.size > MAX_IGNORE_FILE {
		return
	}
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err == nil {
		add_rules(&w.rules, string(data), folder)
	}
}

@(private)
add_rules :: proc(rules: ^[dynamic]Rule, text, base: string) {
	text := text
	for raw in strings.split_lines_iterator(&text) {
		line := raw
		for strings.has_suffix(line, " ") && !strings.has_suffix(line, "\\ ") {
			line = line[:len(line) - 1]
		}
		rule := Rule{base = base}
		if line == "" || line[0] == '#' {
			continue
		}
		if line[0] == '!' {
			rule.negated = true
			line = line[1:]
		}
		if strings.has_suffix(line, "/") {
			rule.folders_only = true
			line = line[:len(line) - 1]
		}
		rule.anchored = strings.contains(line, "/")
		line = strings.trim_prefix(line, "/")
		if line == "" {
			continue
		}
		glob, ok := compile_glob(line, context.temp_allocator)
		if ok {
			rule.glob = glob
			append(rules, rule)
		}
	}
}

// The last rule that matches decides.
@(private)
ignored :: proc(rules: []Rule, name: string, is_folder: bool) -> bool {
	#reverse for rule in rules {
		if rule.folders_only && !is_folder {
			continue
		}
		subject := name[len(rule.base):] if rule.anchored else name[strings.last_index_byte(name, '/') + 1:]
		if glob_matches(rule.glob, subject) {
			return !rule.negated
		}
	}
	return false
}
