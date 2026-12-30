package main

import "core:fmt"
import "core:os"
import "core:strings"

import "bundles"
import "hooks"
import "interrupt"
import "mcp"
import "permissions"
import "skills"
import "textutil"

// `openvoid bundle ...`
bundle_command :: proc(home: string, words: []string, yes: bool) -> int {
	if len(words) == 0 || words[0] == "list" {
		installed := bundles.list(home)
		if len(installed) == 0 {
			fmt.println("There are no bundles. 'openvoid bundle add <folder or git address>' installs one.")
		}
		for bundle in installed {
			text, _ := bundle_contents(bundle)
			fmt.printfln("%s\n%s", bundle.name, text)
		}
		return 0
	}
	name := words[1]
	if words[0] == "remove" {
		if problem := bundles.remove(home, name); problem != "" {
			fmt.eprintfln("openvoid: %s", problem)
			return EXIT_FAILURE
		}
		fmt.eprintfln("Removed the bundle %s.", name)
		return 0
	}

	// Ctrl-C ends the wait for an answer, and what was fetched is deleted.
	interrupt.install(terminate = true)
	staged, problem: string
	name, staged, problem = bundles.fetch(home, words[1])
	defer bundles.drop(staged)
	if problem != "" {
		fmt.eprintfln("openvoid: %s", problem)
		return EXIT_FAILURE
	}
	if interrupt.requested() {
		fmt.eprintln("Nothing was changed.")
		return EXIT_INTERRUPTED
	}
	contents, fault := bundle_contents({name, staged})
	if fault != "" {
		fmt.eprintfln("openvoid: %s", fault)
		return EXIT_FAILURE
	}
	if contents == "" {
		fmt.eprintln("openvoid: there are no skills, commands, agents, hooks.json or mcp.json in it")
		return EXIT_FAILURE
	}
	fmt.eprintfln("%s\n%s", name, contents)
	if !yes {
		if !os.is_tty(os.stdin) || !os.is_tty(os.stderr) {
			fmt.eprintln("openvoid: this needs a terminal, or --yes")
			return EXIT_USAGE
		}
		verb := "Replace the installed one with this" if os.exists(fmt.tprintf("%s/%s", bundles.folder(home), name)) else "Install it"
		fmt.eprintf("Its texts instruct the model, and its hooks and servers run on your computer. %s? [y/N] ", verb)
		answer, _ := read_line(context.temp_allocator)
		if !permissions.is_yes(answer) {
			fmt.eprintln("Nothing was changed.")
			return EXIT_FAILURE
		}
	}
	if problem = bundles.finish(home, name, staged); problem != "" {
		fmt.eprintfln("openvoid: %s", problem)
		return EXIT_FAILURE
	}
	fmt.eprintfln("Installed the bundle %s. New sessions have it.", name)
	return 0
}

// A line for each kind of thing in a bundle; `problem` if a file is wrong.
@(private = "file")
bundle_contents :: proc(bundle: bundles.Bundle) -> (text, problem: string) {
	b := strings.builder_make(context.temp_allocator)
	line :: proc(b: ^strings.Builder, title: string, names: []string) {
		if len(names) > 0 {
			fmt.sbprintfln(b, "  %-9s %s", title, textutil.printable_line(strings.join(names, ", ", context.temp_allocator), context.temp_allocator))
		}
	}
	library := skills.load_folder(bundle.directory, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for skill in library.skills { append(&names, skill.name) }
	line(&b, "skills:", names[:])
	clear(&names)
	for command in library.commands { append(&names, fmt.tprintf("/%s", command.name)) }
	line(&b, "commands:", names[:])
	clear(&names)
	for agent in library.agents { append(&names, agent.name) }
	line(&b, "agents:", names[:])

	found: []hooks.Hook
	if found, problem = hooks.load_file(fmt.tprintf("%s/hooks.json", bundle.directory), context.temp_allocator); problem != "" {
		return
	}
	for hook in found {
		event := "before a tool" if hook.event == .Before_Tool else "after a tool" if hook.event == .After_Tool else "at the end"
		if hook.tools != nil {
			event = fmt.tprintf("%s (%s)", event, strings.join(hook.tools, " ", context.temp_allocator))
		}
		line(&b, "hook:" if hook.sandbox else "hook with your full rights:", {fmt.tprintf("%s: %s", event, hook.command)})
	}
	servers: []mcp.Server_Config
	if servers, _, problem = mcp.load_file(fmt.tprintf("%s/mcp.json", bundle.directory), context.temp_allocator); problem != "" {
		return
	}
	for server in servers {
		line(&b, "server:", {server.name, server.url if server.url != "" else strings.join(server.command, " ", context.temp_allocator)})
		for pair in server.env {
			line(&b, "", {fmt.tprintf("  with %s=%s", pair[0], pair[1])})
		}
		for header in server.headers {
			line(&b, "", {fmt.tprintf("  with %s", header)})
		}
		if len(server.allow) > 0 {
			line(&b, "", {fmt.tprintf("  without asking: %s", strings.join(server.allow, " ", context.temp_allocator))})
		}
		if server.disabled {
			line(&b, "", {"  turned off"})
		}
	}
	for other in ([]string{"hooks", ".mcp.json"}) {
		if os.exists(fmt.tprintf("%s/%s", bundle.directory, other)) {
			fmt.sbprintfln(&b, "  not used: %s, which is for another program", other)
		}
	}
	return strings.to_string(b), ""
}
