package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"

import "agent"
import "config"
import "credentials"
import "interrupt"
import "permissions"
import "provider"
import "sandbox"
import "session"
import "textutil"
import "trust"

VERSION :: "0.1.0"

EXIT_FAILURE     :: 1
EXIT_USAGE       :: 2
EXIT_INTERRUPTED :: 130

USAGE :: `OpenVoid - a terminal agent harness

Usage:
  openvoid [options]                 start an interactive session
  openvoid run [options] "<prompt>"  answer one prompt and exit
  openvoid auth login anthropic      ask for an Anthropic API key and store it
  openvoid auth logout anthropic     delete the stored key
  openvoid trust list                show the trusted folders
  openvoid trust remove <path>       stop trusting a folder

Options:
  --provider <name>  openai (any compatible server, the default) or anthropic
  --model <name>     model to use (default ` + config.DEFAULT_MODEL + `,
                     or ` + config.DEFAULT_ANTHROPIC_MODEL + ` with anthropic)
  --base-url <url>   API of the openai provider
                     (default ` + config.DEFAULT_BASE_URL + `)
  --anthropic-base-url <url>
                     API of the anthropic provider, which gets your key
                     (default ` + config.DEFAULT_ANTHROPIC_BASE_URL + `)
  -y, --yes          allow file writes and commands without asking; clearly
                     destructive commands, .env files and .git still ask
  --trust            trust this folder for this session, without asking
  --no-network       cut commands off from the network
  --no-sandbox       run commands with your full rights
  -h, --help         show this help
  --version          show the version

Settings are read from ~/.config/openvoid/config.json, then from the
environment, then from the options. The variables are OPENVOID_PROVIDER;
OPENVOID_BASE_URL, OPENVOID_MODEL and OPENVOID_API_KEY for openai; and
OPENVOID_ANTHROPIC_BASE_URL, OPENVOID_ANTHROPIC_MODEL and ANTHROPIC_API_KEY
for anthropic. ANTHROPIC_API_KEY overrides the stored key.
The workspace is the current directory.
`

main :: proc() {
	os.exit(run())
}

run :: proc() -> int {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		fmt.eprintln("openvoid: out of memory")
		return EXIT_FAILURE
	}
	defer virtual.arena_destroy(&arena)
	startup := virtual.arena_allocator(&arena)

	args, usage_problem := config.parse_args(os.args[1:], startup)
	if usage_problem != "" {
		fmt.eprintfln("openvoid: %s\nTry 'openvoid --help'.", usage_problem)
		return EXIT_USAGE
	}
	#partial switch args.command {
	case .Help:
		fmt.print(USAGE)
		return 0
	case .Version:
		fmt.println("openvoid", VERSION)
		return 0
	}

	home := os.get_env("HOME", startup)
	if home == "" {
		fmt.eprintln("openvoid: HOME is not set")
		return EXIT_FAILURE
	}
	#partial switch args.command {
	case .Login:
		return login(home)
	case .Logout:
		return logout(home)
	case .Trust_List:
		return trust_list(home)
	case .Trust_Remove:
		return trust_remove(home, args.folder)
	}

	// Nothing in the folder is read, and no model is contacted, before the
	// user trusts it.
	root, root_ok := permissions.canonical(".", startup)
	if !root_ok {
		fmt.eprintln("openvoid: cannot resolve the current directory")
		return EXIT_FAILURE
	}
	real_home, home_ok := permissions.canonical(home, startup)
	if !home_ok {
		fmt.eprintln("openvoid: cannot resolve HOME")
		return EXIT_FAILURE
	}
	ui: UI
	ui_init(&ui)
	gate := permissions.Gate {
		root        = root,
		home        = real_home,
		credentials = credentials.path(home, startup),
		stores      = permissions.credential_stores(real_home, startup),
		assume_yes  = args.assume_yes,
		interactive = ui.can_ask,
		ask         = ui_ask,
		ask_data    = &ui,
	}
	if permissions.holds_credentials(&gate, root) {
		fmt.eprintln("openvoid: this folder holds credentials; start somewhere else")
		return EXIT_FAILURE
	}
	if !confirm_trust(&ui, real_home, root, args.trust) {
		return EXIT_FAILURE
	}

	cfg, config_problem := config.load(home, config.from_environment(startup), args.flags, startup)
	if config_problem != "" {
		fmt.eprintfln("openvoid: %s", config_problem)
		return EXIT_USAGE
	}

	if args.no_sandbox {
		gate.isolation = .Disabled
	} else {
		if !sandbox.seal_inherited_files() {
			fmt.eprintln("openvoid: cannot list the open files in /proc/self/fd")
			return EXIT_FAILURE
		}
		// First, so that the trial run of the sandbox includes it.
		sockets_isolated := sandbox.isolate_abstract_sockets()
		sandboxed: bool
		gate.wrapper, sandboxed = sandbox.make_wrapper({root, real_home, gate.stores, !args.no_network}, startup)
		if sandboxed {
			gate.isolation = .Sandboxed
			if !sockets_isolated && !args.no_network {
				ui_warning(&ui, "this kernel cannot keep commands away from abstract Unix sockets, such as that of the X server; " +
					"--no-network does")
			}
		} else if args.no_network {
			fmt.eprintln("openvoid: --no-network needs bubblewrap (bwrap), which is missing or does not work here")
			return EXIT_FAILURE
		} else {
			ui_warning(&ui, "bubblewrap (bwrap) is missing or does not work here, so commands are not sandboxed; " +
				"each one needs your approval, even with --yes")
		}
	}

	transcript, session_err := session.open(home, cfg.secrets, startup)
	if session_err == nil {
		session_err = session.write_start(&transcript, VERSION, cfg.model, root)
	}
	if session_err != nil {
		ui_warning(&ui, fmt.tprintf("no session transcript: %s", os.error_string(session_err)))
	}
	defer session.close(&transcript, startup)

	model: provider.Provider
	switch cfg.provider {
	case .OpenAI:
		model = provider.openai_make(cfg.base_url, cfg.model, cfg.api_key)
	case .Anthropic:
		model = provider.anthropic_make(cfg.base_url, cfg.model, cfg.api_key)
	}
	defer model.destroy(model.data)

	a: agent.Agent
	if agent.init(&a, {
		model    = model,
		gate     = &gate,
		session  = &transcript if session_err == nil else nil,
		observer = ui_observer(&ui),
		secrets  = cfg.secrets,
	}) != nil {
		fmt.eprintln("openvoid: out of memory")
		return EXIT_FAILURE
	}
	defer agent.destroy(&a)

	interrupt.install()
	if args.command == .Run {
		return prompt_once(&a, &ui, args.prompt)
	}
	return repl(&a, &ui, cfg.model)
}

// Asks whether to trust the folder, unless that is already settled.
confirm_trust :: proc(ui: ^UI, home, root: string, for_session: bool) -> bool {
	EXPOSES :: "This folder contains far more than one project. Trusting it exposes everything inside."

	once := trust.never_remembered(root, home)
	if once && for_session {
		ui_warning(ui, EXPOSES)
	}
	if for_session {
		return true
	}
	trusted, problem := trust.is_trusted(home, root)
	if problem != "" {
		ui_warning(ui, problem)
	}
	if trusted {
		return true
	}

	shown := textutil.printable_line(root, context.temp_allocator)
	if !ui.can_ask {
		fmt.eprintfln(
			"openvoid: %s is not a trusted folder, and there is no terminal to ask on.\n" +
			"Start openvoid there in a terminal, or pass --trust to trust it for this session. --yes does not do that.",
			shown,
		)
		return false
	}
	fmt.eprintfln("Folder: %s\n\nOpenVoid may read, change and run things in this folder and its subfolders,\nand sends what it reads to the model.", shown)
	if once {
		fmt.eprintln("\nWarning: " + EXPOSES + "\nYour answer counts for this session only.")
	}
	fmt.eprintln()
	if !ui_ask(ui, "Do you trust this folder?") {
		fmt.eprintln("Not trusted. Nothing was read or sent.")
		return false
	}
	if !once {
		if problem = trust.remember(home, root); problem != "" {
			ui_warning(ui, fmt.tprintf("trusted for this session only: %s", problem))
		}
	}
	return true
}

trust_list :: proc(home: string) -> int {
	folders, problem := trust.load(home, context.temp_allocator)
	if problem != "" {
		fmt.eprintfln("openvoid: %s", problem)
		return EXIT_FAILURE
	}
	if len(folders) == 0 {
		fmt.eprintln("No folder is trusted.")
	}
	for folder in folders {
		fmt.println(textutil.printable_line(folder, context.temp_allocator))
	}
	return 0
}

trust_remove :: proc(home, folder: string) -> int {
	// The folder may be gone, and then only its name can be compared.
	name, exists := permissions.canonical(folder, context.temp_allocator)
	if !exists {
		name = folder
		if !os.is_absolute_path(name) {
			current, _ := os.get_working_directory(context.temp_allocator)
			name = fmt.tprintf("%s/%s", current, folder)
		}
		name, _ = os.clean_path(name, context.temp_allocator)
	}
	shown := textutil.printable_line(name, context.temp_allocator)

	found, problem := trust.forget(home, name)
	if problem != "" {
		fmt.eprintfln("openvoid: %s", problem)
		return EXIT_FAILURE
	}
	if found {
		fmt.eprintfln("Removed %s.", shown)
	} else {
		fmt.eprintfln("openvoid: %s is not on the list", shown)
	}
	real_home, _ := permissions.canonical(home, context.temp_allocator)
	if covered, _ := trust.is_trusted(real_home, name); covered {
		fmt.eprintln("It is still trusted, because a folder above it is on the list.")
	}
	return 0 if found else EXIT_FAILURE
}

login :: proc(home: string) -> int {
	if !os.is_tty(os.stdin) {
		fmt.eprintln("openvoid: auth login needs a terminal to ask for the key")
		return EXIT_USAGE
	}
	// Without the handler, Ctrl-C would leave the terminal without echo.
	interrupt.install()
	key, ok := credentials.read_secret(os.stdin, os.stderr, "Anthropic API key (not shown): ", context.temp_allocator)
	if interrupt.requested() {
		return EXIT_INTERRUPTED
	}
	if !ok {
		fmt.eprintln("openvoid: could not read the key; nothing was stored")
		return EXIT_FAILURE
	}
	if problem := credentials.key_problem(key); problem != "" {
		fmt.eprintfln("openvoid: %s; nothing was stored", problem)
		return EXIT_FAILURE
	}
	path := credentials.path(home, context.temp_allocator)
	if err := credentials.store(home, key); err != nil {
		fmt.eprintfln("openvoid: cannot write %s: %s", path, os.error_string(err))
		return EXIT_FAILURE
	}
	fmt.eprintfln("Stored in %s. The key was not checked with Anthropic.", path)
	note_environment_key()
	return 0
}

logout :: proc(home: string) -> int {
	path := credentials.path(home, context.temp_allocator)
	existed, err := credentials.remove(home)
	if err != nil {
		fmt.eprintfln("openvoid: cannot delete %s: %s", path, os.error_string(err))
		return EXIT_FAILURE
	}
	if existed {
		fmt.eprintfln("Deleted %s. The key itself stays valid until you revoke it at Anthropic.", path)
	} else {
		fmt.eprintln("No key was stored.")
	}
	note_environment_key()
	return 0
}

note_environment_key :: proc() {
	if os.get_env(config.ENV_ANTHROPIC_API_KEY, context.temp_allocator) != "" {
		fmt.eprintln("Note: " + config.ENV_ANTHROPIC_API_KEY + " is set and is used instead of a stored key.")
	}
}

prompt_once :: proc(a: ^agent.Agent, ui: ^UI, prompt: string) -> int {
	err := agent.run(a, prompt)
	ui_end_line(ui)
	switch err.kind {
	case .None:
		return 0
	case .Interrupted:
		fmt.eprintln("interrupted")
		return EXIT_INTERRUPTED
	case .Failed:
		ui_error(ui, err.message)
	}
	return EXIT_FAILURE
}

// Reads prompts until /exit or end of input. Errors do not end the session.
repl :: proc(a: ^agent.Agent, ui: ^UI, model: string) -> int {
	ui_banner(ui)
	if ui.can_ask {
		fmt.eprintfln("OpenVoid %s, model %s, workspace %s\n/exit or Ctrl-D quits, Ctrl-C stops a reply.", VERSION, model, a.gate.root)
	}
	for {
		free_all(context.temp_allocator)
		if ui.can_ask {
			fmt.eprint("\n> ")
		}
		line, ok := read_line(context.temp_allocator)
		if !ok {
			if ui.can_ask {
				fmt.eprintln()
			}
			return EXIT_INTERRUPTED if interrupt.requested() else 0
		}
		switch line {
		case "":
			continue
		case "/exit":
			return 0
		}
		prompt_once(a, ui, line)
		interrupt.reset()
	}
}
