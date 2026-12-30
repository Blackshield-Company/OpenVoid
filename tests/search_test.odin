package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/permissions"
import "../src/search"

@(test)
glob_patterns_match_paths :: proc(t: ^testing.T) {
	Case :: struct {
		pattern: string,
		yes, no: []string,
	}
	cases := []Case {
		{"*.odin", {"a.odin", ".odin"}, {"a.odi", "d/a.odin", "a.odin2"}},
		{"**/*.odin", {"a.odin", "d/a.odin", "d/e/a.odin"}, {"a.c"}},
		{"src/**/x", {"src/x", "src/a/x", "src/a/b/x"}, {"x", "src/ax", "srcx", "src/x/y"}},
		{"src/**", {"src/a", "src/a/b"}, {"src", "s/a"}},
		{"a?c", {"abc", "aéc"}, {"ac", "a/c"}},
		{"[a-c]x", {"ax", "cx"}, {"dx", "x"}},
		{"[!a-c]x", {"dx"}, {"ax", "/x"}},
		{"[]]", {"]"}, {"["}},
		{`\*`, {"*"}, {"a"}},
		{"a**b", {"ab", "axb"}, {"a/b"}},
		{"[ab", {"[ab"}, {"a"}},
		{"", {""}, {"a"}},
	}
	for c in cases {
		glob, ok := search.compile_glob(c.pattern, context.temp_allocator)
		testing.expect(t, ok)
		for path in c.yes {
			testing.expectf(t, search.glob_matches(glob, path), "%s should match %s", c.pattern, path)
		}
		for path in c.no {
			testing.expectf(t, !search.glob_matches(glob, path), "%s should not match %s", c.pattern, path)
		}
	}
	patterns, ok := search.expand_braces("a.{b,c{1,2}}/{x}", context.temp_allocator)
	testing.expect(t, ok && len(patterns) == 3, fmt.tprint(patterns))
	_, ok = search.expand_braces("{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}", context.temp_allocator)
	testing.expect(t, !ok)

	// Would take ages with backtracking.
	start := time.tick_now()
	evil, _ := search.compile_glob(strings.repeat("*a", 100, context.temp_allocator), context.temp_allocator)
	testing.expect(t, !search.glob_matches(evil, strings.concatenate({strings.repeat("a", 2000, context.temp_allocator), "b"}, context.temp_allocator)))
	testing.expect(t, time.tick_since(start) < time.Second)
}

make_tree :: proc(t: ^testing.T) -> (root: string, gate: permissions.Gate) {
	home := make_dir(t)
	root = join(home, "work")
	files := [][2]string {
		{".gitignore", "*.log\n/build\nout/\n!keep.log\n# comment\n\\#odd\ndocs/*.tmp\n**/deep/skip\n"},
		{"a.txt", "alpha\nbeta needle\ngamma\r\nNEEDLE\n"},
		{"x.log", "needle"}, {"keep.log", "needle"}, {"#odd", "needle"},
		{"build/b.txt", "needle"}, {"sub/build", "needle in a file called build"},
		{"sub/out/o.txt", "needle"}, {"out", "needle in a file called out"},
		{"docs/a.tmp", "needle"}, {"docs/sub/a.tmp", "needle"},
		{"x/deep/skip", "needle"}, {"x/deep/stay", "needle"},
		{"sub/.gitignore", "local\n!*.log\n"}, {"sub/local", "needle"}, {"local", "needle"}, {"sub/s.log", "needle"},
		{".git/config", "needle"}, {".env", "needle=1"}, {".hidden", "needle"},
		{"binary", "needle\x00"}, {".ssh/id", "needle"}, {"../outside", "needle"},
	}
	for file in files {
		path := join(root, file[0])
		os.mkdir_all(os.dir(path))
		put(t, path, file[1])
	}
	testing.expect_value(t, os.symlink("../outside", join(root, "link")), nil)
	testing.expect_value(t, os.symlink("..", join(root, "up")), nil)
	gate = {root = root, home = home}
	stores := make([]string, 1, context.temp_allocator)
	stores[0] = join(root, ".ssh")
	gate.stores = stores
	return
}

@(test)
grep_finds_lines_and_respects_the_rules :: proc(t: ^testing.T) {
	root, gate := make_tree(t)
	result := run_tool(&gate, "grep", `{"pattern":"needle"}`)
	EXPECTED :: ".hidden:1: needle\na.txt:2: beta needle\ndocs/sub/a.tmp:1: needle\nkeep.log:1: needle\nlocal:1: needle\n" +
		"out:1: needle in a file called out\nsub/build:1: needle in a file called build\nsub/s.log:1: needle\nx/deep/stay:1: needle\n" +
		"[skipped 1 .env files; read_file asks the user for them]\n"
	testing.expect_value(t, result.output, EXPECTED)

	// Rules from above the start directory still count.
	result = run_tool(&gate, "grep", `{"pattern":"needle","path":"sub"}`)
	testing.expect_value(t, result.output, "sub/build:1: needle in a file called build\nsub/s.log:1: needle\n")
	testing.expect_value(t, run_tool(&gate, "grep", `{"pattern":"needle","path":"a.txt"}`).output, "a.txt:2: beta needle\n")
	testing.expect_value(t, run_tool(&gate, "grep", `{"pattern":"needle","glob":"*.{txt,log}","path":"."}`).output, "a.txt:2: beta needle\nkeep.log:1: needle\nsub/s.log:1: needle\n")

	Case :: struct {
		arguments, output: string,
	}
	for c in ([]Case {
		{`{"pattern":"needle","path":"a.txt","ignore_case":true}`, "a.txt:2: beta needle\na.txt:4: NEEDLE\n"},
		{`{"pattern":"^(al|ga)\\w+$","path":"a.txt"}`, "a.txt:1: alpha\na.txt:3: gamma\n"},
		{`{"pattern":"be?ta\\s+n","path":"a.txt"}`, "a.txt:2: beta needle\n"},
		{`{"pattern":"[^a-z]","path":"a.txt"}`, "a.txt:2: beta needle\na.txt:4: NEEDLE\n"},
		{`{"pattern":"alphaé*$","path":"a.txt"}`, "a.txt:1: alpha\n"},
		{`{"pattern":"al{1}pha","path":"a.txt"}`, "a.txt:1: alpha\n"},
		{`{"pattern":"[\\w-.]{11}","path":"a.txt"}`, "no matches\n"},
		{`{"pattern":"a[x-\\]]*$","path":"a.txt"}`, "a.txt:1: alpha\na.txt:3: gamma\n"},
		{`{"pattern":"[]é]","path":"a.txt"}`, "no matches\n"},
		{`{"pattern":"x|{","path":"a.txt"}`, "no matches\n"},
		{`{"pattern":"^([^abg]|a)","path":"a.txt"}`, "a.txt:1: alpha\na.txt:4: NEEDLE\n"},
		{`{"pattern":"^(b|[^\\w])","path":"a.txt"}`, "a.txt:2: beta needle\n"},
		{`{"pattern":"(((((((((((alpha)))))))))))","path":"a.txt"}`, "a.txt:1: alpha\n"},
		{`{"pattern":"x|a#","path":"a.txt"}`, "no matches\n"},
		{`{"pattern":"lph[#a]","path":"a.txt"}`, "a.txt:1: alpha\n"},
		{`{"pattern":"zzz","path":"a.txt"}`, "no matches\n"},
	}) {
		testing.expectf(t, run_tool(&gate, "grep", c.arguments).output == c.output, "%s: %s", c.arguments, run_tool(&gate, "grep", c.arguments).output)
	}
	for arguments in ([]string {
		`{}`, `{"pattern":""}`, `{"pattern":"("}`, `{"pattern":"x","path":".."}`, `{"pattern":"x","path":"up"}`, `{"pattern":"x","path":"link"}`,
		`{"pattern":"x","path":".ssh"}`, `{"pattern":"x","path":"missing"}`, `{"pattern":"((a{99}){99}){99}"}`, `{"pattern":"a\nb"}`, `{"pattern":"\\x61lpha"}`, `{"pattern":"(?i)a"}`,
	}) {
		result = run_tool(&gate, "grep", arguments)
		testing.expectf(t, result.failed, "%s gave %s", arguments, result.output)
	}

	put(t, join(root, "many"), strings.repeat("spam\n", 1000, context.temp_allocator))
	result = run_tool(&gate, "grep", `{"pattern":"spam"}`)
	testing.expect(t, strings.has_suffix(result.output, "many:200: spam\n[stopped after 200 matches; narrow the search]\n[skipped 1 .env files; read_file asks the user for them]\n"), result.output)
}

@(test)
glob_lists_files_newest_first :: proc(t: ^testing.T) {
	root, gate := make_tree(t)
	time.sleep(20 * time.Millisecond)
	put(t, join(root, "docs/new.txt"), "x")
	testing.expect_value(t, run_tool(&gate, "glob", `{"pattern":"*.txt"}`).output, "docs/new.txt\na.txt\n")
	testing.expect_value(t, run_tool(&gate, "glob", `{"pattern":"docs/**"}`).output, "docs/new.txt\ndocs/sub/a.tmp\n")
	testing.expect_value(t, run_tool(&gate, "glob", `{"pattern":"*.txt","path":"docs"}`).output, "docs/new.txt\n")
	testing.expect_value(t, run_tool(&gate, "glob", `{"pattern":"*.nope"}`).output, "no files match")
	testing.expect_value(t, run_tool(&gate, "glob", `{"pattern":"**/id"}`).output, "no files match")
	testing.expect(t, run_tool(&gate, "glob", `{"pattern":"*","path":"up"}`).failed)
}

@(test)
grep_ignores_the_case_of_all_letters :: proc(t: ^testing.T) {
	root := make_dir(t)
	gate := permissions.Gate{root = root}
	put(t, join(root, "f"), "caf\u00c9\n\u0416\u0443\u043a\nBucure\u0218ti\n\u03bb\u03cc\u03b3\u03bf\u03c2\n\u045d\n")
	cases := [][2]string {
		{"Caf\u00e9", "1"}, {"caf[\u00e8-\u00ea]", "1"}, {"\u0436\u0423\u041a", "2"}, {"[^\u0436]\u0443", ""}, // e with accent, Cyrillic
		{"\u0219TI", "3"}, {"\u0218+", "3"}, {"[x\u0219]t", "3"}, {"[\u0218-\u0219]t", "3"}, {"e[^\u0219]", ""}, // s with comma
		{"\u03bf\u03a3", "4"}, {"\u03bf\u03c3$", "4"}, {"\u040d", "5"}, {"\\\u040d", "5"}, // sigma, i with grave
	}
	for c in cases {
		pattern, _ := strings.replace_all(c[0], `\`, `\\`, context.temp_allocator)
		result := run_tool(&gate, "grep", fmt.tprintf(`{{"pattern":"%s","ignore_case":true}}`, pattern))
		line, _, _ := strings.partition(strings.trim_prefix(result.output, "f:"), ":")
		testing.expectf(t, line == (c[1] if c[1] != "" else "no matches\n"), "%s: %s", c[0], result.output)
	}
	testing.expect_value(t, run_tool(&gate, "grep", `{"pattern":"\u0219ti"}`).output, "no matches\n")
}
