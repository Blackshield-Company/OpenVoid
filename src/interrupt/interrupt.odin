// Ctrl-C handling. The signal handler only sets a flag; long-running work
// (HTTP transfers, child processes, the agent loop) polls it and stops.
package interrupt

import "base:intrinsics"
import "core:sys/posix"

@(private)
flag: bool

// `terminate`: a request to end the process counts too.
install :: proc(terminate := false) {
	action: posix.sigaction_t
	action.sa_handler = on_signal
	// No SA_RESTART: a blocking read at the prompt must return with EINTR.
	posix.sigemptyset(&action.sa_mask)
	posix.sigaction(.SIGINT, &action, nil)
	if terminate {
		posix.sigaction(.SIGTERM, &action, nil)
		posix.sigaction(.SIGHUP, &action, nil)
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
