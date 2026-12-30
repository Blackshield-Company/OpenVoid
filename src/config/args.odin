package config

import "core:fmt"
import "core:strings"

Command :: enum {
	Repl,
	Run,
	Help,
	Version,
	Login,
	Logout,
	Trust_List,
	Trust_Remove,
	Sessions,
	Export,
	Stdio,
	Gateway,
	Doctor,
	Completion,
	Bundle,
	Mcp,
	Acp,
	Serve,
	App,
	App_Install,
	Phone,
	Serve_Token,
}

LATEST :: "latest"

// What `run` prints on stdout.
Output :: enum {
	Text,
	Json,        // one object at the end
	Stream_Json, // a line for everything that happens
}

Args :: struct {
	command:    Command,
	prompt:     string,
	flags:      Overrides,
	assume_yes: bool,
	no_auto: bool, // for this session, whatever config.json says
	trust:      bool,   // --trust: this session only
	no_sandbox: bool,
	accept_edits: bool,
	full_access, no_full_access: bool, // for this session, whatever config.json says
	allow, deny:  []string, // rules, see `permissions.parse_rule`
	no_network: bool,   // for commands
	folder:     string, // of `trust remove`; the session of `export`; the channel of `gateway add`; a shell; the address for a phone
	words:      []string, // after `bundle`
	worktree:   string, // the name of one, "" for the current folder
	port:       string, // of `serve` and `app`
	setup:      bool,     // `stdio`: another program says more before the start
	no_mcp:     bool,
	plain:      bool,
	output:     Output,
	plan:       bool,   // start in plan mode
	resume:     string, // a session id, a name, or LATEST
	fork:       bool,   // go on in a copy of it
}

// Parses arguments, without the program name. `problem` is empty on success.
parse_args :: proc(argv: []string, allocator := context.allocator) -> (args: Args, problem: string) {
	have_prompt, only_positional: bool
	allow := make([dynamic]string, allocator)
	deny := make([dynamic]string, allocator)

	for i := 0; i < len(argv); i += 1 {
		arg := argv[i]

		if only_positional || !strings.has_prefix(arg, "-") || arg == "-" {
			switch {
			case args.command == .Repl && arg == "run" && !only_positional:
				args.command = .Run
			case args.command == .Repl && arg == "auth" && !only_positional:
				return parse_auth(argv[i + 1:])
			case args.command == .Repl && arg == "trust" && !only_positional:
				return parse_trust(argv[i + 1:])
			case args.command == .Repl && arg == "sessions" && !only_positional:
				args.command = .Sessions
			case args.command == .Repl && arg == "stdio" && !only_positional:
				args.command = .Stdio
			case args.command == .Repl && arg == "acp" && !only_positional:
				args.command = .Acp
			case args.command == .Repl && arg == "serve" && !only_positional:
				args.command = .Serve
			case args.command == .Repl && arg == "app" && !only_positional:
				args.command = .App
			case args.command == .Serve && arg == "token":
				args.command = .Serve_Token
			case args.command == .Serve && arg == "phone":
				args.command = .Phone
			case args.command == .Phone && args.folder == "":
				args.folder = arg
			case args.command == .App && arg == "install":
				args.command = .App_Install
			case args.command == .Repl && arg == "doctor" && !only_positional:
				args.command = .Doctor
			case args.command == .Repl && arg == "completion" && !only_positional:
				return {command = .Completion, folder = argv[i + 1] if i + 1 < len(argv) else ""}, ""
			case args.command == .Repl && arg == "gateway" && !only_positional:
				return parse_gateway(argv[i + 1:])
			case args.command == .Repl && arg == "bundle" && !only_positional:
				return parse_bundle(argv[i + 1:], allocator)
			case args.command == .Repl && arg == "mcp" && !only_positional:
				return parse_mcp(argv[i + 1:])
			case args.command == .Repl && arg == "export" && !only_positional:
				args.command = .Export
			case args.command == .Export && args.folder == "":
				args.folder = arg
			case args.command == .Run && !have_prompt:
				args.prompt = arg
				have_prompt = true
			case args.command == .Run:
				return {}, "run takes a single prompt; put it in quotes"
			case:
				return {}, fmt.aprintf("unknown command %q", arg, allocator = allocator)
			}
			continue
		}

		name, _, inline_value := strings.partition(arg, "=")
		has_inline := strings.contains(arg, "=")

		switch name {
		case "--provider", "--model", "--base-url", "--anthropic-base-url", "--context-tokens", "--max-turns", "--effort", "--resume", "--allow", "--deny", "--output", "--port", "--worktree", "-w":
			value := inline_value
			if !has_inline {
				i += 1
				if i < len(argv) {
					value = argv[i]
				}
			}
			if value == "" {
				return {}, fmt.aprintf("%s needs a value", name, allocator = allocator)
			}
			switch name {
			case "--provider":           args.flags.provider = value
			case "--model":              args.flags.model = value
			case "--base-url":           args.flags.base_url = value
			case "--context-tokens":     args.flags.context_tokens = value
			case "--max-turns":          args.flags.max_turns = value
			case "--effort":             args.flags.effort = value
			case "--resume":             args.resume = value
			case "--output":
				switch value {
				case "text":        args.output = .Text
				case "json":        args.output = .Json
				case "stream-json": args.output = .Stream_Json
				case:               return {}, "--output is text, json or stream-json"
				}
			case "--worktree", "-w":     args.worktree = value
			case "--port":               args.port = value
			case "--allow":              append(&allow, value)
			case "--deny":               append(&deny, value)
			case "--anthropic-base-url": args.flags.anthropic_base_url = value
			}
			continue
		}

		switch arg {
		case "--":
			only_positional = true
		case "--help", "-h":
			return {command = .Help}, ""
		case "--version":
			return {command = .Version}, ""
		case "--yes", "-y", "--auto": // the last one of these and --no-auto counts
			args.assume_yes, args.no_auto = true, false
		case "--no-auto":
			args.assume_yes, args.no_auto = false, true
		case "--trust":
			args.trust = true
		case "--continue", "-c":
			args.resume = LATEST
		case "--fork":
			args.fork = true
		case "--accept-edits":
			args.accept_edits = true
		case "--full-access":
			args.full_access = true
		case "--no-full-access":
			args.no_full_access = true
		case "--plan":
			args.plan = true
		case "--no-sandbox":
			args.no_sandbox = true
		case "--plain":
			args.plain = true
		case "--setup":
			args.setup = true
		case "--no-mcp":
			args.no_mcp = true
		case "--no-network":
			args.no_network = true
		case:
			// Without the value, which might be a key.
			return {}, fmt.aprintf("unknown option %q", name, allocator = allocator)
		}
	}

	if args.command == .Run && strings.trim_space(args.prompt) == "" {
		return {}, "run needs a prompt"
	}
	if args.output != .Text && args.command != .Run {
		return {}, "--output is for 'openvoid run'"
	}
	if args.setup && args.command != .Stdio {
		return {}, "--setup is for 'openvoid stdio'"
	}
	if args.worktree != "" && args.command != .Repl && args.command != .Run && args.command != .Stdio {
		return {}, "--worktree is for sessions and 'openvoid run'"
	}
	if args.port != "" && args.command != .Serve && args.command != .App && args.command != .Phone {
		return {}, "--port is for 'openvoid serve' and 'openvoid app'"
	}
	if (args.command == .Acp || args.command == .Serve || args.command == .App) && (args.resume != "" || args.plain) {
		return {}, "the editor or app chooses the session"
	}
	if args.fork && args.resume == "" {
		return {}, "--fork needs --continue or --resume"
	}
	if args.no_sandbox && args.no_network {
		return {}, "--no-network needs the sandbox; it cannot be used with --no-sandbox"
	}
	if args.full_access && args.no_full_access {
		return {}, "--full-access and --no-full-access exclude each other"
	}
	if args.full_access && args.no_network {
		return {}, "--no-network needs the sandbox; it cannot be used with --full-access"
	}
	args.allow, args.deny = allow[:], deny[:]
	return
}

// The words after "auth". Problems do not repeat them: someone may have put
// the key there.
@(private)
parse_auth :: proc(words: []string) -> (args: Args, problem: string) {
	for word in words {
		if word == "--help" || word == "-h" {
			return {command = .Help}, ""
		}
	}
	if len(words) == 2 && words[1] == "anthropic" {
		switch words[0] {
		case "login":  return {command = .Login}, ""
		case "logout": return {command = .Logout}, ""
		}
	}
	return {}, "use 'openvoid auth login anthropic' or 'openvoid auth logout anthropic'; the key is asked for, never an argument"
}

// The words after "bundle".
@(private)
parse_bundle :: proc(words: []string, allocator := context.allocator) -> (args: Args, problem: string) {
	args.command = .Bundle
	rest := make([dynamic]string, allocator)
	for word in words {
		switch word {
		case "--help", "-h": return {command = .Help}, ""
		case "--yes", "-y":  args.assume_yes = true
		case:                append(&rest, word)
		}
	}
	args.words = rest[:]
	switch {
	case len(rest) == 0, len(rest) == 1 && rest[0] == "list":
		return
	case len(rest) == 2 && (rest[0] == "add" || rest[0] == "remove") && rest[1] != "" && rest[1][0] != '-':
		return
	}
	return {}, "use 'openvoid bundle list', 'openvoid bundle add <folder or git address>' or 'openvoid bundle remove <name>'"
}

// The words after "mcp".
@(private)
parse_mcp :: proc(words: []string) -> (args: Args, problem: string) {
	usable := len(words) == 0
	for word, i in words {
		switch {
		case word == "--help" || word == "-h":
			return {command = .Help}, ""
		case word == "" || word[0] == '-':
			usable = false
		case i == 0:
			usable = (word == "list" && len(words) == 1) || (word == "logout" && len(words) == 2) || (word == "login" && len(words) >= 2)
		}
		if !usable {
			break
		}
	}
	if !usable {
		return {}, "use 'openvoid mcp list', 'openvoid mcp login <server> [scopes]' or 'openvoid mcp logout <server>'"
	}
	return {command = .Mcp, words = words}, ""
}

// The words after "gateway".
@(private)
parse_gateway :: proc(words: []string) -> (args: Args, problem: string) {
	for word in words {
		if word == "--help" || word == "-h" {
			return {command = .Help}, ""
		}
	}
	switch {
	case len(words) == 0:
		return {command = .Gateway}, ""
	case len(words) == 2 && words[0] == "add":
		return {command = .Gateway, folder = words[1]}, ""
	}
	return {}, "use 'openvoid gateway' or 'openvoid gateway add telegram' (or discord, slack, matrix)"
}

// The words after "trust".
@(private)
parse_trust :: proc(words: []string) -> (args: Args, problem: string) {
	for word in words {
		if word == "--help" || word == "-h" {
			return {command = .Help}, ""
		}
	}
	switch {
	case len(words) == 1 && words[0] == "list":
		return {command = .Trust_List}, ""
	case len(words) == 2 && words[0] == "remove" && words[1] != "":
		return {command = .Trust_Remove, folder = words[1]}, ""
	}
	return {}, "use 'openvoid trust list' or 'openvoid trust remove <path>'"
}
