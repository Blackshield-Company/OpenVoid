package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import "agent"
import "bundles"
import "config"
import "credentials"
import "hooks"
import "interrupt"
import "lsp"
import "mcp"
import "models"
import "notes"
import "permissions"
import "provider"
import "sandbox"
import "session"
import "skills"
import "textutil"
import "tools"
import "trust"
import "undo"
import "websearch"

VERSION :: "0.1.1"

EXIT_FAILURE     :: 1
EXIT_USAGE       :: 2
EXIT_INTERRUPTED :: 130

USAGE :: `OpenVoid - a terminal agent harness

Usage:
  openvoid [options]                 start an interactive session
  openvoid run [options] "<prompt>"  answer one prompt and exit; with - as the
                                     prompt, read it from standard input
  openvoid stdio                     a session for another program: JSON lines in
                                     and out, see docs/scripts.md
  openvoid acp [options]             work in an editor that speaks the Agent Client
                                     Protocol, see docs/editors.md
  openvoid app [--port N] [options]  open OpenVoid in a window of its own; 'app
                                     install' adds it to the menu of the desktop
  openvoid serve [--port N] [options]
                                     OpenVoid in the browser, also on your phone, and
                                     for other apps, see docs/apps.md; 'serve token'
                                     shows the token
  openvoid serve phone [address]     show a code that lets a phone in
  openvoid gateway                   answer in Telegram, Discord, Slack and Matrix
  openvoid gateway add <channel>     set one of them up
  openvoid bundle add <source>       install skills, commands, agents, hooks and MCP
                                     servers from a folder or a git repository
  openvoid bundle list               show them; 'bundle remove <name>' deletes one
  openvoid mcp login <server>        log in to an MCP server on the web in the browser
  openvoid mcp list                  show the servers; 'mcp logout <server>' forgets
                                     a login
  openvoid doctor                    check the settings, the server and the sandbox
  openvoid completion <shell>        completion for bash, zsh or fish
  openvoid sessions                  show earlier sessions in this folder
  openvoid export [id or name]       print a session as Markdown
  openvoid auth login anthropic      ask for an Anthropic API key and store it
  openvoid auth logout anthropic     delete the stored key
  openvoid trust list                show the trusted folders
  openvoid trust remove <path>       stop trusting a folder

Options:
  --provider <name>  openai (any compatible server, the default) or anthropic
  --model <name>     model to use, or a name from "models" in the settings
                     (default: the first one of the server, or
                     ` + config.DEFAULT_ANTHROPIC_MODEL + ` with anthropic)
  --base-url <url>   API of the openai provider
                     (default ` + config.DEFAULT_BASE_URL + `)
  --anthropic-base-url <url>
                     API of the anthropic provider, which gets your key
                     (default ` + config.DEFAULT_ANTHROPIC_BASE_URL + `)
  --auto, -y, --yes  auto mode: change files, run commands, read web pages and use
                     MCP tools without asking; clearly destructive commands
                     and the file tools on .env files and in .git still ask.
                     "auto": true in config.json makes it the default
  --no-auto          not in this session
  --accept-edits     change files without asking, but ask before commands
  --full-access      any file on this computer and any command, without asking
                     and without the sandbox; "full_access": true in
                     config.json makes it the default
  --no-full-access   not in this session
  --allow <rule>     allow a tool, or some uses: 'run_command:git log*'
  --deny <rule>      forbid it; both can be given more than once
  -c, --continue     go on with the latest session in this folder
  --resume <id>      go on with another one, by its id or name; see
                     'openvoid sessions'
  --fork             with one of these: go on in a copy of the session
  --output <format>  what run prints: text, json (one object at the end) or
                     stream-json (a line for everything that happens)
  -w, --worktree <name>
                     work in a git worktree of this repository with a branch of
                     that name; it is made if it does not exist
  --plan             start in plan mode: change nothing, run nothing
  --effort <level>   how hard the model works: low, medium, high, xhigh or max
  --max-turns <n>    model turns per prompt (default 100)
  --context-tokens <n>
                     size of the model's context; long conversations are
                     summarized before they reach it (default 128000, or
                     200000 with anthropic)
  --trust            trust this folder for this session, without asking
  --no-network       cut commands off from the network
  --no-mcp           do not start the servers in ~/.config/openvoid/mcp.json
  --plain            line by line instead of the full-screen interface
  --no-sandbox       run commands with your full rights
  -h, --help         show this help
  --version          show the version

Settings are read from ~/.config/openvoid/config.json, then from the
environment, then from the options. The variables are OPENVOID_PROVIDER;
OPENVOID_BASE_URL, OPENVOID_MODEL and OPENVOID_API_KEY for openai; and
OPENVOID_ANTHROPIC_BASE_URL, OPENVOID_ANTHROPIC_MODEL and ANTHROPIC_API_KEY
for anthropic; and OPENVOID_EFFORT. ANTHROPIC_API_KEY overrides the stored key.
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
	case .Completion:
		return completion_script(args.folder)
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
	if args.command == .Doctor {
		return doctor(real_home, root, args.flags)
	}
	if args.command == .Acp {
		return acp_command(real_home)
	}
	if args.command == .Serve || args.command == .App {
		return serve_command(real_home, args.port, args.full_access, args.command == .App)
	}
	if args.command == .Phone {
		return phone_command(real_home, args.port, args.folder)
	}
	if args.command == .App_Install {
		return install_app(real_home)
	}
	if args.command == .Serve_Token {
		token, token_problem := server_token(real_home)
		if token_problem != "" {
			fmt.eprintfln("openvoid: %s", token_problem)
			return EXIT_FAILURE
		}
		fmt.println(token)
		return 0
	}
	if args.command == .Bundle {
		return bundle_command(real_home, args.words, args.assume_yes)
	}
	if args.command == .Mcp {
		return mcp_command(real_home, args.words)
	}
	if args.command == .Gateway {
		return gateway_command(real_home) if args.folder == "" else gateway_add(real_home, root, args.folder)
	}
	ui: UI
	ui_init(&ui)
	ui.output = args.output
	@(static) pipe: Pipe // its thread is never joined
	if args.command == .Stdio {
		ui.output, ui.can_ask, ui.pipe = .Stream_Json, true, &pipe
		pipe_start(&pipe)
	}
	gate := permissions.Gate {
		root        = root,
		home        = real_home,
		credentials = credentials.path(home, startup),
		stores      = permissions.credential_stores(real_home, startup),
		assume_yes  = args.assume_yes,
		interactive = ui.can_ask,
		ask         = ui_ask,
		ask_data    = &ui,
		choose      = ui_choose,
		warn        = ui_warning,
		read_only   = args.plan,
		accept_edits = args.accept_edits,
	}
	if args.command == .Sessions {
		return show_sessions(real_home, root)
	}
	if args.command == .Export {
		return export_session(real_home, root, args.folder)
	}
	prompt := args.prompt
	if args.command == .Run && prompt == "-" {
		piped: string
		piped, root_ok = read_piped_prompt(startup)
		if !root_ok {
			fmt.eprintln("openvoid: there is no prompt on standard input")
			return EXIT_USAGE
		}
		prompt = piped
	}
	cfg, config_problem := config.load(home, config.from_environment(startup), args.flags, startup)
	if config_problem != "" {
		fmt.eprintfln("openvoid: %s", config_problem)
		return EXIT_USAGE
	}

	// --accept-edits asks for less than that.
	if cfg.auto && !args.no_auto && !args.accept_edits {
		gate.assume_yes = true
	}
	if (cfg.full_access || args.full_access) && !args.no_full_access {
		if args.no_network {
			fmt.eprintln("openvoid: --no-network needs the sandbox; add --no-full-access")
			return EXIT_USAGE
		}
		set_full_access(&gate)
	}

	// Only the user's own settings are read before this.
	if permissions.holds_credentials(&gate, root) {
		fmt.eprintln("openvoid: this folder holds credentials; start somewhere else")
		return EXIT_FAILURE
	}
	if !confirm_trust(&ui, real_home, root, args.trust) {
		return EXIT_FAILURE
	}
	worktree: Worktree
	if args.worktree != "" {
		problem: string
		if worktree, problem = worktree_find(root, args.worktree, startup); problem == "" {
			// The first folder may be only a part of the repository.
			if !permissions.within(root, worktree.main) && !confirm_trust(&ui, real_home, worktree.main, args.trust) {
				return EXIT_FAILURE
			}
			problem = worktree_open(&worktree, startup)
		}
		if problem == "" && os.set_working_directory(worktree.root) != nil {
			problem = "cannot enter the worktree"
		}
		if problem != "" {
			fmt.eprintfln("openvoid: %s", textutil.printable(problem, startup))
			return EXIT_FAILURE
		}
		root = worktree.root
		gate.root = root
		ui_notice(&ui, fmt.tprintf("%s worktree %s, branch %s", "new" if worktree.fresh else "in the", root, worktree.branch if worktree.branch != "" else "(none)"))
	}

	model_notice, model_problem := find_model(&cfg, startup)
	if model_problem != "" {
		fmt.eprintln(textutil.redact(model_problem, cfg.secrets, context.temp_allocator))
		return EXIT_FAILURE
	}
	if model_notice != "" {
		ui_notice(&ui, model_notice)
	}

	rules_problem: string
	if gate.rules, rules_problem = permissions.load_rules(real_home, startup); rules_problem != "" {
		fmt.eprintfln("openvoid: %s", textutil.printable(rules_problem, startup))
		return EXIT_USAGE
	}
	for text in args.allow {
		append(&gate.rules, permissions.parse_rule(.Allow, text))
	}
	for text in args.deny {
		append(&gate.rules, permissions.parse_rule(.Deny, text))
	}

	servers, server_secrets, servers_problem := mcp.load_config(home, startup)
	if servers_problem != "" {
		fmt.eprintfln("openvoid: %s", textutil.printable(servers_problem, startup))
		return EXIT_USAGE
	}
	if args.setup {
		text, came := pipe_setup(&pipe)
		if !came {
			return 0
		}
		more, more_secrets, setup_problem := mcp.parse("the setup", text, startup)
		if setup_problem != "" {
			fmt.eprintfln("openvoid: %s", textutil.printable(setup_problem, startup))
			return EXIT_USAGE
		}
		all := slice.clone_to_dynamic(servers, startup)
		next: for server in more {
			for own in servers {
				if own.name == server.name {
					continue next
				}
			}
			append(&all, server)
		}
		servers = all[:]
		server_secrets = slice.concatenate([][]string{server_secrets, more_secrets}, startup)
	}
	language_servers, languages_problem := lsp.load_config(home, startup)
	if languages_problem != "" {
		fmt.eprintfln("openvoid: %s", textutil.printable(languages_problem, startup))
		return EXIT_USAGE
	}
	user_hooks, hooks_problem := hooks.load_config(home, startup)
	if hooks_problem != "" {
		fmt.eprintfln("openvoid: %s", textutil.printable(hooks_problem, startup))
		return EXIT_USAGE
	}
	cfg.secrets = slice.concatenate([][]string{cfg.secrets, server_secrets}, startup)
	if !sandbox.seal_inherited_files() {
		fmt.eprintln("openvoid: cannot list the open files in /proc/self/fd")
		return EXIT_FAILURE
	}
	interrupt.install()
	// Before the limits below, which are for commands. A server is chosen by
	// the user and may need more.
	hub: mcp.Hub
	defer mcp.destroy(&hub)
	if len(servers) > 0 && !args.no_mcp {
		mcp.start(&hub, servers, &gate, ui_warning, &ui, startup)
		if interrupt.requested() {
			return EXIT_INTERRUPTED
		}
	}

	gate.no_network = args.no_network
	box: sandbox.Options
	if args.no_sandbox || gate.full_access {
		gate.isolation = .Disabled
	} else {
		if permissions.within(root, real_home) {
			// The sandbox can only hide what exists, and a command could create
			// the rest: settings of its own for the next start.
			os.mkdir_all(fmt.tprintf("%s/.config/openvoid", real_home), os.perm(0o700))
		}
		// First, so that the trial run of the sandbox includes it.
		sockets_isolated := sandbox.isolate_abstract_sockets()
		sandboxed: bool
		box = {root, real_home, gate.stores, !args.no_network, skill_folders(real_home, startup), worktree.git, worktree.git_own}
		gate.wrapper, sandboxed = sandbox.make_wrapper(box, startup)
		if sandboxed {
			gate.wrap, gate.wrap_data = sandbox.wrap, &box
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

	if gate.full_access {
		ui_notice(&ui, "full access: any file and any command, without asking (--no-full-access turns it off)")
	} else if cfg.auto && gate.assume_yes && !args.assume_yes {
		ui_notice(&ui, "auto mode: only risky actions ask (/auto or --no-auto turns it off)" if !gate.read_only else "auto mode starts when plan mode ends (--no-auto turns it off)")
	}

	resume_id := args.resume
	if resume_id == config.LATEST {
		latest := session.list(home, root, 1, startup)
		if len(latest) == 0 {
			fmt.eprintln("openvoid: there is no earlier session in this folder")
			return EXIT_FAILURE
		}
		resume_id = latest[0].id
	}
	transcript: session.Session
	restored: []provider.Message
	session_err: os.Error
	if resume_id != "" {
		problem: string
		if args.fork {
			// The original may be open elsewhere. It is only read.
			_, _, restored, problem = session.read(home, session.find(home, root, resume_id), root, startup)
			transcript = {secrets = cfg.secrets, allocator = context.allocator}
		} else {
			transcript, restored, problem = session.resume(home, session.find(home, root, resume_id), root, cfg.secrets, startup)
		}
		if problem != "" {
			fmt.eprintfln("openvoid: %s", textutil.printable(problem, startup))
			return EXIT_FAILURE
		}
		ui_notice(&ui, fmt.tprintf("continuing session %s, %d messages", resume_id, len(restored)))
	} else {
		transcript, session_err = session.open(home, cfg.secrets)
	}
	if session_err == nil {
		if args.fork {
			session_err = session.fork(&transcript, home, VERSION, cfg.model, root, restored)
		} else {
			session_err = session.write_start(&transcript, VERSION, cfg.model, root)
		}
	}
	if session_err != nil {
		ui_warning(&ui, fmt.tprintf("no session transcript: %s", os.error_string(session_err)))
	}
	defer session.close(&transcript)

	available: models.Models
	models.init(&available, &cfg, startup)
	defer models.destroy(&available)

	journal: undo.Journal
	defer undo.destroy(&journal)
	gate.changed, gate.changed_data = undo.record, &journal

	// Full access is for the model. A link in the project must not decide what is
	// sent before anyone has typed a word.
	project_gate := gate
	project_gate.full_access = false
	project_gate.credentials = credentials.path(home, startup)
	project_gate.stores = permissions.credential_stores(real_home, startup)
	instructions, sources := agent.load_instructions(&project_gate, real_home, startup)
	library := skills.load(&project_gate, real_home, startup)
	library.secrets = cfg.secrets
	book: notes.Book
	notes.init(&book, &gate, real_home, cfg.secrets, startup)
	instructions = strings.concatenate({instructions, skills.summary(&library, startup), notes.summary(&book, startup)}, startup)
	if worktree.root != "" && gate.isolation == .Sandboxed {
		instructions = strings.concatenate({instructions, "\n\nThis folder is a git worktree. Commits, branches and stashes work. When git says that it cannot create " +
			"packed-refs.lock, that is harmless: the command worked if its exit code is 0. Branches cannot be deleted from here."}, startup)
	}
	instructions = textutil.redact(instructions, cfg.secrets, startup)
	for source in sources {
		ui_notice(&ui, fmt.tprintf("instructions from %s", source))
	}

	languages: lsp.Servers
	lsp.init(&languages, language_servers, &gate, ui_warning, &ui, startup)
	defer lsp.destroy(&languages)

	a: agent.Agent
	options := agent.Options {
		model    = models.as_provider(&available),
		gate     = &gate,
		session  = &transcript if session_err == nil else nil,
		observer = ui_observer(&ui),
		secrets  = cfg.secrets,
		max_turns      = cfg.max_turns,
		context_tokens = cfg.context_tokens,
		max_thinking   = cfg.max_thinking,
		instructions   = instructions,
		hooks          = user_hooks,
		languages      = &languages,
		restored       = restored,
	}
	helpers := agent.Helpers{options = &options, own = library.agents}
	jobs := tools.Jobs{gate = &gate}
	defer tools.jobs_destroy(&jobs)
	searcher := websearch.Searcher{cfg.search, &gate}
	external := []tools.External{agent.helpers(&helpers, startup), skills.external(&library), tools.jobs_external(&jobs), notes.external(&book), websearch.external(&searcher), {&hub, mcp.specs(&hub, startup), mcp.call}}
	options.external = external
	if agent.init(&a, options) != nil {
		fmt.eprintln("openvoid: out of memory")
		return EXIT_FAILURE
	}
	defer agent.destroy(&a)

	if args.command == .Run {
		typed := prompt
		if expanded, is_skill := skills.expand(&library, prompt, startup); is_skill {
			prompt = expanded
		}
		from_server := false
		if typed == prompt {
			text, problem, is_prompt := mcp.expand(&hub, prompt, startup)
			if problem != "" {
				ui_error(&ui, problem)
				return EXIT_FAILURE
			}
			if is_prompt {
				prompt, from_server = textutil.redact(text, cfg.secrets, startup), true
			}
		}
		pictures: []provider.Image
		if args.prompt != "-" && !from_server { // piped text is data
			prompt, pictures = agent.attach(&gate, prompt, startup, typed = typed == prompt)
		}
		if ui.output == .Stream_Json {
			id := session.id(&transcript) if session_err == nil else ""
			emit({type = "start", session = id, workspace = root, model = models.current(&available).model})
		}
		started := time.tick_now()
		err := agent.run(&a, prompt, typed, pictures)
		code := report(&ui, err)
		if ui.output != .Text {
			emit_result(&ui, &a, err, code, time.tick_since(started))
		}
		return code
	}
	interactive := Interactive{agent = &a, ui = &ui, journal = &journal, hub = &hub, library = &library, jobs = &jobs, book = &book, models = &available, home = home}
	defer {
		delete(interactive.marks)
		for id in interactive.listed {
			delete(id)
		}
		delete(interactive.listed)
	}
	if args.command == .Stdio {
		return serve_stdio(&interactive, restored)
	}
	if !args.plain && can_use_full_screen(&ui) {
		code := full_screen(&interactive, restored)
		if session_err == nil && len(a.history) > 1 {
			fmt.eprintfln("To go on with this conversation: openvoid --resume %s", session.id(&transcript))
		}
		return code
	}
	return repl(&interactive)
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
	if ui_ask(ui, "Do you trust this folder?", "") != .Yes {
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

read_piped_prompt :: proc(allocator := context.allocator) -> (prompt: string, ok: bool) {
	if os.is_tty(os.stdin) {
		return
	}
	data, err := os.read_entire_file(os.stdin, allocator)
	prompt = strings.trim_space(string(data))
	return prompt, err == nil && prompt != ""
}

// Lifts the limits on paths, the sandbox and the questions. What stays: the
// user's own rules, plan mode, and a question before a disk or the home
// directory is wiped.
set_full_access :: proc(gate: ^permissions.Gate) {
	gate.full_access = true
	gate.credentials, gate.stores = "", nil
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

// Tells how a prompt ended, and returns the exit code for it.
report :: proc(ui: ^UI, err: provider.Error) -> int {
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

// What commands in the sandbox may read, so that the scripts of skills work.
skill_folders :: proc(home: string, allocator := context.allocator) -> []string {
	folders := make([dynamic]string, allocator)
	if own, ok := permissions.canonical(fmt.tprintf("%s/.config/openvoid/skills", home), allocator); ok {
		append(&folders, own)
	}
	for bundle in bundles.list(home, allocator) {
		append(&folders, bundle.directory)
	}
	return folders[:]
}
