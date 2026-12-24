package tests

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"

import "../src/config"
import "../src/permissions"
import "../src/tools"
import "../src/web"
import "../src/websearch"

@(private = "file")
Service :: struct {
	listener: net.TCP_Socket,
	answers:  []string, // one for each connection
	heads:    [dynamic]string,
}

@(private = "file")
serve :: proc(data: rawptr) {
	s := (^Service)(data)
	for answer in s.answers {
		client, _, err := net.accept_tcp(s.listener)
		if err != nil {
			return
		}
		head, _ := web.read_head(client)
		append(&s.heads, strings.concatenate({head.path, "\n", head.lines}, runtime.heap_allocator()))
		web.send_all(client, transmute([]byte)fmt.tprintf("HTTP/1.1 %s\r\nConnection: close\r\n\r\n%s", "200 OK" if answer != "" else "403 Forbidden", answer))
		net.close(client)
	}
	free_all(context.temp_allocator)
}

@(test)
web_search_asks_and_reads_results :: proc(t: ^testing.T) {
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect_value(t, err, nil) {
		return
	}
	defer net.close(listener)
	endpoint, _ := net.bound_endpoint(listener)
	service := Service{heads = make([dynamic]string, runtime.heap_allocator()), listener = listener, answers = {
		`{"results":[{"title":"One <b>page</b>","url":"https://a.example/1","content":"about\n Odin\u001b[31m"},{"title":"no address"},{"title":"Two","url":"https://a.example/2"}]}`,
		`{"web":{"results":[{"title":"Three","url":"https://b.example","description":"<strong>Odin</strong> &amp; more"}]}}`,
		`{"results":[]}`,
		"",
	}}
	defer {
		for head in service.heads {
			delete(head, runtime.heap_allocator())
		}
		delete(service.heads)
	}
	server := thread.create_and_start_with_data(&service, serve)

	gate := permissions.Gate{root = make_dir(t), read_only = true, assume_yes = true}
	url := fmt.tprintf("http://127.0.0.1:%d", endpoint.port)
	searcher := websearch.Searcher{{.Searxng, url, ""}, &gate}
	ask :: proc(s: ^websearch.Searcher, arguments: string) -> tools.Result {
		tool := websearch.external(s)
		return tool.call(tool.data, "web_search", arguments, context.temp_allocator)
	}
	testing.expect_value(t, len(websearch.external(&searcher).specs), 1)
	testing.expect(t, ask(&searcher, `{"query":" "}`).failed)
	testing.expect_value(t, ask(&searcher, `{"query":"odin & co"}`).output, "1. One page\n   https://a.example/1\n   about Odin\\x1b[31m\n2. Two\n   https://a.example/2\n")
	searcher.settings = {.Brave, url, "brave-secret"}
	testing.expect_value(t, ask(&searcher, `{"query":"odin"}`).output, "1. Three\n   https://b.example\n   Odin & more\n")
	searcher.settings = {.Searxng, url, ""}
	testing.expect_value(t, ask(&searcher, `{"query":"x"}`).output, "nothing was found")
	refused := ask(&searcher, `{"query":"x"}`)
	testing.expect(t, refused.failed && strings.contains(refused.output, "settings.yml"), refused.output)
	thread.join(server)
	thread.destroy(server)
	if testing.expect_value(t, len(service.heads), 4) {
		testing.expect(t, strings.has_prefix(service.heads[0], "/search?q=odin%20%26%20co&format=json\n"), service.heads[0])
		testing.expect(t, strings.has_prefix(service.heads[1], "/?q=odin&count=10\n") || strings.has_prefix(service.heads[1], "?q=odin"), service.heads[1])
		testing.expect(t, strings.contains(service.heads[1], "X-Subscription-Token: brave-secret"))
	}

	gate.assume_yes = false
	testing.expect(t, ask(&searcher, `{"query":"x"}`).failed) // nobody to ask
	gate.no_network = true
	testing.expect_value(t, len(websearch.external(&searcher).specs), 0)
}

@(test)
web_search_settings_are_checked :: proc(t: ^testing.T) {
	home := make_dir(t)
	folder := join(home, ".config/openvoid")
	testing.expect_value(t, os.mkdir_all(folder), nil)
	path := join(folder, "config.json")
	put(t, path, `{"search":{"brave_key":"BSA-12345678"}}`)
	cfg, problem := config.load(home, {}, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.search, config.Search{.Brave, config.BRAVE_URL, "BSA-12345678"})
	testing.expect_value(t, len(cfg.secrets), 1)
	put(t, path, `{"search":{"searxng":"http://localhost:8888/"}}`)
	cfg, problem = config.load(home, {}, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, cfg.search, config.Search{.Searxng, "http://localhost:8888", ""})
	for bad in ([]string{`1`, `{}`, `{"searxng":"localhost"}`, `{"brave_key":"a b"}`, `{"brave_key":"a","searxng":"https://b"}`, `{"searxng":1}`, `{"other":"x"}`}) {
		put(t, path, fmt.tprintf(`{{"search":%s}}`, bad))
		_, problem = config.load(home, {}, {}, context.temp_allocator)
		testing.expectf(t, problem != "", "accepted %s", bad)
	}
}
