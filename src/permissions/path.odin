package permissions

import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"

Path_Error :: enum {
	None,
	Invalid,
	Outside_Workspace,
	Credentials,
}

path_error_message :: proc(err: Path_Error) -> string {
	switch err {
	case .None:              return ""
	case .Invalid:           return "path is empty, malformed or cannot be resolved"
	case .Outside_Workspace: return "permission denied: path is outside the workspace"
	case .Credentials:       return "permission denied: this path holds credentials"
	}
	return "invalid path"
}

// Absolute path with every symlink and `..` resolved. The path must exist.
canonical :: proc(path: string, allocator := context.allocator) -> (resolved: string, ok: bool) {
	resolved, _ = real_path(path, allocator)
	return resolved, resolved != ""
}

// Turns a path from the model into a canonical path inside the workspace.
// The last components may be missing, so files can be created, but links that
// lead outside, dangling links and `..` below a missing directory are refused.
// So are the credentials file and the credential stores, under any name. With
// full access every path is allowed, and ~ is the home directory.
resolve :: proc(gate: ^Gate, path: string, allocator := context.allocator) -> (resolved: string, err: Path_Error) {
	if path == "" || strings.contains_rune(path, 0) {
		return "", .Invalid
	}

	existing := path
	if gate.full_access && (path == "~" || strings.has_prefix(path, "~/")) {
		existing = strings.concatenate({gate.home, path[1:]}, context.temp_allocator)
	} else if !strings.has_prefix(path, "/") {
		existing = strings.concatenate({gate.root, "/", path}, context.temp_allocator)
	}
	resolved = settle(existing) or_return
	if gate.full_access {
		return strings.clone(resolved, allocator), .None
	}
	if !contains(gate, resolved) {
		return "", .Outside_Workspace
	}
	if holds_credentials(gate, resolved) {
		return "", .Credentials
	}
	return strings.clone(resolved, allocator), .None
}

// Resolves an absolute path whose last components may be missing. The result
// is in the temp allocator.
@(private)
settle :: proc(path: string) -> (resolved: string, err: Path_Error) {
	existing := path
	missing := "" // "/a/b" part below the deepest existing ancestor
	for {
		real, errno := real_path(existing, context.temp_allocator)
		if real != "" {
			if missing != "" && real == "/" {
				real = ""
			}
			return strings.concatenate({real, missing}, context.temp_allocator), .None
		}
		if errno != .ENOENT {
			return "", .Invalid
		}
		// It is there but does not resolve: a dangling link. Writing through it
		// would create its target, wherever that is.
		if _, link_err := os.lstat(existing, context.temp_allocator); link_err == nil {
			return "", .Invalid
		}

		existing = strings.trim_right(existing, "/")
		slash := strings.last_index_byte(existing, '/')
		if slash < 0 {
			return "", .Invalid
		}
		name := existing[slash + 1:]
		if name == ".." {
			return "", .Invalid
		}
		if name != "." && name != "" {
			missing = strings.concatenate({"/", name, missing}, context.temp_allocator)
		}
		existing = existing[:max(slash, 1)]
	}
}

// Directories in which programs keep keys.
credential_stores :: proc(home: string, allocator := context.allocator) -> []string {
	stores := make([]string, 4, allocator)
	for name, i in ([]string{".ssh", ".gnupg", ".aws", ".config/openvoid"}) {
		stores[i] = strings.concatenate({home, "/", name}, allocator)
	}
	return stores
}

// Whether a canonical path is a credential store, is in one, or is the
// credentials file. Compares names, so that nothing can be created there
// either, and for the file also its identity, which catches hard links.
holds_credentials :: proc(gate: ^Gate, resolved: string) -> bool {
	guard := make_guard(gate)
	// Not `stat`: that opens the file, and waits for ever if it is a named pipe.
	info, err := os.lstat(resolved, context.temp_allocator)
	return guarded(guard, resolved, info if err == nil else {})
}

// What `holds_credentials` compares with, resolved once for many paths.
Guard :: struct {
	paths:  []string,
	inode:  u128, // of the credentials file, 0 if there is none
	device: u64,
}

// In the temp allocator.
make_guard :: proc(gate: ^Gate) -> (guard: Guard) {
	paths := make([dynamic]string, context.temp_allocator)
	add :: proc(paths: ^[dynamic]string, path: string) {
		real, err := settle(path)
		append(paths, real if err == .None else path)
	}
	for store in gate.stores {
		add(&paths, store)
	}
	if gate.credentials != "" {
		add(&paths, gate.credentials)
		if info, err := os.stat(gate.credentials, context.temp_allocator); err == nil {
			guard.inode, guard.device = info.inode, info.device
		}
	}
	guard.paths = paths[:]
	return
}

guarded :: proc(guard: Guard, resolved: string, info: os.File_Info) -> bool {
	for path in guard.paths {
		if within(path, resolved) {
			return true
		}
	}
	return guard.inode != 0 && guard.inode == info.inode && guard.device == info.device
}

// Whether a canonical path is the workspace or something below it.
contains :: proc(gate: ^Gate, path: string) -> bool {
	return within(gate.root, path)
}

// Whether a canonical path is `folder` or something below it.
within :: proc(folder, path: string) -> bool {
	if path == folder || folder == "/" {
		return true
	}
	return folder != "" && strings.has_prefix(path, folder) && path[len(folder)] == '/'
}

// Whether a file is named like those that hold environment secrets: .env,
// .env.local, production.env.
is_env_file :: proc(path: string) -> bool {
	name := strings.to_lower(path[strings.last_index_byte(path, '/') + 1:], context.temp_allocator)
	return strings.has_prefix(name, ".env.") || strings.has_suffix(name, ".env")
}

// Whether a path is a .git directory or something in one.
is_in_git_directory :: proc(path: string) -> bool {
	rest := path
	for name in strings.split_iterator(&rest, "/") {
		if strings.equal_fold(name, ".git") {
			return true
		}
	}
	return false
}

@(private)
real_path :: proc(path: string, allocator := context.allocator) -> (resolved: string, errno: posix.Errno) {
	// PATH_MAX on Linux is 4096 including the terminator.
	buffer: [4097]byte
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	result := posix.realpath(cpath, &buffer[0])
	if result == nil {
		return "", posix.errno()
	}
	return strings.clone(string(result), allocator), .NONE
}

// Follows links. `os.is_directory` opens what it looks at, which waits for ever
// if that is a named pipe.
is_directory :: proc(path: string) -> bool {
	info: linux.Stat
	name := strings.clone_to_cstring(path, context.temp_allocator)
	return linux.stat(name, &info) == .NONE && linux.S_ISDIR(info.mode)
}
