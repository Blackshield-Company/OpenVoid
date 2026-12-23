package tests

import "core:os"
import "core:strings"
import "core:testing"

import "../src/trust"

expect_trust :: proc(t: ^testing.T, home, folder: string, expected: bool, loc := #caller_location) {
	trusted, _ := trust.is_trusted(home, folder)
	testing.expectf(t, trusted == expected, "%s: trusted is %v", folder, trusted, loc = loc)
}

@(test)
trust_is_stored_privately_and_covers_subfolders :: proc(t: ^testing.T) {
	home := make_dir(t)
	project := join(home, "project")
	expect_trust(t, home, project, false)
	testing.expect_value(t, trust.remember(home, project), "")
	testing.expect_value(t, trust.remember(home, project), "")
	testing.expect_value(t, trust.remember(home, join(home, "odd \"name\"\n")), "")

	path := trust.path(home, context.temp_allocator)
	testing.expect_value(t, mode_of(t, path), os.perm(0o600))
	testing.expect_value(t, mode_of(t, os.dir(path)), os.perm(0o700))
	folders, problem := trust.load(home, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(folders), 2)

	expect_trust(t, home, project, true)
	expect_trust(t, home, join(project, "deep/er"), true)
	expect_trust(t, home, join(home, "odd \"name\"\n"), true)
	expect_trust(t, home, join(home, "project-2"), false)
	expect_trust(t, home, home, false)

	found: bool
	found, problem = trust.forget(home, join(project, "deep"))
	testing.expect(t, !found && problem == "")
	found, problem = trust.forget(home, project)
	testing.expect(t, found && problem == "")
	expect_trust(t, home, project, false)
	testing.expect(t, trust.remember(home, "/bad\xff") != "")
}

@(test)
trust_never_remembers_broad_folders :: proc(t: ^testing.T) {
	home := make_dir(t)
	for folder in ([]string{"/", "/home", "/tmp", home, os.dir(home)}) {
		testing.expectf(t, trust.never_remembered(folder, home), "%s", folder)
		testing.expectf(t, trust.remember(home, folder) != "", "remembered %s", folder)
	}
	testing.expect(t, !os.exists(trust.path(home, context.temp_allocator)))
	testing.expect(t, !trust.never_remembered("/tmp/project", home))
	testing.expect(t, !trust.never_remembered("/home/other", home))

	// Not even when someone writes them into the file.
	testing.expect_value(t, trust.remember(home, "/x"), "")
	put(t, trust.path(home, context.temp_allocator), strings.concatenate({`{"folders":["/","/home","/tmp","`, home, `"]}`}, context.temp_allocator))
	for folder in ([]string{"/", "/home", "/tmp", home, "/tmp/project", join(home, "project"), "/etc"}) {
		expect_trust(t, home, folder, false)
	}
}

@(test)
trust_file_problems_trust_nothing :: proc(t: ^testing.T) {
	home := make_dir(t)
	testing.expect_value(t, trust.remember(home, "/x"), "")
	path := trust.path(home, context.temp_allocator)
	for content in ([]string{"", "[]", `{}`, `{"folders":"/x"}`, `{"folders":["/x",1]}`, `{"folders":["x"]}`, `{"folders":["/x"],"all":true}`}) {
		put(t, path, content)
		trusted, problem := trust.is_trusted(home, "/x")
		testing.expectf(t, !trusted && problem != "", "accepted %s", content)
		testing.expect(t, trust.remember(home, "/y") != "")
		testing.expect_value(t, get(path), content) // not overwritten
	}
	put(t, path, `{"folders":["/x"]}`)
	expect_trust(t, home, "/x", true)
	testing.expect_value(t, os.change_mode(path, os.perm(0o666)), nil)
	trusted, problem := trust.is_trusted(home, "/x")
	testing.expect(t, !trusted && strings.contains(problem, "chmod 600"), problem)
}
