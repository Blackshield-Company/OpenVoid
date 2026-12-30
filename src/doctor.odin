package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import "config"
import "gateway"
import "hooks"
import "lsp"
import "mcp"
import "permissions"
import "sandbox"
import "textutil"
import "tui"
import "web"

@(private = "file")
Report :: struct {
	failed: bool,
	color:  bool,
}

@(private = "file")
Verdict :: enum {
	Good,
	Note, // works, but something is missing
	Bad,
}

@(private = "file")
tell :: proc(r: ^Report, verdict: Verdict, format: string, args: ..any) {
	MARKS := [Verdict]string{.Good = "ok   ", .Note = "note ", .Bad = "FAIL "}
	COLORS := [Verdict]string{.Good = "\x1b[32m", .Note = "\x1b[33m", .Bad = "\x1b[1;31m"}
	mark := MARKS[verdict]
	if r.color {
		mark = fmt.tprintf("%s%s\x1b[0m", COLORS[verdict], mark)
	}
	fmt.printfln("%s%s", mark, textutil.printable(fmt.tprintf(format, ..args), context.temp_allocator))
	r.failed ||= verdict == .Bad
}

// `openvoid doctor`: whether everything is in place. Changes nothing, starts no
// MCP or language server, and sends no prompt.
doctor :: proc(home, root: string, flags: config.Overrides) -> int {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return EXIT_FAILURE
	}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	r := Report{color = os.is_tty(os.stdout) && os.get_env("NO_COLOR", context.temp_allocator) == ""}

	fmt.printfln("OpenVoid %s", VERSION)
	cfg, problem := config.load(home, config.from_environment(), flags)
	if problem != "" {
		tell(&r, .Bad, "settings: %s", problem)
	} else {
		tell(&r, .Good, "settings: %s with the model %s at %s", cfg.provider, cfg.model if cfg.model != "" else "(the first one of the server)", cfg.base_url)
		check_server(&r, &cfg)
		if cfg.full_access {
			tell(&r, .Note, "full access is on in config.json: no sandbox, and almost nothing asks")
		} else if cfg.auto {
			tell(&r, .Good, "auto mode is on in config.json: only risky actions ask")
		}
	}

	// The sandbox, as a session in this folder would have it.
	if _, found := sandbox.find_program("bwrap", context.temp_allocator); !found {
		tell(&r, .Note, "sandbox: bubblewrap (bwrap) is not installed, so each command needs your approval")
	} else if _, works := sandbox.make_wrapper({root, home, permissions.credential_stores(home), true, skill_folders(home), "", ""}); works {
		tell(&r, .Good, "sandbox: works")
	} else {
		tell(&r, .Note, "sandbox: bubblewrap does not work here, so each command needs your approval")
	}

	if rules, rules_problem := permissions.load_rules(home); rules_problem != "" {
		tell(&r, .Bad, "%s", rules_problem)
	} else if len(rules) > 0 {
		tell(&r, .Good, "rules: %d", len(rules))
	}
	if list, hooks_problem := hooks.load_config(home); hooks_problem != "" {
		tell(&r, .Bad, "%s", hooks_problem)
	} else if len(list) > 0 {
		tell(&r, .Good, "hooks: %d", len(list))
	}
	servers, _, servers_problem := mcp.load_config(home)
	if servers_problem != "" {
		tell(&r, .Bad, "%s", servers_problem)
	}
	for server in servers {
		if server.disabled {
			continue
		}
		if server.url != "" {
			tell(&r, .Good, "MCP server %s: a web service, not tried", server.name)
			continue
		}
		check_program(&r, fmt.tprintf("MCP server %s", server.name), server.command[0], .Bad)
	}
	languages, languages_problem := lsp.load_config(home)
	if languages_problem != "" {
		tell(&r, .Bad, "%s", languages_problem)
	}
	for server in languages {
		// Not from $PATH, see `lsp.start`.
		program := server.command[0]
		_, in_system := sandbox.find_program(program, context.temp_allocator)
		if strings.contains(program, "/") || in_system {
			check_program(&r, "language server", program, .Note)
		} else {
			tell(&r, .Note, "language server: %s is not in a system folder; if it is installed, write its whole path in language_servers.json", program)
		}
	}
	decoder: tui.Decoder
	if _, ui_problems := appearance_load(home, &decoder); ui_problems != "" {
		tell(&r, .Bad, "%s", ui_problems)
	}
	if os.exists(gateway.path(home)) {
		if chats, chats_problem := gateway.load(home); chats_problem != "" {
			tell(&r, .Bad, "%s", chats_problem)
		} else {
			for channel in chats.channels {
				tell(&r, .Good if len(channel.users) > 0 else .Note, "chats: %s, %d allowed users", channel.name, len(channel.users))
			}
			if chats.full_access {
				tell(&r, .Note, "chats have full access to this computer")
			}
		}
	}

	switch {
	case os.get_env("WAYLAND_DISPLAY", context.temp_allocator) != "":
		check_program(&r, "clipboard", "wl-copy", .Note)
	case os.get_env("DISPLAY", context.temp_allocator) != "":
		check_program(&r, "clipboard", "xclip", .Note)
	}
	if os.get_env("VISUAL", context.temp_allocator) == "" && os.get_env("EDITOR", context.temp_allocator) == "" {
		tell(&r, .Note, "Ctrl-G needs $EDITOR, which is not set")
	}
	// Everything of OpenVoid there is private.
	for name in ([]string{".config/openvoid", ".local/share/openvoid"}) {
		path := fmt.tprintf("%s/%s", home, name)
		if info, err := os.stat(path, context.temp_allocator); err == nil && info.mode & os.perm(0o077) != {} {
			tell(&r, .Note, "%s is open to other users of this computer; run: chmod 700 %s", path, path)
		}
	}
	return EXIT_FAILURE if r.failed else 0
}

@(private = "file")
check_program :: proc(r: ^Report, what, program: string, missing: Verdict) {
	found := os.is_file(program) if strings.contains(program, "/") else false
	path := os.get_env("PATH", context.temp_allocator)
	if !strings.contains(program, "/") {
		for folder in strings.split_iterator(&path, ":") {
			found ||= os.is_file(fmt.tprintf("%s/%s", folder, program))
		}
	}
	tell(r, .Good if found else missing, "%s: %s%s", what, program, "" if found else " is not installed")
}

// Asks for the list of models, which costs nothing.
@(private = "file")
check_server :: proc(r: ^Report, cfg: ^config.Config) {
	if cfg.provider == .Anthropic {
		tell(r, .Good if cfg.api_key != "" else .Bad, "Anthropic: a key is %sset; it was not tried", "" if cfg.api_key != "" else "not ")
		return
	}
	headers := make([dynamic]string, context.temp_allocator)
	if cfg.api_key != "" {
		append(&headers, fmt.tprintf("Authorization: Bearer %s", cfg.api_key))
	}
	reply := web.request("GET", fmt.tprintf("%s/models", strings.trim_right(cfg.base_url, "/")), headers[:], timeout = 10 * time.Second)
	switch {
	case reply.status == 0:
		tell(r, .Bad, "server: %s", textutil.redact(reply.problem, cfg.secrets, context.temp_allocator))
	case reply.status == 401, reply.status == 403:
		tell(r, .Bad, "server: it refuses the key (status %d)", reply.status)
	case reply.status != 200:
		tell(r, .Note, "server: it answers, but does not list its models (status %d)", reply.status)
	case cfg.model == "":
		tell(r, .Good, "server: it answers; OpenVoid takes its first model")
	case !strings.contains(reply.body, fmt.tprintf("%q", cfg.model)):
		tell(r, .Note, "server: it answers, but its list does not have %s", cfg.model)
	case:
		tell(r, .Good, "server: it answers and has the model")
	}
}

// `openvoid completion <shell>`: the options and commands from the help text.
completion_script :: proc(shell: string) -> int {
	options := make([dynamic]string, context.temp_allocator)
	commands := make([dynamic]string, context.temp_allocator)
	rest := USAGE
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "  openvoid ") {
			word, _, _ := strings.partition(line[len("  openvoid "):], " ")
			if word != "" && word[0] != '[' && !slice.contains(commands[:], word) {
				append(&commands, word)
			}
		} else if strings.has_prefix(line, "  -") {
			for word in strings.fields(line[:min(len(line), 24)], context.temp_allocator) {
				if strings.has_prefix(word, "--") {
					append(&options, strings.trim_right(word, ","))
				}
			}
		}
	}
	names := strings.join(commands[:], " ", context.temp_allocator)
	flags := strings.join(options[:], " ", context.temp_allocator)
	switch shell {
	case "bash", "zsh":
		if shell == "zsh" {
			fmt.println("autoload -U +X bashcompinit && bashcompinit")
		}
		fmt.printfln(`_openvoid() {{
	local word="${{COMP_WORDS[COMP_CWORD]}" before="${{COMP_WORDS[COMP_CWORD-1]}"
	case "$before" in
	--output) COMPREPLY=($(compgen -W "text json stream-json" -- "$word")); return ;;
	--effort) COMPREPLY=($(compgen -W "low medium high xhigh max" -- "$word")); return ;;
	--provider) COMPREPLY=($(compgen -W "openai anthropic" -- "$word")); return ;;
	gateway) COMPREPLY=($(compgen -W "add" -- "$word")); return ;;
	add) [[ "${{COMP_WORDS[1]}" == gateway ]] && COMPREPLY=($(compgen -W "telegram discord slack matrix" -- "$word")); return ;;
	bundle) COMPREPLY=($(compgen -W "add list remove" -- "$word")); return ;;
	completion) COMPREPLY=($(compgen -W "bash zsh fish" -- "$word")); return ;;
	auth) COMPREPLY=($(compgen -W "login logout" -- "$word")); return ;;
	trust) COMPREPLY=($(compgen -W "list remove" -- "$word")); return ;;
	esac
	if [[ "$word" == -* ]]; then COMPREPLY=($(compgen -W "%s" -- "$word"))
	elif ((COMP_CWORD == 1)); then COMPREPLY=($(compgen -W "%s" -- "$word")); fi
}
complete -o default -F _openvoid openvoid`, flags, names)
	case "fish":
		fmt.println("complete -c openvoid -f")
		fmt.printfln("complete -c openvoid -n __fish_use_subcommand -a '%s'", names)
		for option in options {
			fmt.printfln("complete -c openvoid -l %s", option[2:])
		}
		fmt.println(`complete -c openvoid -l output -x -a 'text json stream-json'
complete -c openvoid -l effort -x -a 'low medium high xhigh max'
complete -c openvoid -l provider -x -a 'openai anthropic'
complete -c openvoid -n '__fish_seen_subcommand_from gateway' -a 'add telegram discord slack matrix'
complete -c openvoid -n '__fish_seen_subcommand_from bundle' -F -a 'add list remove'
complete -c openvoid -n '__fish_seen_subcommand_from completion' -a 'bash zsh fish'
complete -c openvoid -n '__fish_seen_subcommand_from auth' -a 'login logout anthropic'
complete -c openvoid -n '__fish_seen_subcommand_from trust' -a 'list remove'`)
	case:
		fmt.eprintln("openvoid: use 'openvoid completion bash' (or zsh, fish)")
		return EXIT_USAGE
	}
	return 0
}
