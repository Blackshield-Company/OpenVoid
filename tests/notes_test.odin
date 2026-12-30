package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/notes"
import "../src/permissions"

@(test)
notes_are_kept_for_one_folder :: proc(t: ^testing.T) {
	home, project := make_project(t)
	gate := permissions.Gate{root = project}
	book: notes.Book
	notes.init(&book, &gate, home, {"sk-secret"}, context.temp_allocator)
	testing.expect_value(t, notes.summary(&book, context.temp_allocator), "")
	testing.expect_value(t, notes.add(&book, "  key sk-secret\n## Fake heading "), "")
	testing.expect_value(t, notes.add(&book, "second"), "")
	testing.expect_value(t, notes.add(&book, "second"), "")
	testing.expect(t, notes.add(&book, " ") != "" && notes.add(&book, strings.repeat("x", 501, context.temp_allocator)) != "")
	list, ok := notes.load(&book)
	if testing.expect(t, ok && len(list) == 2) {
		testing.expect(t, !strings.contains(list[0], "sk-secret") && strings.contains(list[0], "Fake heading"), list[0])
	}
	testing.expect(t, notes.remove(&book, 3) != "" && notes.remove(&book, 0) != "" && notes.remove(&book, 1) == "")
	list, _ = notes.load(&book)
	testing.expect(t, len(list) == 1 && list[0] == "second")

	// What the user wrote into the file stays.
	put(t, book.path, strings.concatenate({get(book.path), "\n## Database\n- wraps onto\n  a second line\nplain"}, context.temp_allocator))
	testing.expect_value(t, notes.add(&book, "third"), "")
	testing.expect(t, strings.has_suffix(get(book.path), "\n- second\n\n## Database\n- wraps onto\n  a second line\nplain\n- third\n"), get(book.path))
	testing.expect_value(t, notes.remove(&book, 2), "")
	testing.expect(t, strings.has_suffix(get(book.path), "\n- second\n\n## Database\nplain\n- third\n"), get(book.path))

	other_gate := permissions.Gate{root = join(project, "sub")}
	other: notes.Book
	notes.init(&other, &other_gate, home, nil, context.temp_allocator)
	testing.expect_value(t, notes.summary(&other, context.temp_allocator), "")

	// A file that is not ours stays as it is.
	put(t, book.path, "my own text\n")
	testing.expect(t, notes.add(&book, "x") != "")
	testing.expect_value(t, get(book.path), "my own text\n")
}

// The name of the file starts with that of the folder.
@(test)
notes_for_a_folder_with_a_long_name :: proc(t: ^testing.T) {
	home := make_dir(t)
	paths: [2]string
	for letter, i in ([]string{"x", "\u00e9"}) {
		gate := permissions.Gate{root = join(home, strings.repeat(letter, 255 / len(letter), context.temp_allocator))}
		book: notes.Book
		notes.init(&book, &gate, home, nil, context.temp_allocator)
		testing.expect_value(t, notes.add(&book, "first"), "")
		list, ok := notes.load(&book)
		testing.expect(t, ok && len(list) == 1)
		testing.expect(t, strings.to_valid_utf8(book.path, "", context.temp_allocator) == book.path, book.path)
		paths[i] = book.path
	}
	testing.expect(t, paths[0] != paths[1])
}

@(test)
program_remembers_with_a_yes :: proc(t: ^testing.T) {
	home, project := make_project(t)
	REMEMBER :: `{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"remember","arguments":"{\"note\":\"use port 81\"}"}}]},"finish_reason":"tool_calls"}]}`
	reply := event_stream(OK_REPLY, "[DONE]")
	server: Fake_Server
	server_start(t, &server, {event_stream(REMEMBER, "[DONE]"), reply, event_stream(REMEMBER, "[DONE]"), reply, reply})
	url := fmt.tprintf("%s/v1", server.url)
	code, _, stderr := run_program(t, home, project, {}, {"--trust", "--base-url", url, "run", "go"})
	testing.expect_value(t, code, 0)
	testing.expect(t, !os.exists(join(home, ".local/share/openvoid/notes")), stderr)
	screen: string
	code, screen = converse(t, home, project, {}, {"--trust", "--base-url", url}, {
		{"\n> ", "go\n"}, {"use port 81", ""}, {"[y/N/a] ", "y\n"}, {"fine", "/notes\n"}, {"\n1  use port 81", "/exit\n"},
	})
	testing.expect(t, code == 0, screen)
	run_program(t, home, project, {}, {"--trust", "--base-url", url, "run", "go"})
	requests := server_stop(&server)
	if testing.expect_value(t, len(requests), 5) {
		testing.expect(t, strings.contains(requests[1], "no terminal to ask on"))
		testing.expect(t, !strings.contains(requests[2], "use port 81"))
		testing.expect(t, strings.contains(requests[4], `\n- use port 81`), requests[4])
	}
}
