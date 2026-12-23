// The permission gate. Tools must go through it for every path they touch
// (`resolve`) and for every action with side effects (`authorize`).
package permissions

// Asks the user a yes/no question.
Ask_Proc :: #type proc(data: rawptr, question: string) -> bool

// How commands are contained. The zero value is the careful one.
Isolation :: enum {
	Unavailable, // no working sandbox: ask before every command
	Sandboxed,   // through `Gate.wrapper`
	Disabled,    // --no-sandbox
}

Gate :: struct {
	root:        string,   // canonical workspace directory, see `canonical`
	home:        string,   // canonical home directory
	credentials: string,   // absolute path of a file no tool may touch, or ""
	stores:      []string, // absolute paths no tool may touch, nor anything below
	isolation:   Isolation,
	wrapper:     []string, // command prefix that starts the sandbox
	assume_yes:  bool,     // --yes
	interactive: bool,     // a person can see the question and answer it
	ask:         Ask_Proc,
	ask_data:    rawptr,
}

Decision :: enum {
	Allowed,
	Declined,
	No_Terminal,
}

// With `even_with_yes` the user is asked although --yes was given.
authorize :: proc(gate: ^Gate, question: string, even_with_yes := false) -> Decision {
	if gate.assume_yes && !even_with_yes {
		return .Allowed
	}
	if !gate.interactive || gate.ask == nil {
		return .No_Terminal
	}
	return .Allowed if gate.ask(gate.ask_data, question) else .Declined
}

// Only an explicit yes counts.
is_yes :: proc(answer: string) -> bool {
	switch answer {
	case "y", "Y", "yes", "Yes", "YES":
		return true
	}
	return false
}

decision_message :: proc(decision: Decision) -> string {
	switch decision {
	case .Allowed:     return "allowed"
	case .Declined:    return "permission denied: the user declined this action"
	case .No_Terminal: return "permission denied: approval is required but there is no terminal to ask on (--yes allows it)"
	}
	return "permission denied"
}
