package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"

import "interrupt"
import "mcp"
import "textutil"

// `openvoid mcp ...`
mcp_command :: proc(home: string, words: []string) -> int {
	fail :: proc(problem: string) -> int {
		fmt.eprintfln("openvoid: %s", textutil.printable(problem, context.temp_allocator))
		return EXIT_FAILURE
	}
	interrupt.install()
	if len(words) > 0 && words[0] == "logout" {
		existed, problem := mcp.forget_login(home, words[1])
		if problem != "" {
			return fail(problem)
		}
		fmt.eprintfln("Deleted the login to %s." if existed else "There was no login to %s.", words[1])
		return 0
	}
	servers, _, problem := mcp.load_config(home)
	if problem != "" {
		return fail(problem)
	}
	if len(words) == 0 || words[0] == "list" {
		if len(servers) == 0 {
			fmt.println("There are no MCP servers. They are set up in ~/.config/openvoid/mcp.json.")
		}
		for server in servers {
			place := server.url if server.url != "" else strings.join(server.command, " ", context.temp_allocator)
			fmt.printfln("%s: %s%s", server.name, textutil.printable_line(place, context.temp_allocator), " (turned off)" if server.disabled else " (logged in)" if server.login.access != "" else "")
		}
		return 0
	}

	for server in servers {
		if server.name != words[1] {
			continue
		}
		if server.url == "" {
			return fail("this server is a program, so there is no login; its keys go into \"env\"")
		}
		typed: linux.Fd = -1
		if os.is_tty(os.stdin) {
			typed = linux.Fd(os.fd(os.stdin))
		}
		scope := strings.join(words[2:], " ", context.temp_allocator)
		if problem = mcp.login(home, server, scope, typed, show_login); problem != "" {
			return fail(problem)
		}
		fmt.eprintfln("Logged in to %s. New sessions use it.", server.name)
		return 0
	}
	return fail(fmt.tprintf("there is no MCP server %q in ~/.config/openvoid/mcp.json", words[1]))
}

@(private = "file")
show_login :: proc(address: string) {
	fmt.eprintfln("Log in here:\n\n%s\n", textutil.printable_line(address, context.temp_allocator))
	if !os.is_tty(os.stdin) {
		return
	}
	fmt.eprintln("If the browser is on another computer, paste the address that it ends at here.")
	if os.get_env("DISPLAY", context.temp_allocator) == "" && os.get_env("WAYLAND_DISPLAY", context.temp_allocator) == "" {
		return
	}
	// The user can still open it by hand.
	_, _ = os.process_start({command = {"xdg-open", address}})
}
