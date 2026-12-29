package tests

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"

import "../src/mcp"
import "../src/permissions"
import "../src/tools"
import "../src/userfile"
import "../src/web"

// A browser, for one login at a time: the tests here share it.
@(private = "file")
visitor: ^thread.Thread

@(private = "file")
browse :: proc(address: string) {
	copied := new_clone(strings.clone(address, runtime.heap_allocator()), runtime.heap_allocator())
	visitor = thread.create_and_start_with_data(copied, proc(data: rawptr) {
		address := (^string)(data)
		sent := web.request("GET", address^, header = "Location")
		back, _, _ := strings.partition(sent.header, "?")
		_, _, rest := strings.partition(back, "://")
		idle, _ := net.dial_tcp(rest[:strings.index_byte(rest, '/')]) // browsers do that
		web.request("GET", strings.concatenate({back, "?code=x&state=wrong"}, context.temp_allocator))
		web.request("GET", sent.header)
		net.close(idle)
		delete(address^, runtime.heap_allocator())
		free(address, runtime.heap_allocator())
		free_all(context.temp_allocator)
	})
}

@(private = "file")
log_in :: proc(home: string, server: mcp.Server_Config, scope := "") -> string {
	visitor = nil
	problem := mcp.login(home, server, scope, -1, browse)
	if visitor != nil {
		thread.join(visitor)
		thread.destroy(visitor)
	}
	return problem
}

@(test)
mcp_login_in_the_browser :: proc(t: ^testing.T) {
	server := web_server_start(t, "", "mcp_login_server.py")
	home := make_dir(t)
	root := strings.trim_suffix(server.url, "mcp")
	write_config :: proc(t: ^testing.T, home, url: string) {
		os.mkdir_all(join(home, ".config/openvoid"))
		put(t, join(home, ".config/openvoid/mcp.json"), fmt.tprintf(`{{"servers":{{"web":{{"url":"%s"}}}}}}`, url))
	}
	config :: proc(root, path: string) -> mcp.Server_Config {
		return {name = "web", url = strings.concatenate({root, path}, context.temp_allocator)}
	}

	for each in ([][2]string{
		{"stranger", "the MCP server describes the login of another server"},
		{"poser", "the login service has the description of another one"},
		{"weak", "the login service does not support PKCE, so a login would not be safe"},
		{"closed", "the login service wants an app that you registered there; put its id into mcp.json, see docs/mcp.md"},
		{"no", "the login service refused: access_denied: not\\x1b today"},
		{"mixed", "the answer came from another login service"},
	}) {
		problem := log_in(home, config(root, each[0]))
		testing.expect_value(t, problem, each[1])
	}
	testing.expect(t, !os.exists(mcp.logins_path(home, context.temp_allocator)))

	write_config(t, home, server.url)
	testing.expect_value(t, log_in(home, config(root, "secret")), "")
	testing.expect_value(t, log_in(home, config(root, "mcp"), "just this"), "")
	testing.expect_value(t, log_in(home, config(root, "mcp")), "")
	info, _ := os.stat(mcp.logins_path(home, context.temp_allocator), context.temp_allocator)
	testing.expect(t, info.mode & os.perm(0o077) == {})

	servers, secrets, problem := mcp.load_config(home, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(secrets), 2)
	gate := permissions.Gate{root = home, assume_yes = true}
	said := strings.builder_make(context.temp_allocator)
	hub, second: mcp.Hub
	note :: proc(data: rawptr, message: string) { strings.write_string((^strings.Builder)(data), message) }
	mcp.start(&hub, servers, &gate, note, &said, context.temp_allocator)
	mcp.start(&second, servers, &gate, note, &said, context.temp_allocator)
	testing.expect_value(t, strings.to_string(said), "")
	call :: proc(hub: ^mcp.Hub, name: string) -> tools.Result {
		return mcp.call(hub, strings.concatenate({"mcp__web__", name}, context.temp_allocator), "{}", context.temp_allocator)
	}
	testing.expect_value(t, call(&hub, "echo").output, "token [redacted]")
	first := servers[0].login.access
	testing.expect_value(t, call(&hub, "expire").output, "token [redacted]")
	// One session gets a new token, and the other one takes it over.
	testing.expect_value(t, call(&hub, "echo").output, "token [redacted]")
	testing.expect_value(t, call(&second, "echo").output, "token [redacted]")
	testing.expect(t, hub.servers[0].login.access != first)
	testing.expect_value(t, second.servers[0].login.access, hub.servers[0].login.access)
	testing.expect_value(t, call(&hub, "admin").output, "the MCP server refused the access (status 403); it wants more rights; run: openvoid mcp login web read admin:all")
	call(&hub, "end")
	testing.expect_value(t, call(&hub, "echo").output, "the MCP server refused the access (status 401); to log in, run: openvoid mcp login web")
	mcp.destroy(&hub)
	mcp.destroy(&second)

	// The same name at another address does not get the token.
	write_config(t, home, config(root, "secret").url)
	servers, _, _ = mcp.load_config(home, context.temp_allocator)
	testing.expect_value(t, servers[0].login.access, "")
	existed, forget_problem := mcp.forget_login(home, "web")
	testing.expect(t, existed && forget_problem == "")
	existed, _ = mcp.forget_login(home, "web")
	testing.expect(t, !existed)

	requests := web_server_stop(&server)
	testing.expect_value(t, strings.count(requests, "refresh_token"), 2) // once well, once in vain
	testing.expect(t, strings.contains(requests, "scope read write\nbasic\nauthorization_code\nscope just this\n"), requests)
}

@(test)
mcp_null_login_file_is_damaged :: proc(t: ^testing.T) {
	home := make_dir(t)
	path := mcp.logins_path(home, context.temp_allocator)
	testing.expect_value(t, os.mkdir_all(os.dir(path)), nil)
	testing.expect_value(t, userfile.store(path, transmute([]byte)string("null")), nil)
	expected := fmt.tprintf("%s is damaged; delete it and log in again", path)
	_, problem := mcp.load_logins(path, context.temp_allocator)
	testing.expect_value(t, problem, expected)
	existed, forget_problem := mcp.forget_login(home, "web")
	testing.expect(t, !existed)
	testing.expect_value(t, forget_problem, expected)
}

@(test)
mcp_access_challenges_are_read :: proc(t: ^testing.T) {
	CHALLENGE :: `Basic realm="a, scope=\"x\"", Bearer error=invalid_token,scope="read write" , resource_metadata="https://a/b?c=d"`
	testing.expect_value(t, mcp.challenge_value(CHALLENGE, "scope"), "read write")
	testing.expect_value(t, mcp.challenge_value(CHALLENGE, "Error"), "invalid_token")
	testing.expect_value(t, mcp.challenge_value(CHALLENGE, "resource_metadata"), "https://a/b?c=d")
	testing.expect_value(t, mcp.challenge_value(`Bearer scope="open`, "scope"), "open")
	testing.expect_value(t, mcp.challenge_value("Bearer", "scope"), "")
}
