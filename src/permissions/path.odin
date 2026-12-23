package permissions

import "core:os"
import "core:strings"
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
	case .Credentials:       return "permission denied: this file holds credentials"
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
// So is the credentials file, under any name.
resolve :: proc(gate: ^Gate, path: string, allocator := context.allocator) -> (resolved: string, err: Path_Error) {
	if path == "" || strings.contains_rune(path, 0) {
		return "", .Invalid
	}

	existing := path
	if !strings.has_prefix(path, "/") {
		existing = strings.concatenate({gate.root, "/", path}, context.temp_allocator)
	}
	resolved = settle(existing) or_return
	if !contains(gate, resolved) {
		return "", .Outside_Workspace
	}
	if is_credentials(gate, resolved) {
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

// Compares names, so that the file cannot be created either, and then file
// identity, which also catches hard links.
@(private)
is_credentials :: proc(gate: ^Gate, resolved: string) -> bool {
	if gate.credentials == "" {
		return false
	}
	if real, err := settle(gate.credentials); err == .None && real == resolved {
		return true
	}
	secret, secret_err := os.stat(gate.credentials, context.temp_allocator)
	given, given_err := os.stat(resolved, context.temp_allocator)
	return secret_err == nil && given_err == nil && secret.inode == given.inode && secret.device == given.device
}

// Whether a canonical path is the workspace or something below it.
contains :: proc(gate: ^Gate, path: string) -> bool {
	if path == gate.root || gate.root == "/" {
		return true
	}
	return strings.has_prefix(path, gate.root) && path[len(gate.root)] == '/'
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
