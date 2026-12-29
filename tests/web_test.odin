package tests

import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"

import "../src/permissions"
import "../src/tools"
import "../src/trust"

@(test)
html_becomes_text :: proc(t: ^testing.T) {
	for c in ([][2]string {
		{"<html><head><title>x</title></head><body><h2>Hi&nbsp;&amp; bye</h2><p>One\n  two<p>Three", "Title: x\n\n## Hi & bye\n\nOne two\n\nThree"},
		{`<a class="x" href="https://e.org/?a=1&amp;b=2">link</a> <a href="#top">up</a>`, "link (https://e.org/?a=1&b=2) up"},
		{"<ul><li>a</li><li>b</li></ul>", "- a\n- b"},
		{"<script>if (a < b) alert('</p>')</SCRIPT>text<!-- <b>no</b> -->", "text"},
		{"<pre>a\n  b &lt;c&gt;</pre>", "```\na\n  b <c>\n```"},
		{"1 < 2 &unknown; &#x41;&#66;", "1 < 2 &unknown; AB"},
		{`<img alt="a > b">after`, "after"},
		{"<p", ""}, {"<", "<"}, {"&", "&"}, {"<script>open", ""}, {`<a href="x`, ""}, {"", ""},
	}) {
		testing.expect_value(t, tools.html_text(c[0], context.temp_allocator), c[1])
	}
}

@(test)
html_ignores_lookalike_href_attributes :: proc(t: ^testing.T) {
	testing.expect_value(t, tools.html_text(`<a data-href="/wrong">plain</a>`, context.temp_allocator), "plain")
	testing.expect_value(t, tools.html_text(`<a data-href="/wrong" href="/right">link</a>`, context.temp_allocator), "link (/right)")
}

@(test)
html_raw_text_ends_at_exact_tag_name :: proc(t: ^testing.T) {
	html := `<script>ignored</scripture>also ignored</script><p>shown</p>`
	testing.expect_value(t, tools.html_text(html, context.temp_allocator), "shown")
}

@(test)
web_pages_need_a_yes_each :: proc(t: ^testing.T) {
	server: Fake_Server
	server_start(t, &server, {
		"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n<p>Hello</p>",
		"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/private\r\nConnection: close\r\n\r\n",
		"HTTP/1.1 404 No\r\nConnection: close\r\n\r\nx",
		"HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nConnection: close\r\n\r\n\x00\x01",
	})
	asker := Asker{answer = true}
	gate := permissions.Gate{root = "/work", interactive = true, ask = ask, ask_data = &asker, read_only = true} // also in plan mode
	fetch :: proc(gate: ^permissions.Gate, url: string) -> string {
		return tools.execute(gate, "web_fetch", fmt.tprintf(`{{"url":"%s"}}`, url), context.temp_allocator).output
	}
	page := fmt.tprintf("%s/page", server.url)
	testing.expect(t, strings.contains(fetch(&gate, page), "Hello"))
	testing.expect(t, strings.contains(asker.last, page), asker.last)
	testing.expect_value(t, fetch(&gate, page), "the page has moved to http://127.0.0.1:1/private; read that address if you still need it")
	testing.expect_value(t, fetch(&gate, page), "the server answered with status 404")
	testing.expect_value(t, fetch(&gate, page), "that is no text but image/png")
	testing.expect_value(t, asker.count, 4)

	asker.answer = false
	testing.expect(t, strings.contains(fetch(&gate, page), "declined"))
	for url in ([]string{"file:///etc/passwd", "https://", "https://a.org@b.org/", "https://a b", "ftp://x", "https://*/", "https://*.org/"}) {
		fetch(&gate, url)
	}
	testing.expect_value(t, asker.count, 5) // bad addresses never get as far as a question
	testing.expect_value(t, len(server_stop(&server)), 4)

	// Local ones need a person, whatever --yes and the rules say.
	quiet := permissions.Gate{root = "/work", assume_yes = true, rules = make([dynamic]permissions.Rule, context.temp_allocator)}
	append(&quiet.rules, permissions.Rule{effect = .Allow, tool = "web_fetch"})
	for url in ([]string{page, "http://localhost/", "http://LOCALHOST:80/", "http://[::1]/", "http://[::ffff:10.0.0.1]:80/", "http://192.168.1.1", "http://169.254.169.254/latest", "http://router/"}) {
		output := fetch(&quiet, url)
		testing.expectf(t, strings.contains(output, "your own network"), "%s: %s", url, output)
	}
	// A disguised one is found out once connected, before anything is sent.
	behind: Fake_Server
	server_start(t, &behind, {"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nsecret"})
	disguised, _ := strings.replace(behind.url, "127.0.0.1", "0x7f.0.0.1", 1, context.temp_allocator)
	output := fetch(&quiet, disguised)
	testing.expect(t, strings.contains(output, "not read"), output)
	for request in server_stop(&behind) {
		testing.expect_value(t, request, "")
	}

	quiet.no_network = true
	testing.expect_value(t, fetch(&quiet, "https://example.org/"), "the user turned the network off")
}

@(test)
private_addresses :: proc(t: ^testing.T) {
	for text in ([]string{"127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.0.1", "192.168.0.1", "100.64.0.1", "0.0.0.0", "::", "::1", "fe80::1", "fd00::1", "::ffff:127.0.0.1", "64:ff9b::7f00:1"}) {
		testing.expect(t, tools.is_private(net.parse_address(text)), text)
	}
	for text in ([]string{"1.1.1.1", "172.32.0.1", "100.128.0.1", "2606:4700::1111", "::ffff:8.8.8.8"}) {
		testing.expect(t, !tools.is_private(net.parse_address(text)), text)
	}
}

// "Always" means this site, not the whole web.
@(test)
always_covers_one_site :: proc(t: ^testing.T) {
	home, project := make_project(t)
	asker := Asker{always = true}
	gate := permissions.Gate{root = project, home = home, interactive = true, ask = ask, ask_data = &asker}
	gate.rules = make([dynamic]permissions.Rule, context.temp_allocator)
	decide :: proc(gate: ^permissions.Gate, site, page: string) -> permissions.Decision {
		return permissions.authorize(gate, {tool = "web_fetch", subject = fmt.tprintf("%s%s", site, page), question = "?", reading = true, site = site})
	}
	testing.expect_value(t, decide(&gate, "https://a.org", "/x"), permissions.Decision.Allowed)
	asker.always = false
	testing.expect_value(t, decide(&gate, "https://a.org", "/y"), permissions.Decision.Allowed)
	testing.expect_value(t, decide(&gate, "https://a.org.evil.net", "/y"), permissions.Decision.Declined)
	testing.expect_value(t, asker.count, 2)
}

@(test)
tasks_and_questions :: proc(t: ^testing.T) {
	gate := permissions.Gate{root = "/work"}
	run :: proc(gate: ^permissions.Gate, name, arguments: string) -> string {
		return tools.execute(gate, name, arguments, context.temp_allocator).output
	}
	testing.expect_value(t, run(&gate, "todo", `{"tasks":[{"text":"a","status":"done"},{"text":"b","status":"doing"}]}`), "Noted. 1 of 2 tasks are left.")
	testing.expect_value(t, run(&gate, "todo", `{"tasks":[{"text":"a","status":"later"}]}`), "the status of a task is open, doing or done")
	testing.expect(t, strings.contains(run(&gate, "ask_user", `{"question":"?"}`), "no one to ask"))

	home, project := make_project(t)
	testing.expect_value(t, trust.remember(home, project), "")
	call := event_stream(
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"ask_user","arguments":"{\"question\":\"Which color?\",\"options\":[\"red\",\"blue\"]}"}}]},"finish_reason":"tool_calls"}]}`,
		"[DONE]",
	)
	server: Fake_Server
	server_start(t, &server, {call, event_stream(OK_REPLY, "[DONE]"), call, event_stream(OK_REPLY, "[DONE]")})
	url := fmt.tprintf("%s/v1", server.url)
	converse(t, home, project, {}, {"--base-url", url}, {{"\n> ", "go\n"}, {"number or text> ", "2\n"}, {"fine", "/exit\n"}})
	converse(t, home, project, {}, {"--base-url", url}, {
		{"ready", "go\r"}, {"your own words", ""}, {"", "gr\xc3\xbcn\r"}, {"ready", "\x04"},
	}, 100, full = true)
	requests := server_stop(&server)
	if testing.expect_value(t, len(requests), 4) {
		testing.expect(t, strings.contains(requests[1], "The user answered: blue"))
		testing.expect(t, strings.contains(requests[3], "The user answered: gr\u00fcn"))
	}
}
