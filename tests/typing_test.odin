package tests

import "core:os"
import "core:strings"
import "core:testing"

import "../src/agent"
import "../src/permissions"
import "../src/skills"
import "../src/trust"

@(test)
commands_from_files_take_arguments :: proc(t: ^testing.T) {
	home, project := make_project(t)
	own, theirs := join(home, ".config/openvoid/commands"), join(project, ".claude/commands")
	testing.expect_value(t, os.mkdir_all(own), nil)
	testing.expect_value(t, os.mkdir_all(theirs), nil)
	put(t, join(own, "fix.md"), "---\ndescription: Fixes an issue\n---\nFix $1 in $2$3, all: $ARGUMENTS. Costs $5x and $10 $.")
	put(t, join(theirs, "fix.md"), "from the project")
	put(t, join(theirs, "plain.md"), "Just do it")
	put(t, join(theirs, "bad name.md"), "x")
	put(t, join(home, "private.md"), "private")
	testing.expect_value(t, os.symlink(join(home, "private.md"), join(theirs, "leak.md")), nil)

	gate := permissions.Gate{root = project, home = home}
	library := skills.load(&gate, home, context.temp_allocator)
	testing.expect_value(t, len(library.commands), 2)
	testing.expect_value(t, library.commands[0].description, "Fixes an issue")
	for c in ([][2]string {
		// Text from an argument is not filled in again.
		{"/fix $2 b", "Fix $2 in b, all: $2 b. Costs x and $10 $."},
		{"/plain", "Just do it"},
		{"/plain now", "Just do it\n\nnow"},
	}) {
		prompt, ok := skills.expand(&library, c[0], context.temp_allocator)
		testing.expect(t, ok)
		testing.expect_value(t, prompt, c[1])
	}
	_, ok := skills.expand(&library, "/leak", context.temp_allocator)
	testing.expect(t, !ok)
}

@(test)
prompts_take_files_along :: proc(t: ^testing.T) {
	home, project := make_project(t)
	put(t, join(project, "a.txt"), "ALPHA")
	put(t, join(project, "sub/b.txt"), "BETA")
	put(t, join(project, ".env"), "SECRET")
	put(t, join(home, "private"), "PRIVATE")
	gate := permissions.Gate{root = project, home = home}

	text, _ := agent.attach(&gate, "compare @a.txt, @a.txt and @sub.", context.temp_allocator)
	testing.expect_value(t, strings.count(text, "ALPHA"), 1)
	testing.expect(t, strings.contains(text, "b.txt") && !strings.contains(text, "BETA"), text)
	testing.expect_value(t, agent.typed_part({content = text}), "compare @a.txt, @a.txt and @sub.")
	for prompt in ([]string{"mail me@a.txt", "@none @ @../private", "\xff @\xff"}) {
		text, _ = agent.attach(&gate, prompt, context.temp_allocator)
		testing.expect_value(t, text, prompt)
	}
	text, _ = agent.attach(&gate, "@.env", context.temp_allocator) // there is nobody to ask
	testing.expect(t, !strings.contains(text, "SECRET") && strings.contains(text, "not readable"), text)

	for c in ([][2]string {
		{"see @a", "see @a.txt"}, {"@s", "@sub/"}, {"@sub/", "@sub/b.txt"}, {"@x", "@x"}, {"@../p", "@../p"}, {"a", "a"},
	}) {
		completed, _ := agent.complete_path(&gate, c[0], context.temp_allocator)
		testing.expect_value(t, completed, c[1])
	}
}

@(test)
own_commands_are_told_to_the_model :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, trust.remember(home, project), "")
	server: Fake_Server
	server_start(t, &server, {event_stream(OK_REPLY, "[DONE]")})
	url := strings.concatenate({server.url, "/v1"}, context.temp_allocator)
	_, screen := converse(t, home, project, {}, {"--no-sandbox", "--base-url", url}, {
		{"\n> ", "!echo o$((1+1))e\n"}, {"o2e", ""}, {"> ", "what was that\n"}, {"fine", "/exit\n"},
	})
	requests := server_stop(&server)
	testing.expect(t, strings.contains(screen, "exit code: 0"), screen)
	if testing.expect_value(t, len(requests), 1) {
		testing.expect(t, strings.contains(requests[0], "The user ran this command: echo") && strings.contains(requests[0], "o2e"))
	}
}
