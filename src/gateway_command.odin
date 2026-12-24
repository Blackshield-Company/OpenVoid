package main

import "core:fmt"
import "core:os"
import "core:strings"

import "credentials"
import "gateway"
import "interrupt"
import "sandbox"

// `openvoid gateway`: answers chats until Ctrl-C.
gateway_command :: proc(home: string) -> int {
	g := gateway.Gateway{home = home}
	problem: string
	if g.config, problem = gateway.load(home); problem != "" {
		fmt.eprintfln("openvoid: %s", problem)
		return EXIT_USAGE
	}
	program, err := os.get_executable_path(context.allocator)
	if err != nil {
		fmt.eprintln("openvoid: cannot find its own program")
		return EXIT_FAILURE
	}
	g.program = program
	commands := make([dynamic]string)
	for command in builtin_commands() {
		append(&commands, strings.clone(command.name))
	}
	append(&commands, "/new", "/stop", "/folder", "/start", "/every", "/at")
	g.commands = commands[:]
	secrets := make([dynamic]string)
	for channel in g.config.channels {
		description, _ := gateway.describe(channel.name)
		for field in description.fields {
			if field.secret {
				append(&secrets, channel.values[field.name])
			}
		}
	}
	g.secrets = secrets[:]
	if !sandbox.seal_inherited_files() {
		fmt.eprintln("openvoid: cannot list the open files in /proc/self/fd")
		return EXIT_FAILURE
	}
	interrupt.install(terminate = true)
	gateway.log("the chats work in %s%s", g.config.folder, " with FULL ACCESS to this computer" if g.config.full_access else "")
	gateway.serve(&g)
	return 0
}

// `openvoid gateway add <channel>`: asks for what it needs.
gateway_add :: proc(home, folder, name: string) -> int {
	description, ok := gateway.describe(name)
	if !ok {
		fmt.eprintln("openvoid: the channels are telegram, discord, slack and matrix")
		return EXIT_USAGE
	}
	if !os.is_tty(os.stdin) || !os.is_tty(os.stderr) {
		fmt.eprintln("openvoid: this needs a terminal; keys are never arguments")
		return EXIT_USAGE
	}
	fmt.eprintfln("%s\n", description.help)
	settings := gateway.Settings{name = name, values = make(map[string]string, context.temp_allocator)}
	for field in description.fields {
		if field.preset != "" {
			continue
		}
		value: string
		if field.secret {
			value, ok = credentials.read_secret(os.stdin, os.stderr, fmt.tprintf("%s: ", field.about), context.temp_allocator)
			if ok && credentials.key_problem(value) != "" {
				fmt.eprintfln("openvoid: %s", credentials.key_problem(value))
				return EXIT_FAILURE
			}
		} else {
			fmt.eprintf("%s: ", field.about)
			value, ok = read_line(context.temp_allocator)
		}
		if !ok || value == "" {
			fmt.eprintln("Nothing was changed.")
			return EXIT_FAILURE
		}
		settings.values[field.name] = value
	}
	fmt.eprint("User ids that may use it, with spaces between them: ")
	line, _ := read_line(context.temp_allocator)
	settings.users = strings.fields(line, context.temp_allocator)
	if problem := gateway.store(home, folder, settings); problem != "" {
		fmt.eprintfln("openvoid: %s", problem)
		return EXIT_FAILURE
	}
	fmt.eprintfln("Written to %s. 'openvoid gateway' starts it.", gateway.path(home))
	if len(settings.users) == 0 {
		fmt.eprintln("Nobody is allowed yet. Write to the bot while the gateway runs; it shows your id. Put it into \"users\".")
	}
	return 0
}
