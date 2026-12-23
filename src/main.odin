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
import "session"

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

Options:
  --provider <name>  openai (any compatible server, the default) or anthropic
  --model <name>     model to use (default ` + config.DEFAULT_MODEL + `,
                     or ` + config.DEFAULT_ANTHROPIC_MODEL + ` with anthropic)
  --base-url <url>   API of the openai provider
                     (default ` + config.DEFAULT_BASE_URL + `)
  --anthropic-base-url <url>
                     API of the anthropic provider, which gets your key
                     (default ` + config.DEFAULT_ANTHROPIC_BASE_URL + `)
  -y, --yes          allow file writes and commands without asking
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
	}

	cfg, config_problem := config.load(home, config.from_environment(startup), args.flags, startup)
	if config_problem != "" {
		fmt.eprintfln("openvoid: %s", config_problem)
		return EXIT_USAGE
	}
	root, root_ok := permissions.canonical(".", startup)
	if !root_ok {
		fmt.eprintln("openvoid: cannot resolve the current directory")
		return EXIT_FAILURE
	}

	ui: UI
	ui_init(&ui)
	gate := permissions.Gate {
		root        = root,
		credentials = credentials.path(home, startup),
		assume_yes  = args.assume_yes,
		interactive = ui.can_ask,
		ask         = ui_ask,
		ask_data    = &ui,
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
