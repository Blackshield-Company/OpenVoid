// The tool web_search: asks a search service that the user chose. See
// docs/web-search.md.
package websearch

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

import "../config"
import "../interrupt"
import "../permissions"
import "../provider"
import "../textutil"
import "../tools"
import "../web"

MAX_RESULTS :: 10
MAX_SNIPPET :: 500
TIMEOUT     :: 30 * time.Second

@(private, rodata)
SPECS := [1]provider.Tool_Spec {
	{
		name = "web_search",
		description = "Searches the web. Returns titles, addresses and short excerpts; read a page with web_fetch when the excerpt is not enough. " +
			"Use it for what may have changed or what you are not sure of. The query leaves this computer, so put no secrets in it.",
		parameters = `{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}`,
	},
}

Searcher :: struct {
	settings: config.Search,
	gate:     ^permissions.Gate,
}

// Without a service there is no tool.
external :: proc(s: ^Searcher) -> tools.External {
	return {s, SPECS[:] if s.settings.kind != .None && !s.gate.no_network else nil, call}
}

@(private)
call :: proc(data: rawptr, name, arguments: string, allocator: runtime.Allocator) -> tools.Result {
	fail :: proc(allocator: runtime.Allocator, format: string, args: ..any) -> tools.Result {
		return {output = fmt.aprintf(format, ..args, allocator = allocator), failed = true}
	}
	s := (^Searcher)(data)
	object, _ := textutil.parse_object(arguments, context.temp_allocator)
	query, _ := textutil.string_field(object, "query")
	query = strings.trim_space(query)
	if name != "web_search" || query == "" {
		return fail(allocator, "missing string argument \"query\"")
	}
	question := fmt.tprintf("Search the web with %s?\n%s", "Brave" if s.settings.kind == .Brave else s.settings.url, query)
	if decision := permissions.authorize(s.gate, {tool = name, subject = query, question = question, reading = true}); decision != .Allowed {
		return fail(allocator, "%s", permissions.decision_message(decision))
	}

	headers := make([dynamic]string, context.temp_allocator)
	append(&headers, "Accept: application/json", "User-Agent: OpenVoid")
	address: string
	if s.settings.kind == .Brave {
		address = fmt.tprintf("%s?q=%s&count=%d", s.settings.url, web.encode(query), MAX_RESULTS)
		append(&headers, fmt.tprintf("X-Subscription-Token: %s", s.settings.key))
	} else {
		address = fmt.tprintf("%s/search?q=%s&format=json", s.settings.url, web.encode(query))
	}
	reply := web.request("GET", address, headers[:], timeout = TIMEOUT)
	switch {
	case interrupt.requested():
		return fail(allocator, "cancelled by the user")
	case reply.status == 0:
		return fail(allocator, "cannot reach the search service: %s", reply.problem)
	case reply.status == 403 && s.settings.kind == .Searxng:
		return fail(allocator, "the search service refused (status 403); the user must allow the format \"json\" in its settings.yml")
	case reply.status == 429:
		return fail(allocator, "the search service allows no more searches for now (status 429)")
	case reply.status != 200:
		return fail(allocator, "the search service answered with status %d", reply.status)
	}
	answer, valid := textutil.parse_object(reply.body, context.temp_allocator)
	if !valid {
		return fail(allocator, "the search service sent no JSON")
	}
	excerpt := "content"
	if s.settings.kind == .Brave {
		excerpt = "description"
		answer, _ = answer["web"].(json.Object)
	}
	results, _ := answer["results"].(json.Array)
	b := strings.builder_make(allocator)
	count := 0
	for value in results {
		result, _ := value.(json.Object)
		url, has_url := textutil.string_field(result, "url")
		if !has_url || count == MAX_RESULTS {
			continue
		}
		count += 1
		fmt.sbprintf(&b, "%d. %s\n   %s\n", count, plain(result, "title"), textutil.printable_line(url, context.temp_allocator))
		if text := plain(result, excerpt); text != "" {
			fmt.sbprintf(&b, "   %s\n", text)
		}
	}
	if count == 0 {
		return {output = strings.clone("nothing was found", allocator)}
	}
	return {output = strings.to_string(b)}
}

// One line without the marks that some services put in.
@(private)
plain :: proc(result: json.Object, name: string) -> string {
	text, _ := textutil.string_field(result, name)
	text = tools.html_text(strings.to_valid_utf8(text, "\ufffd", context.temp_allocator), context.temp_allocator)
	text = strings.join(strings.fields(text, context.temp_allocator), " ", context.temp_allocator)
	return textutil.printable_line(textutil.cut_text(text, MAX_SNIPPET), context.temp_allocator)
}
