// Ctrl-C handling. The signal handler only sets a flag; long-running work
// (HTTP transfers, child processes, the agent loop) polls it and stops.
package interrupt

import "base:intrinsics"
import "core:sys/posix"

@(private)
flag: bool

// Commands that run now, each in a process group of its own. 0: free.
@(private)
groups: [64]i32

// `terminate`: a request to end the process counts too. Otherwise that ends it
// at once, together with the commands.
install :: proc(terminate := false) {
	action: posix.sigaction_t
	action.sa_handler = on_signal
	// No SA_RESTART: a blocking read at the prompt must return with EINTR.
	posix.sigemptyset(&action.sa_mask)
	posix.sigaction(.SIGINT, &action, nil)
	if !terminate {
		action.sa_handler = on_end
		action.sa_flags = {.RESETHAND}
	}
	posix.sigaction(.SIGTERM, &action, nil)
	// Whoever started this with nohup wants it to outlive the terminal.
	before: posix.sigaction_t
	posix.sigaction(.SIGHUP, nil, &before)
	if before.sa_handler != auto_cast posix.SIG_IGN {
		posix.sigaction(.SIGHUP, &action, nil)
	}
}

// A command that must not outlive this process. With more of them than there is
// room for, the last ones are not remembered.
add_group :: proc "contextless" (id: int) {
	for &group in groups {
		if _, free := intrinsics.atomic_compare_exchange_strong(&group, 0, i32(id)); free {
			return
		}
	}
}

remove_group :: proc "contextless" (id: int) {
	for &group in groups {
		if _, found := intrinsics.atomic_compare_exchange_strong(&group, i32(id), 0); found {
			return
		}
	}
}

// For a signal handler that ends the process.
end_groups :: proc "contextless" () {
	for &group in groups {
		if id := intrinsics.atomic_exchange(&group, 0); id > 0 {
			posix.killpg(posix.pid_t(id), .SIGKILL)
		}
	}
}

requested :: proc "contextless" () -> bool {
	return intrinsics.atomic_load(&flag)
}

// The same as Ctrl-C, for when the terminal sends it as a key.
request :: proc "contextless" () {
	intrinsics.atomic_store(&flag, true)
}

reset :: proc "contextless" () {
	intrinsics.atomic_store(&flag, false)
}

@(private)
on_signal :: proc "c" (_: posix.Signal) {
	intrinsics.atomic_store(&flag, true)
}

@(private)
on_end :: proc "c" (signal: posix.Signal) {
	end_groups()
	posix.raise(signal) // RESETHAND: now it has its usual effect
}
