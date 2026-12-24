package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/trust"

@(test)
doctor_finds_problems :: proc(t: ^testing.T) {
	home, project := make_project(t)
	server: Fake_Server
	models :: `{"data":[{"id":"good"}]}`
	reply := fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(models), models)
	server_start(t, &server, {reply, reply, error_reply(401, "")})
	url := fmt.tprintf("%s/v1", server.url)
	environment := []string{"OPENVOID_API_KEY=very-secret"}

	code, stdout, _ := run_program(t, home, project, environment, {"--base-url", url, "--model", "good", "doctor"})
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.contains(stdout, "ok   server: it answers and has the model"), stdout)
	_, stdout, _ = run_program(t, home, project, environment, {"--base-url", url, "--model", "other", "doctor"})
	testing.expect(t, strings.contains(stdout, "note server: it answers, but its list does not have other"), stdout)

	testing.expect(t, os.mkdir_all(join(home, ".config/openvoid")) == nil)
	put(t, join(home, ".config/openvoid/mcp.json"), "{")
	put(t, join(home, ".config/openvoid/ui.json"), `{"theme": "pink"}`)
	code, stdout, _ = run_program(t, home, project, environment, {"--base-url", url, "doctor"})
	testing.expect_value(t, code, 1)
	for wanted in ([]string{"FAIL server: it refuses the key", "mcp.json", `"theme" is one of`}) {
		testing.expect(t, strings.contains(stdout, wanted), stdout)
	}
	testing.expect(t, !strings.contains(stdout, "very-secret"), stdout)
	requests := server_stop(&server)
	testing.expect(t, len(requests) == 3 && strings.has_prefix(requests[0], "GET /v1/models"))
}

@(test)
completion_knows_the_options :: proc(t: ^testing.T) {
	home, project := make_project(t)
	for shell in ([]string{"bash", "zsh", "fish"}) {
		code, stdout, _ := run_program(t, home, project, {}, {"completion", shell})
		testing.expect_value(t, code, 0)
		for wanted in ([]string{"gateway", "doctor", "no-sandbox", "resume", "stream-json"}) {
			testing.expectf(t, strings.contains(stdout, wanted), "%s: %s", shell, wanted)
		}
	}
	code, _, _ := run_program(t, home, project, {}, {"completion", "cmd"})
	testing.expect_value(t, code, 2)
}

@(test)
loop_repeats_a_prompt :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, trust.remember(home, project), "")
	server: Fake_Server
	server_start(t, &server, {event_stream(OK_REPLY, "[DONE]")})
	code, _ := converse(t, home, project, {"NO_COLOR=1"}, {"--base-url", fmt.tprintf("%s/v1", server.url)}, {
		{"ready", "/loop 5s again\r"},
		{"at least 1m", "/loop 1h30m again and again\r"},
		{"Every 1h30m", ""},
		{"fine", "/loop stop\r"},
		{"any more", "\x04"},
	}, 100, full = true)
	requests := server_stop(&server)
	testing.expect_value(t, code, 0)
	testing.expect(t, len(requests) == 1 && strings.contains(requests[0], "again and again"))
}
