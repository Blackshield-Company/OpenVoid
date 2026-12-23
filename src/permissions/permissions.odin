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
	read_only:    bool, // plan mode: refuse everything with side effects
	changed:      Changed_Proc, // told about every file a tool wrote; may be nil
	changed_data: rawptr,
}

// What a tool did to a file. The strings are only valid during the call.
Change :: struct {
	path:    string, // canonical
	existed: bool,
	before:  string,
	after:   string,
}

Changed_Proc :: #type proc(data: rawptr, change: Change)

Decision :: enum {
	Allowed,
	Declined,
	No_Terminal,
	Read_Only,
}

// With `even_with_yes` the user is asked although --yes was given.
authorize :: proc(gate: ^Gate, question: string, even_with_yes := false) -> Decision {
	if gate.read_only {
		return .Read_Only
	}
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
	case .Read_Only:   return "not done: the user turned on plan mode, which allows no changes and no commands. Look at files and describe a plan instead"
	}
	return "permission denied"
}
