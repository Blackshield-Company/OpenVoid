// Runs commands in a bubblewrap sandbox. The system is read-only, the
// workspace is writable, and /tmp, /run and the home directory are replaced
// with empty ones. SECURITY.md says what this does and does not stop.
package sandbox

import "base:intrinsics"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"

import "../permissions"

Options :: struct {
	root:    string,   // canonical workspace, stays writable
	home:    string,   // canonical home directory
	stores:  []string, // credential stores, hidden even inside the workspace
	network: bool,
	readable: []string, // canonical folders in the home directory, not writable
	git:      string, // the repository of a worktree, canonical, or ""
	git_own:  string, // the folder in it that is only for this worktree
}

// Only these directories are searched: PATH may contain a relative entry,
// which would run a program from the workspace, outside the sandbox.
@(rodata, private)
SYSTEM_DIRECTORIES := [?]string{"/usr/bin", "/bin", "/usr/local/bin", "/run/current-system/sw/bin"}

find_program :: proc(name: string, allocator := context.allocator) -> (path: string, ok: bool) {
	for directory in SYSTEM_DIRECTORIES {
		candidate := strings.concatenate({directory, "/", name}, context.temp_allocator)
		if os.is_file(candidate) {
			return strings.clone(candidate, allocator), true
		}
	}
	return "", false
}

// Keeps files that the parent process left open away from commands. An open
// directory is a way around every mount. Call this before opening anything.
seal_inherited_files :: proc() -> bool {
	entries, err := os.read_all_directory_by_path("/proc/self/fd", context.temp_allocator)
	if err != nil {
		return false
	}
	for entry in entries {
		fd, ok := strconv.parse_int(entry.name, 10)
		if ok && fd > 2 {
			posix.fcntl(posix.FD(fd), .SETFD, posix.FD_CLOEXEC) // fails for the closed listing
		}
	}
	return true
}

// Cuts this process and the commands it starts off from abstract Unix sockets
// of other programs. Those have no file that a mount could hide, and the X
// server listens on one. Needs Linux 6.12; returns false without it. It cannot
// be undone, and it also stops setuid programs from gaining rights.
isolate_abstract_sockets :: proc() -> bool {
	Ruleset :: struct {
		access_fs, access_net, scoped: u64,
	}
	SCOPE_ABSTRACT_UNIX_SOCKET :: 1
	PR_SET_NO_NEW_PRIVS :: 38

	ruleset := Ruleset{scoped = SCOPE_ABSTRACT_UNIX_SOCKET}
	fd := int(intrinsics.syscall(linux.SYS_landlock_create_ruleset, uintptr(&ruleset), size_of(ruleset), 0))
	if fd < 0 {
		return false
	}
	defer linux.close(linux.Fd(fd))
	if linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != .NONE {
		return false
	}
	return int(intrinsics.syscall(linux.SYS_landlock_restrict_self, uintptr(fd), 0)) == 0
}

// Builds the command prefix that runs a program in the sandbox, and tries it.
// Returns false when bubblewrap is missing or does not work here.
make_wrapper :: proc(options: Options, allocator := context.allocator) -> (wrapper: []string, ok: bool) {
	bwrap := find_program("bwrap", allocator) or_return
	wrapper = arguments(bwrap, options, allocator)

	trial := slice.concatenate([][]string{wrapper, {"/bin/sh", "-c", ":"}}, context.temp_allocator)
	state, _, _, err := os.process_exec({command = trial}, context.temp_allocator)
	return wrapper, err == nil && state.success
}

// The same as `make_wrapper` for now, in the temp allocator. Files that must be
// hidden come and go while a session runs, and a mount needs them to be there.
wrap :: proc(data: rawptr) -> []string {
	bwrap, _ := find_program("bwrap", context.temp_allocator)
	return arguments(bwrap, (^Options)(data)^, context.temp_allocator)
}

@(private)
Mount :: struct {
	target:    string,
	arguments: []string,
}

@(private)
arguments :: proc(bwrap: string, options: Options, allocator := context.allocator) -> []string {
	root, home := options.root, options.home
	mounts := make([dynamic]Mount, context.temp_allocator)
	add :: proc(mounts: ^[dynamic]Mount, target: string, arguments: ..string) {
		append(mounts, Mount{target, slice.clone(arguments, context.temp_allocator)})
	}

	add(&mounts, "/", "--ro-bind", "/", "/")
	add(&mounts, "/dev", "--dev", "/dev")
	add(&mounts, "/proc", "--proc", "/proc")
	// Sockets in /run lead out of the sandbox: the session bus can start
	// programs, and the Docker socket gives root.
	add(&mounts, "/run", "--tmpfs", "/run")
	for needed in ([]string{"/etc/resolv.conf", "/run/current-system"}) {
		real, exists := permissions.canonical(needed, context.temp_allocator)
		if exists && permissions.within("/run", real) {
			add(&mounts, real, "--ro-bind", real, real)
		} else if exists && permissions.within("/run", needed) {
			add(&mounts, needed, "--ro-bind", needed, needed)
		}
	}
	if tmp, exists := permissions.canonical("/tmp", context.temp_allocator); exists {
		add(&mounts, tmp, "--tmpfs", tmp)
	}
	// A workspace that contains the home directory exposes it: that is what
	// the user was warned about.
	if !permissions.within(root, home) && os.is_directory(home) {
		add(&mounts, home, "--tmpfs", home)
	}
	add(&mounts, root, "--bind", root, root)

	for store in options.stores {
		real, exists := permissions.canonical(store, context.temp_allocator)
		if !exists || permissions.within(real, root) {
			continue
		}
		hidden_with_home := permissions.within(home, real) && !permissions.within(root, real)
		// A mount cannot be renamed, but the directories above it can: that would
		// bring the store back under a new name. So they become mounts too.
		if permissions.within(root, real) {
			for parent := os.dir(real); parent != root && permissions.within(root, parent); parent = os.dir(parent) {
				add(&mounts, parent, "--bind", parent, parent)
			}
		}
		switch {
		case hidden_with_home:
		case os.is_directory(real): add(&mounts, real, "--tmpfs", real, "--remount-ro", real)
		case:                       add(&mounts, real, "--ro-bind", "/dev/null", real)
		}
	}

	for folder in options.readable {
		// A workspace around them keeps them hidden with the stores.
		if permissions.within(root, folder) || !permissions.within(home, folder) {
			continue
		}
		add(&mounts, folder, "--ro-bind", folder, folder)
		private := make([dynamic]string, context.temp_allocator)
		find_private(&private, folder, 0)
		for file in private {
			add(&mounts, file, "--ro-bind", "/dev/null", file)
		}
	}

	// A commit in a worktree writes objects, branches and their logs to the
	// repository. All else there stays as it is, because a lot of it could name
	// programs that git runs outside the sandbox later: hooks, config, commondir,
	// the repositories of submodules.
	if options.git != "" && !permissions.within(root, options.git) {
		add(&mounts, options.git, "--ro-bind", options.git, options.git)
		for name in ([]string{"objects", "refs", "logs", "reftable"}) {
			if path := strings.concatenate({options.git, "/", name}, context.temp_allocator); os.is_directory(path) {
				add(&mounts, path, "--bind", path, path)
			}
		}
		add(&mounts, options.git_own, "--bind", options.git_own, options.git_own)
		for path in ([]string{
			strings.concatenate({options.git_own, "/commondir"}, context.temp_allocator),
			strings.concatenate({options.git_own, "/gitdir"}, context.temp_allocator),
			strings.concatenate({options.git_own, "/config.worktree"}, context.temp_allocator),
			strings.concatenate({root, "/.git"}, context.temp_allocator),
		}) {
			// A missing one becomes an empty file, which git ignores.
			add(&mounts, path, "--ro-bind", path if os.exists(path) else "/dev/null", path)
		}
	}

	// A mount hides earlier ones below it, so parents go first. For equal
	// targets the later one counts: the workspace over an empty directory.
	slice.stable_sort_by(mounts[:], proc(a, b: Mount) -> bool { return len(a.target) < len(b.target) })

	result := make([dynamic]string, allocator)
	append(&result,
		bwrap,
		"--unshare-user", "--unshare-pid", "--unshare-ipc", "--unshare-uts", "--unshare-cgroup-try",
		"--disable-userns", "--cap-drop", "ALL", "--die-with-parent",
	)
	if !options.network {
		append(&result, "--unshare-net")
	}
	for mount in mounts {
		for argument in mount.arguments {
			append(&result, strings.clone(argument, allocator))
		}
	}
	append(&result, "--chdir", strings.clone(root, allocator), "--")
	return result[:]
}

// Files that may hold keys: .env, and the settings of MCP servers.
@(private)
find_private :: proc(found: ^[dynamic]string, folder: string, depth: int) {
	entries, err := os.read_all_directory_by_path(folder, context.temp_allocator)
	if err != nil || depth > 20 {
		return
	}
	for entry in entries {
		path := strings.concatenate({folder, "/", entry.name}, context.temp_allocator)
		#partial switch entry.type {
		case .Directory:
			find_private(found, path, depth + 1)
		case .Regular:
			if permissions.is_env_file(path) || entry.name == "mcp.json" || entry.name == ".mcp.json" {
				append(found, path)
			}
		}
	}
}

// Whether a variable probably holds a secret, or leads to an agent that does.
is_secret_variable :: proc(name, value: string) -> bool {
	upper := strings.to_upper(name, context.temp_allocator)
	if strings.has_prefix(upper, "GIT_AUTHOR_") {
		return false
	}
	for part in ([]string{"KEY", "TOKEN", "SECRET", "PASSW", "PASSPHRASE", "CREDENTIAL", "AUTH", "COOKIE"}) {
		if strings.contains(upper, part) {
			return true
		}
	}
	// A URL with a password: scheme://user:password@host
	_, scheme, rest := strings.partition(value, "://")
	if scheme == "" {
		return false
	}
	authority := rest
	if end := strings.index_any(rest, "/?#"); end >= 0 {
		authority = rest[:end]
	}
	at := strings.last_index_byte(authority, '@')
	return at > 0 && strings.contains(authority[:at], ":")
}

// Whether a variable points at something that does not exist in the sandbox.
is_stale_variable :: proc(name: string) -> bool {
	switch name {
	case "TMPDIR", "TMP", "TEMP", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS", "DISPLAY", "WAYLAND_DISPLAY":
		return true
	}
	return false
}
