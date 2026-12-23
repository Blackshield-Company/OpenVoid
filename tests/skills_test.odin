package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/permissions"
import "../src/skills"

@(private = "file")
put_skill :: proc(t: ^testing.T, parent, name, text: string) {
	testing.expect_value(t, os.mkdir_all(join(parent, name)), nil)
	put(t, join(parent, name, "SKILL.md"), text)
}

@(test)
skills_are_found_and_loaded :: proc(t: ^testing.T) {
	home, project := make_project(t)
	own := join(home, ".config/openvoid/skills")
	put_skill(t, own, "review", "---\nname: review\ndescription: >\n  Reviews code\n  carefully.\nother: x\n---\nSTEPS\n")
	put(t, join(own, "review/notes.md"), "NOTES")
	put(t, join(own, "review/.env"), "SECRET")
	put_skill(t, join(project, ".agents/skills"), "review", "# from the project")
	put_skill(t, join(project, ".claude/skills"), "ship", "---\ndescription: \"Ships it\"\n---\n")
	put_skill(t, join(project, ".claude/skills"), "bad name", "x")
	put_skill(t, home, "outside", "private")
	testing.expect_value(t, os.symlink(join(home, "outside"), join(project, ".agents/skills/link")), nil)
	testing.expect_value(t, os.symlink(join(home, "outside"), join(own, "linked")), nil)
	testing.expect_value(t, os.symlink(join(home, "outside/SKILL.md"), join(own, "review/leak")), nil)

	gate := permissions.Gate{root = project, home = home}
	library := skills.load(&gate, home, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for skill in library.skills {
		append(&names, fmt.tprintf("%s=%s", skill.name, skill.description))
	}
	testing.expect_value(t, strings.join(names[:], ";", context.temp_allocator), "linked=private;review=Reviews code carefully.;ship=Ships it")

	source := skills.external(&library)
	for c in ([][2]string {
		{`{"name":"review","file":"notes.md"}`, "NOTES"},
		{`{"name":"review","file":"../../../project"}`, "that file is not part of the skill"},
		{`{"name":"review","file":"leak"}`, "that file is not part of the skill"},
		{`{"name":"review","file":".env"}`, "that file is not part of the skill"},
		{`{"name":"review","file":"none"}`, "the skill has no such file"},
		{`{"name":"review","file":1}`, `"file" must be a string`},
		{`{"name":"nope"}`, `there is no skill "nope"`},
		{`{}`, `missing string argument "name"`},
	}) {
		testing.expect_value(t, source.call(source.data, "skill", c[0], context.temp_allocator).output, c[1])
	}
	testing.expect(t, strings.contains(source.call(source.data, "skill", `{"name":"review"}`, context.temp_allocator).output, "STEPS"))

	prompt, ok := skills.expand(&library, "/ship version 2", context.temp_allocator)
	testing.expect(t, ok && strings.has_prefix(prompt, "Use the skill ship:") && strings.has_suffix(prompt, "For this: version 2"), prompt)
	for line in ([]string{"/etc/hosts", "/none", "ship", "/"}) {
		_, ok = skills.expand(&library, line, context.temp_allocator)
		testing.expect(t, !ok, line)
	}

	empty: skills.Library
	testing.expect_value(t, skills.summary(&empty, context.temp_allocator), "")
	testing.expect_value(t, len(skills.external(&empty).specs), 0)
}

@(test)
program_offers_skills :: proc(t: ^testing.T) {
	home, project := make_project(t)
	put_skill(t, join(project, ".agents/skills"), "ship", "---\ndescription: Ships it\n---\nSTEPS\n")
	server: Fake_Server
	server_start(t, &server, {event_stream(OK_REPLY, "[DONE]")})
	code, _, stderr := run_program(t, home, project, {}, {"--base-url", fmt.tprintf("%s/v1", server.url), "--trust", "run", "/ship now"})
	requests := server_stop(&server)
	testing.expect(t, code == 0, stderr)
	if testing.expect_value(t, len(requests), 1) {
		for part in ([]string{`- ship: Ships it`, `"name":"skill"`, `STEPS`, `For this: now`}) {
			testing.expect(t, strings.contains(requests[0], part), part)
		}
	}
}
