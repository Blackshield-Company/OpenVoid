// Bundles: folders with skills, commands, agents, hooks and MCP servers that the
// user installs together. See docs/bundles.md.
package bundles

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import "../permissions"
import "../sandbox"
import "../userfile"

MAX_FILES :: 5000
MAX_BYTES :: 100 * 1024 * 1024
MAX_DEPTH :: 20

// Stands for the bundle's folder in the commands of its hooks and servers.
PLACEHOLDER :: "{bundle}"

Bundle :: struct {
	name:      string,
	directory: string, // canonical
}

folder :: proc(home: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({home, "/.config/openvoid/bundles"}, allocator)
}

// The installed ones, sorted by name.
list :: proc(home: string, allocator := context.allocator) -> []Bundle {
	parent := folder(home)
	entries, err := os.read_all_directory_by_path(parent, context.temp_allocator)
	if err != nil {
		return nil
	}
	found := make([dynamic]Bundle, allocator)
	for entry in entries {
		directory, ok := permissions.canonical(fmt.tprintf("%s/%s", parent, entry.name), context.temp_allocator)
		if ok && name_problem(entry.name) == "" && os.is_directory(directory) {
			append(&found, Bundle{strings.clone(entry.name, allocator), strings.clone(directory, allocator)})
		}
	}
	slice.sort_by(found[:], proc(a, b: Bundle) -> bool { return a.name < b.name })
	return found[:]
}

// The files `name` of the bundles that have one, with their bundle.
files :: proc(home, name: string, allocator := context.allocator) -> (paths: []string, owners: []Bundle) {
	found := make([dynamic]string, allocator)
	having := make([dynamic]Bundle, allocator)
	for bundle in list(home, allocator) {
		path := fmt.aprintf("%s/%s", bundle.directory, name, allocator = allocator)
		if os.exists(path) {
			append(&found, path)
			append(&having, bundle)
		}
	}
	return found[:], having[:]
}

fill_in :: proc(text: string, bundle: Bundle, allocator := context.allocator) -> string {
	result, _ := strings.replace_all(text, PLACEHOLDER, bundle.directory, allocator)
	return result
}

name_problem :: proc(name: string) -> string {
	plain := name != "" && len(name) <= 64 && name[0] != '-'
	for c in name {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		case:
			plain = false
		}
	}
	return "" if plain else "the name of a bundle has at most 64 letters, digits, - and _"
}

// Puts a copy of `source`, a folder or the address of a git repository, in a new
// folder next to the installed bundles. The caller moves it with `finish`, or
// drops it.
fetch :: proc(home, source: string, allocator := context.allocator) -> (name, staged, problem: string) {
	name = strings.trim_suffix(os.base(strings.trim_right(source, "/")), ".git")
	if colon := strings.last_index_byte(name, ':'); colon >= 0 { // git@host:name
		name = name[colon + 1:]
	}
	remote := strings.has_prefix(source, "https://") || strings.has_prefix(source, "ssh://") || strings.has_prefix(source, "git@")
	from := source
	if !remote {
		real, ok := permissions.canonical(source, allocator)
		if !ok || !os.is_directory(real) {
			return "", "", "there is no such folder; a repository needs an address with https:// or ssh://"
		}
		from, name = real, os.base(real)
	}
	name = strings.clone(name, allocator)
	if problem = name_problem(name); problem != "" {
		return
	}
	parent := folder(home)
	if userfile.make_folder(parent) != nil {
		return "", "", fmt.tprintf("cannot create %s", parent)
	}
	clone := fmt.tprintf("%s/.clone-%d", parent, os.get_pid())
	defer if remote {
		os.remove_all(clone)
	}
	if remote {
		git, found := sandbox.find_program("git", context.temp_allocator)
		if !found {
			return "", "", "git is not installed"
		}
		process, err := os.process_start({
			command = {git, "-c", "core.hooksPath=/dev/null", "-c", "core.symlinks=false", "clone", "--quiet", "--depth", "1", "--", source, clone},
			stdin = os.stdin, stderr = os.stderr,
		})
		if err != nil {
			return "", "", "cannot start git"
		}
		if state, _ := os.process_wait(process); !state.success {
			return "", "", "git could not fetch it"
		}
		from = clone
	}
	staged = fmt.aprintf("%s/.new-%d", parent, os.get_pid(), allocator = allocator)
	count, size := 0, 0
	if problem = copy_folder(from, staged, 0, &count, &size); problem != "" {
		drop(staged)
		staged = ""
	}
	return
}

drop :: proc(staged: string) {
	if staged != "" {
		os.remove_all(staged)
	}
}

// Replaces the bundle of that name, if there is one.
finish :: proc(home, name, staged: string) -> (problem: string) {
	target := fmt.tprintf("%s/%s", folder(home), name)
	old := fmt.tprintf("%s/.old-%d", folder(home), os.get_pid())
	replaced := is_there(target)
	if replaced && os.rename(target, old) != nil {
		return "cannot replace the old one"
	}
	if os.rename(staged, target) != nil {
		if replaced {
			os.rename(old, target)
		}
		return "cannot move it to its place"
	}
	if replaced {
		remove_entry(old)
	}
	return ""
}

remove :: proc(home, name: string) -> (problem: string) {
	target := fmt.tprintf("%s/%s", folder(home), name)
	if name_problem(name) != "" || !is_there(target) {
		return "there is no such bundle"
	}
	if remove_entry(target) != nil {
		return "cannot remove all of it"
	}
	return ""
}

// Also true for a link whose target is gone.
@(private)
is_there :: proc(path: string) -> bool {
	_, err := os.lstat(path, context.temp_allocator)
	return err == nil
}

// The user may have linked a folder of their own there. Only the link goes.
@(private)
remove_entry :: proc(path: string) -> os.Error {
	info, err := os.lstat(path, context.temp_allocator)
	if err == nil && info.type == .Symlink {
		return os.remove(path)
	}
	return os.remove_all(path)
}

// Leaves out links, which could lead anywhere, and the history of git.
@(private)
copy_folder :: proc(from, to: string, depth: int, count, size: ^int) -> (problem: string) {
	if depth > MAX_DEPTH {
		return "its folders are nested too deeply"
	}
	entries, err := os.read_all_directory_by_path(from, context.temp_allocator)
	if err != nil {
		return fmt.tprintf("cannot read %s", from)
	}
	if os.mkdir(to, os.perm(userfile.DIRECTORY_MODE)) != nil {
		return fmt.tprintf("cannot create %s", to)
	}
	for entry in entries {
		source := fmt.tprintf("%s/%s", from, entry.name)
		target := fmt.tprintf("%s/%s", to, entry.name)
		info, info_err := os.lstat(source, context.temp_allocator)
		if info_err != nil || entry.name == ".git" {
			continue
		}
		#partial switch info.type {
		case .Directory:
			if problem = copy_folder(source, target, depth + 1, count, size); problem != "" {
				return
			}
		case .Regular:
			count^ += 1
			size^ += int(info.size)
			if count^ > MAX_FILES || size^ > MAX_BYTES {
				return "it is too large for a bundle"
			}
			data, read_err := os.read_entire_file(source, context.allocator)
			defer delete(data)
			mode := os.perm(0o700) if info.mode & os.perm(0o100) != {} else os.perm(0o600)
			if read_err != nil || os.write_entire_file(target, data, mode) != nil {
				return fmt.tprintf("cannot copy %s", source)
			}
		}
	}
	return ""
}
