// The permission gate. Tools must go through it for every path they touch
// (`resolve`) and for every action with side effects (`authorize`).
package permissions

import "core:fmt"

Answer :: enum {
	No,
	Yes,
	Always, // only where it was offered
}

// Asks the user a question. `offer` says what "always" would mean; "" if that
// is no possible answer.
Ask_Proc :: #type proc(data: rawptr, question, offer: string) -> Answer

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
	wrap:         proc(data: rawptr) -> []string, // makes a new one for each command; nil: `wrapper`
	wrap_data:    rawptr,
	assume_yes:  bool,     // auto mode: --auto, --yes and /auto
	no_network:  bool,     // --no-network: no web pages either
	accept_edits: bool,    // change files without asking
	full_access: bool,     // any path and any action without asking, see `main.set_full_access`
	rules:       [dynamic]Rule,
	interactive: bool,     // a person can see the question and answer it
	ask:         Ask_Proc,
	ask_data:    rawptr,
	// Asks an open question; the answer is one of the options or any text, in
	// the temp allocator. May be nil.
	choose:      proc(data: rawptr, question: string, options: []string) -> (answer: string, ok: bool),
	warn:        proc(data: rawptr, message: string), // gets `ask_data`; may be nil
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
	Forbidden,
}

// Something with side effects.
Request :: struct {
	tool:     string,
	subject:  string, // see `judge`
	question: string,
	danger:   bool, // ask, whatever else allows it
	reading:  bool, // changes nothing here, so plan mode does not forbid it
	site:     string, // the start of the address, such as "https://example.org"
}

authorize :: proc(gate: ^Gate, request: Request) -> Decision {
	if gate.read_only && !request.reading {
		return .Read_Only
	}
	effect := judge(gate, request.tool, request.subject)
	is_edit := request.tool == "edit_file" || request.tool == "write_file"
	switch {
	case effect == .Deny:
		return .Forbidden
	case request.danger, effect == .Ask:
	case effect == .Allow, gate.full_access, gate.assume_yes, gate.accept_edits && is_edit:
		return .Allowed
	}
	if !gate.interactive || gate.ask == nil {
		return .No_Terminal
	}
	// A rule cannot overrule a danger or another rule, so do not offer one.
	offer := ""
	if !request.danger && effect != .Ask && request.tool != "" {
		switch {
		case is_edit:                      offer = "change files without asking in this session"
		case request.tool == COMMAND_TOOL: offer = "always run exactly this command in this folder"
		case request.site != "":           offer = fmt.tprintf("always read pages of %s in this folder", request.site)
		case:                              offer = "always allow this tool in this folder"
		}
	}
	switch gate.ask(gate.ask_data, request.question, offer) {
	case .No:
		return .Declined
	case .Yes:
	case .Always:
		if offer == "" {
			return .Declined
		}
		if is_edit {
			gate.accept_edits = true
		} else {
			is_command := request.tool == COMMAND_TOOL
			pattern := request.subject if is_command else ""
			if request.site != "" {
				pattern = fmt.tprintf("%s/*", request.site)
			}
			problem := remember_rule(gate, {
				effect = .Allow, tool = request.tool, folder = gate.root,
				pattern = pattern, exact = is_command,
			})
			if problem != "" && gate.warn != nil {
				gate.warn(gate.ask_data, problem)
			}
		}
	}
	return .Allowed
}

// Only an explicit yes counts.
is_yes :: proc(answer: string) -> bool {
	switch answer {
	case "y", "Y", "yes", "Yes", "YES":
		return true
	}
	return false
}

// The answer that a text means. Everything unclear is a no.
read_answer :: proc(text, offer: string) -> Answer {
	if is_yes(text) {
		return .Yes
	}
	if offer != "" && (text == "a" || text == "A" || text == "always") {
		return .Always
	}
	return .No
}

decision_message :: proc(decision: Decision) -> string {
	switch decision {
	case .Allowed:     return "allowed"
	case .Declined:    return "permission denied: the user declined this action"
	case .No_Terminal: return "permission denied: approval is required but there is no terminal to ask on (--auto allows it)"
	case .Forbidden:   return "permission denied: a rule of the user forbids this"
	case .Read_Only:   return "not done: the user turned on plan mode, which allows no changes and no commands. Look at files and describe a plan instead"
	}
	return "permission denied"
}

// How to run a command in the sandbox, for `Gate.isolation` .Sandboxed.
wrapper :: proc(gate: ^Gate) -> []string {
	return gate.wrap(gate.wrap_data) if gate.wrap != nil && gate.isolation == .Sandboxed else gate.wrapper
}
