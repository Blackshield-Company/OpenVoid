package tests

import "core:fmt"
import "core:strings"
import "core:testing"

import "../src/config"
import "../src/models"
import "../src/provider"
import "../src/trust"

@(test)
models_have_their_own_keys :: proc(t: ^testing.T) {
	home := make_dir(t)
	write_config(t, home, `{"base_url":"http://main/v1","api_key":"main-key","effort":"low","fallback":["other"],"models":{
		"same":{"model":"b","effort":"max"},
		"other":{"model":"c","base_url":"http://other/v1/"},
		"keyed":{"model":"d","base_url":"http://third/v1","api_key":"third-key","context_tokens":5000},
		"claude":{"model":"e","provider":"anthropic"}}}`)
	cfg, problem := config.load(home, {}, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	if !testing.expect_value(t, len(cfg.models), 4) {
		return
	}
	testing.expect_value(t, cfg.models[0].provider, config.Provider_Kind.Anthropic)
	testing.expect_value(t, cfg.models[1].endpoint, config.Endpoint{"http://third/v1", "d", "third-key"})
	testing.expect_value(t, cfg.models[1].context_tokens, 5000)
	testing.expect_value(t, cfg.models[2].endpoint, config.Endpoint{"http://other/v1", "c", ""}) // no key for a stranger
	testing.expect_value(t, cfg.models[3].endpoint, config.Endpoint{"http://main/v1", "b", "main-key"})
	testing.expect_value(t, len(cfg.secrets), 2)

	cfg, _ = config.load(home, {}, {model = "keyed"}, context.temp_allocator)
	testing.expect_value(t, cfg.endpoint.api_key, "third-key")
	cfg, _ = config.load(home, {}, {model = "unknown", effort = "high"}, context.temp_allocator)
	testing.expect_value(t, cfg.model, "unknown")
	testing.expect_value(t, cfg.effort, "high")
	cfg, _ = config.load(home, {}, {}, context.temp_allocator)

	available: models.Models
	models.init(&available, &cfg, context.temp_allocator)
	defer models.destroy(&available)
	testing.expect_value(t, models.select(&available, "same"), "")
	testing.expect_value(t, models.current(&available).effort, "max")
	testing.expect_value(t, models.select(&available, "raw"), "")
	testing.expect_value(t, models.current(&available).endpoint, config.Endpoint{"http://main/v1", "raw", "main-key"})
	testing.expect(t, models.select(&available, "claude") != "") // there is no key
	testing.expect_value(t, models.current(&available).model, "raw")
	testing.expect(t, models.set_effort(&available, "extreme") != "")

	for text in ([]string {
		`{"models":{"a":{}}}`, `{"models":{"a":{"model":"b","x":"y"}}}`, `{"models":[]}`, `{"fallback":["a"]}`, `{"fallback":"a"}`,
		`{"effort":"extreme"}`, `{"models":{"a":{"model":"b","provider":"anthropic","api_key":"k"}}}`, `{"models":{"a":{"model":"b","base_url":"ftp://x"}}}`,
	}) {
		write_config(t, home, text)
		_, problem = config.load(home, {}, {}, context.temp_allocator)
		testing.expect(t, problem != "", text)
	}
}

@(test)
models_fall_back :: proc(t: ^testing.T) {
	first, second: Fake_Server
	server_start(t, &first, {
		event_stream(`{"choices":[{"delta":{"reasoning_content":"SECRET THOUGHT"}}]}`, OK_REPLY, "[DONE]"),
		"HTTP/1.1 400 Bad\r\nConnection: close\r\n\r\nbroken",
	})
	server_start(t, &second, {event_stream(OK_REPLY, "[DONE]")})
	home := make_dir(t)
	write_config(t, home, fmt.tprintf(`{{"base_url":"%s/v1","api_key":"key-one","fallback":["b"],"models":{{"b":{{"base_url":"%s/v1","model":"m2","effort":"high"}}}}}}`, first.url, second.url))
	cfg, problem := config.load(home, {}, {}, context.temp_allocator)
	testing.expect_value(t, problem, "")
	available: models.Models
	models.init(&available, &cfg, context.temp_allocator)
	defer models.destroy(&available)

	warning: string
	sink := provider.Sink{data = &warning, warn = proc(data: rawptr, message: string) {
		(^string)(data)^ = strings.clone(message, context.temp_allocator)
	}}
	model := models.as_provider(&available)
	messages := make([dynamic]provider.Message, context.temp_allocator)
	append(&messages, provider.Message{role = .User, content = "hi"})
	for _ in 0 ..< 2 {
		message, err := model.complete(model.data, {messages = messages[:]}, sink, context.temp_allocator)
		testing.expect_value(t, err.kind, provider.Error_Kind.None)
		append(&messages, message)
	}
	testing.expect(t, strings.contains(warning, "going on with b"), warning)
	one, two := server_stop(&first), server_stop(&second)
	testing.expect_value(t, len(one), 2)
	if testing.expect_value(t, len(two), 1) {
		// The other server gets neither the key nor the thoughts of the first.
		testing.expect(t, strings.contains(one[1], "SECRET THOUGHT"))
		testing.expect(t, !strings.contains(two[0], "SECRET THOUGHT") && !strings.contains(two[0], "key-one"), two[0])
		testing.expect(t, strings.contains(two[0], `"reasoning_effort":"high"`), two[0])
	}
}

@(test)
endless_thinking_is_stopped :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, trust.remember(home, project), "")
	think :: proc(words: int) -> string {
		return event_stream(
			fmt.tprintf(`{{"choices":[{{"delta":{{"reasoning_content":"%s THE END"}}}}]}}`, strings.repeat("hm ", words, context.temp_allocator)),
			`{"choices":[{"delta":{"content":"never shown"},"finish_reason":"stop"}]}`, "[DONE]",
		)
	}
	thought, shorter := think(200), think(60) // the shorter one is too long only right after the other
	server: Fake_Server
	server_start(t, &server, {thought, shorter, event_stream(OK_REPLY, "[DONE]"), thought, shorter, shorter, shorter})
	write_config(t, home, fmt.tprintf(`{{"base_url":"%s/v1","max_thinking_tokens":100}}`, server.url))
	code, stdout, stderr := run_program(t, home, project, {}, {"run", "go"})
	testing.expect_value(t, code, 0)
	testing.expect_value(t, stdout, "fine\n")
	testing.expect(t, strings.contains(stderr, "asking it to act"), stderr)
	code, _, stderr = run_program(t, home, project, {}, {"run", "go"})
	testing.expect_value(t, code, 1)
	testing.expect(t, strings.contains(stderr, "only thinks"), stderr)
	requests := server_stop(&server)
	testing.expect_value(t, len(requests), 7)
	testing.expect(t, strings.contains(requests[1], "THE END") && !strings.contains(requests[1], "never shown"))
}
