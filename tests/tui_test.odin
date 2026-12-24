package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

import "../src/textutil"
import "../src/trust"
import "../src/tui"

// All keys in `data`, which arrives in pieces of `piece` bytes.
@(private = "file")
keys_of :: proc(data: string, piece: int) -> string {
	d: tui.Decoder
	defer tui.decoder_destroy(&d)
	b := strings.builder_make(context.temp_allocator)
	write :: proc(b: ^strings.Builder, d: ^tui.Decoder, quiet: bool) {
		for {
			key := tui.next_key(d, quiet) or_break
			if key.kind == .Text || key.kind == .Paste {
				fmt.sbprintf(b, "%v(%s) ", key.kind, key.text)
			} else {
				fmt.sbprintf(b, "%v ", key.kind)
			}
		}
	}
	for start := 0; start < len(data); start += piece {
		tui.feed(&d, transmute([]byte)data[start:min(start + piece, len(data))])
		write(&b, &d, false)
	}
	write(&b, &d, true)
	return strings.trim_right(strings.to_string(b), " ")
}

@(test)
tui_decodes_keys :: proc(t: ^testing.T) {
	Case :: struct {
		data, keys: string,
	}
	cases := []Case {
		{"\x1b[A\x1b[B\x1bOH\x1b[1;5C\x1b[Z\x1b[3~", "Up Down Home Word_Right Back_Tab Delete"},
		{"\x1b[<64;10;5M\x1b[<65;10;5M\x1b[<0;1;1M", "Wheel_Up Wheel_Down Mouse_Down"},
		{"\x1b\r\r\n\t\x7f\x03\x04", "Newline Enter Newline Tab Backspace Interrupt End_Of_Input"},
		{"\x1b", "Escape"},
		{"\x1b\x1b[A", "Escape Up"},
		// A paste is never a key, whatever is in it.
		{"\x1b[200~y\r\x03\x1b[A\x1b[201~\r", "Paste(y\r\x03\x1b[A) Enter"},
		{"\u65e5", "Text(\u65e5)"},
		{"\xff\xc3", ""},
		{"\x1b[99;99", ""},
	}
	for c in cases {
		for piece in ([]int{1, 2, 3, 1000}) {
			testing.expect_value(t, keys_of(c.data, piece), c.keys)
		}
	}
}

@(test)
tui_edits_text :: proc(t: ^testing.T) {
	e: tui.Editor
	defer tui.editor_destroy(&e)
	press :: proc(e: ^tui.Editor, kinds: ..tui.Key_Kind) {
		for kind in kinds {
			tui.editor_key(e, {kind = kind})
		}
	}
	tui.editor_insert(&e, "one two\u65e5 e\u0301x")
	press(&e, .Left, .Backspace) // the letter and its accent are one
	testing.expect_value(t, tui.editor_text(&e), "one two\u65e5 x")
	press(&e, .Word_Left, .Delete_To_End)
	testing.expect_value(t, tui.editor_text(&e), "one ")
	press(&e, .Delete_Word)
	testing.expect_value(t, tui.editor_text(&e), "")

	// Up and Down move between lines first and then through the history.
	tui.editor_remember(&e, "first")
	tui.editor_remember(&e, "second")
	tui.editor_remember(&e, "second")
	tui.editor_set(&e, "abcd\nef")
	press(&e, .Up)
	testing.expect_value(t, e.cursor, 2)
	press(&e, .Up)
	testing.expect_value(t, tui.editor_text(&e), "second")
	press(&e, .Up, .Up)
	testing.expect_value(t, tui.editor_text(&e), "first")
	press(&e, .Down, .Down)
	testing.expect_value(t, tui.editor_text(&e), "abcd\nef")

	tui.editor_set(&e, "")
	tui.editor_paste(&e, "a\r\nb\tc\x1b[31m\x00d\u009be\xff")
	testing.expect_value(t, tui.editor_text(&e), "a\nb    c[31mde")

	// Every key is safe at every place, also in an empty text.
	for text in ([]string{"", "\n", "\n\n", "a", "\u65e5\n\U0001f3b9 b"}) {
		for kind in tui.Key_Kind {
			for start in tui.Key_Kind {
				tui.editor_set(&e, text)
				press(&e, start, kind)
				testing.expect(t, e.cursor >= 0 && e.cursor <= len(e.text))
			}
		}
	}
}

@(test)
tui_wraps_to_the_width :: proc(t: ^testing.T) {
	wrapped :: proc(text: string, width: int, words: bool) -> string {
		rows := make([dynamic]string, context.temp_allocator)
		tui.wrap(&rows, {{text, .Plain}}, width, {"- ", .Plain}, {"  ", .Plain}, words, false, context.temp_allocator)
		return bare(strings.join(rows[:], "|", context.temp_allocator))
	}
	testing.expect_value(t, wrapped("one two three", 9, true), "- one two|  three")
	testing.expect_value(t, wrapped("one two three", 9, false), "- one two|   three")
	testing.expect_value(t, wrapped("abcdefghij", 6, true), "- abcd|  efgh|  ij")
	testing.expect_value(t, wrapped("\u65e5\u672c\u8a9e", 7, true), "- \u65e5\u672c|  \u8a9e") // two columns each
	testing.expect_value(t, wrapped("", 9, true), "- ")
}

// Without the styles; bold and dim are used even without color.
@(private = "file")
bare :: proc(row: string) -> string {
	state: textutil.Strip_State
	return textutil.strip_controls(&state, row, context.temp_allocator)
}

@(private = "file")
screen_of :: proc(v: ^tui.View, rows, columns: int) -> string {
	return bare(strings.join(tui.render(v, rows, columns).rows, "\n", context.temp_allocator))
}

@(test)
tui_renders_the_conversation :: proc(t: ^testing.T) {
	v: tui.View
	defer tui.view_destroy(&v)
	tui.set_status(&v, "ready", "/help")
	tui.add_text(&v, .User, "fix it\x1b[2J")
	tui.stream_text(&v, .Thought, "let me\nthink")
	tui.stream_text(&v, .Answer, "Done in `calc.py`.\x1b]0;tit")
	tui.stream_text(&v, .Answer, "le\x07 Really.") // the sequence is split
	tui.add_tool(&v, "edit_file", `{"path":"calc.py","old_text":"a - b","new_text":"a + b"}`)
	tui.add_tool(&v, "run_command", `{"command":"ls"}`)

	screen := screen_of(&v, 40, 60)
	for part in ([]string{"> fix it", "thought for 2 lines", "Done in calc.py. Really.", "* edit_file  calc.py", "- a - b", "+ a + b", "ready"}) {
		testing.expect(t, strings.contains(screen, part), screen)
	}
	testing.expect(t, !strings.contains(screen, "let me") && !strings.contains(screen, "title"), screen)
	v.details = true
	testing.expect(t, strings.contains(screen_of(&v, 40, 60), "let me"))
	v.details = false

	// The result goes to the latest open tool. A long one is cut.
	tui.end_tool(&v, "1\n2\n3\n4\n5\n6\n7\n8\n9", false)
	screen = screen_of(&v, 40, 60)
	testing.expect(t, strings.contains(screen, "... 3 more lines") && !strings.contains(screen, "    7"), screen)

	// Nothing breaks on a tiny screen, and no row is too wide.
	tui.add_text(&v, .Answer, "a long answer with \u65e5\u672c\u8a9e \U0001f3b9 and ```")
	tui.editor_insert(&v.editor, "typing \u65e5\u672c\u8a9e\nmore")
	for rows in 1 ..= 12 {
		for columns in 6 ..= 40 {
			frame := tui.render(&v, rows, columns)
			testing.expect_value(t, len(frame.rows), rows)
			testing.expect(t, frame.cursor_row < rows && frame.cursor_column < columns)
			for row in frame.rows {
				testing.expectf(t, tui.text_width(bare(row)) < columns, "%d columns: %q", columns, row)
			}
		}
	}
}

@(test)
tui_keeps_the_place_when_scrolled :: proc(t: ^testing.T) {
	v: tui.View
	defer tui.view_destroy(&v)
	for i in 0 ..< 40 {
		tui.add_text(&v, .Info, fmt.tprintf("line %d", i))
	}
	tui.render(&v, 12, 40)
	tui.scroll_by(&v, 20)
	before := tui.render(&v, 12, 40).rows[0]
	tui.stream_text(&v, .Answer, "new\ntext\n")
	frame := tui.render(&v, 12, 40)
	testing.expect_value(t, frame.rows[0], before)
	testing.expect(t, strings.contains(frame.rows[10], "rows below"), frame.rows[10])
	tui.scroll_by(&v, 1000)
	testing.expect(t, strings.contains(tui.render(&v, 12, 40).rows[0], "line 0"))
	tui.scroll_by(&v, -1000)
	testing.expect(t, strings.contains(screen_of(&v, 12, 40), "text"))
}

// The whole program on a terminal: a question, a yes, a no, and a clean exit.
@(test)
tui_asks_before_a_command :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, trust.remember(home, project), "")
	server: Fake_Server
	server_start(t, &server, {
		command_reply("touch first"), event_stream(OK_REPLY, "[DONE]"),
		command_reply("touch second"), event_stream(OK_REPLY, "[DONE]"),
	})
	arguments := []string{"--no-sandbox", "--base-url", fmt.tprintf("%s/v1", server.url)}
	code, screen := converse(t, home, project, {"NO_COLOR=1"}, arguments, {
		{"ready", "go\r"},
		// Typed right when the question comes: meant for something else.
		{"needs your answer", "y\r"},
		{"", ""},
		{"", "n\r"},
		{"ready", "again\r"},
		{"needs your answer", ""},
		{"", "y\r"},
		{"ready", "\x04"},
	}, 100, full = true)
	requests := server_stop(&server)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, len(requests), 4)
	testing.expect(t, !os.exists(join(project, "first")))
	testing.expect(t, os.exists(join(project, "second")))
	// It leaves the terminal as it was and says how to go on.
	leave := strings.index(screen, "\x1b[?1049l")
	testing.expect(t, strings.contains(screen, "\x1b[?1049h") && leave > 0, screen)
	testing.expect(t, strings.contains(screen[max(leave, 0):], "openvoid --resume "), screen)
}

@(test)
tui_needs_a_real_terminal :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, trust.remember(home, project), "")
	_, screen := converse(t, home, project, {"TERM=dumb"}, {}, {{"\n> ", "/exit\n"}}, 100, full = true)
	testing.expect(t, !strings.contains(screen, "\x1b[?1049h"), screen)
}

@(test)
tui_selects_text :: proc(t: ^testing.T) {
	v: tui.View
	defer tui.view_destroy(&v)
	v.color = true
	tui.add_text(&v, .Answer, "The quick brown fox jumps over the lazy dog.\n\nsecond /tmp/some-file.txt \u65e5\u672c\u8a9e end")
	place :: proc(v: ^tui.View, text: string) -> (row, column: int) {
		for line, i in tui.render(v, 14, 24).rows {
			plain := bare(line)
			if at := strings.index(plain, text); at >= 0 {
				return i, tui.text_width(plain[:at])
			}
		}
		return -1, -1
	}
	select :: proc(t: ^testing.T, v: ^tui.View, from, to: string) -> string {
		row, column := place(v, from)
		end_row, end_column := place(v, to)
		testing.expectf(t, row >= 0 && end_row >= 0, "%q or %q is not there", from, to)
		tui.clear_selection(v)
		tui.mouse_down(v, row, column)
		tui.mouse_drag(v, end_row, end_column + tui.text_width(to) - 1)
		return tui.mouse_up(v)
	}
	// Broken rows become one line again, without the indent.
	testing.expect_value(t, select(t, &v, "quick", "lazy"), "quick brown fox jumps over the lazy")
	testing.expect_value(t, select(t, &v, "dog.", "second"), "dog.\n\nsecond")
	testing.expect_value(t, select(t, &v, "\u672c", "\u672c"), "\u672c")
	// Upwards it is the same text.
	row, column := place(&v, "lazy")
	up_row, up_column := place(&v, "quick")
	tui.clear_selection(&v)
	tui.mouse_down(&v, row, column + 3)
	tui.mouse_drag(&v, up_row, up_column)
	testing.expect_value(t, tui.mouse_up(&v), "quick brown fox jumps over the lazy")
	shown := tui.render(&v, 14, 24).rows
	testing.expect(t, strings.contains(shown[up_row], "\x1b[7m") && strings.contains(shown[up_row], "\x1b[27m"), shown[up_row])

	// One click selects nothing, two a word, three the paragraph.
	tui.clear_selection(&v)
	tui.mouse_down(&v, row, column)
	testing.expect_value(t, tui.mouse_up(&v), "")
	tui.mouse_down(&v, row, column)
	testing.expect_value(t, tui.mouse_up(&v), "lazy")
	tui.mouse_down(&v, row, column)
	testing.expect(t, strings.has_suffix(tui.mouse_up(&v), "The quick brown fox jumps over the lazy dog."))
	// Outside of the conversation there is nothing.
	tui.mouse_down(&v, 13, 2)
	tui.mouse_drag(&v, 0, 0)
	testing.expect_value(t, tui.mouse_up(&v), "")
}

@(test)
tui_ranks_the_menu :: proc(t: ^testing.T) {
	names :: proc(typed: string, items: ..string) -> string {
		all := make([dynamic]tui.Menu_Item, context.temp_allocator)
		for item in items {
			append(&all, tui.Menu_Item{name = item})
		}
		found := make([dynamic]string, context.temp_allocator)
		for item in tui.rank(typed, all[:], 3) {
			append(&found, item.name)
		}
		return strings.join(found[:], " ", context.temp_allocator)
	}
	testing.expect_value(t, names("/re", "/clear", "/rewind", "/resume"), "/rewind /resume")
	testing.expect_value(t, names("", "b", "a"), "b a")
	testing.expect_value(t, names("view", "src/overview.md", "src/tui/view.odin", "x"), "src/tui/view.odin src/overview.md")
	testing.expect_value(t, names("STV", "src/tui/view.odin", "vts"), "src/tui/view.odin")
	testing.expect_value(t, names("zz", "a"), "")

	v: tui.View
	defer tui.view_destroy(&v)
	items: [20]tui.Menu_Item
	for &item, i in items {
		item = {fmt.tprintf("item%d", i), "a rather long\nexplanation \x1b[31m of it", ""}
	}
	tui.set_menu(&v, items[:])
	tui.move_menu(&v, -1)
	screen := screen_of(&v, 20, 30)
	testing.expect(t, strings.contains(screen, "> item19") && !strings.contains(screen, "item11 "), screen)
	for rows in 1 ..= 20 {
		for columns in 6 ..= 40 {
			frame := tui.render(&v, rows, columns)
			testing.expect_value(t, len(frame.rows), rows)
			for row in frame.rows {
				testing.expectf(t, tui.text_width(bare(row)) < columns, "%d columns: %q", columns, row)
			}
		}
	}
}

@(test)
tui_colors_code :: proc(t: ^testing.T) {
	marked :: proc(line, language: string) -> string {
		b := strings.builder_make(context.temp_allocator)
		for part in tui.code_styles(line, language) {
			if part.style == .Code {
				strings.write_string(&b, part.text)
			} else {
				fmt.sbprintf(&b, "<%v %s>", part.style, part.text)
			}
		}
		return strings.to_string(b)
	}
	testing.expect_value(t, marked(`if x == "a\"b" { return 10 } // why`, "odin"), `<Keyword if> x == <String "a\"b"> { <Keyword return> <Number 10> } <Comment // why>`)
	testing.expect_value(t, marked("a = 1 # note", "py"), "a = <Number 1> <Comment # note>")
	testing.expect_value(t, marked("don't iffy // x", "text"), "don't iffy // x")
	testing.expect_value(t, marked("+new", "diff"), "<Added +new>")
	testing.expect_value(t, marked("", "c"), "")
}

@(test)
tui_binds_keys :: proc(t: ^testing.T) {
	d: tui.Decoder
	defer tui.decoder_destroy(&d)
	testing.expect(t, tui.bind(&d, "ctrl-t", "details"))
	for wrong in ([]string{"ctrl-c", "ctrl-m", "t", "ctrl-T", "ctrl-", "alt-t"}) {
		testing.expect(t, !tui.bind(&d, wrong, "details"), wrong)
	}
	testing.expect(t, !tui.bind(&d, "ctrl-t", "explode"))
	tui.feed(&d, {0x14, 0x07, 0x12})
	for wanted in ([]tui.Key_Kind{.Details, .Open_Editor, .History}) {
		key, _ := tui.next_key(&d, true)
		testing.expect_value(t, key.kind, wanted)
	}
}

// Menu, theme, history, own editor and copying in the whole program.
@(test)
tui_helps_to_type :: proc(t: ^testing.T) {
	home, project := make_project(t)
	testing.expect_value(t, trust.remember(home, project), "")
	testing.expect(t, os.make_directory(join(home, "bin")) == nil)
	program :: proc(t: ^testing.T, path, text: string) {
		testing.expect(t, os.write_entire_file(path, text) == nil)
		testing.expect(t, os.change_mode(path, os.perm(0o755)) == nil)
	}
	program(t, join(home, "bin/write"), "#!/bin/sh\n[ \"$1\" = -x ] && echo 'from outside' >>\"$2\"\n")
	testing.expect(t, os.write_entire_file(join(project, "unusual-name.txt"), "content of it") == nil)
	server: Fake_Server
	server_start(t, &server, {
		event_stream(`{"choices":[{"delta":{"content":"the reply"},"finish_reason":"stop"}]}`, "[DONE]"),
		event_stream(OK_REPLY, "[DONE]"),
	})
	arguments := []string{"--base-url", fmt.tprintf("%s/v1", server.url)}
	environment := []string{"NO_COLOR=1", "OPENVOID_API_KEY=very-secret-key", fmt.tprintf("EDITOR=%s/bin/write -x", home)}
	code, screen := converse(t, home, project, environment, arguments, {
		{"ready", "/them"},
		{"the colors of", "\r"},
		{"Theme: neon", "/theme oce\r"},
		{"Theme: ocean", "look at @unusu"},
		{"> unusual-name.txt", "\r"},
		{"", " very-secret-key\r"},
		{"the reply", ""},
		{"ready", "/copy\r"},
		{"copied 9", "\x07"},
		{"from outside", "\x15"},
		{"", "\x12"},
		{"search: ", "LOOK"},
		{"", "\r"},
		{"", "\r"},
		{"ready", "\x04"},
	}, 100, full = true)
	requests := server_stop(&server)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, len(requests), 2)
	testing.expect(t, len(requests) == 2 && strings.contains(requests[0], "content of it"), screen)
	// Without a desktop the terminal gets it.
	testing.expect(t, strings.contains(screen, "\x1b]52;c;dGhlIHJlcGx5\x1b\\"))
	settings, _ := os.read_entire_file(join(home, ".config/openvoid/ui.json"), context.temp_allocator)
	testing.expect(t, strings.contains(string(settings), `"ocean"`), string(settings))
	history, _ := os.read_entire_file(join(home, ".local/share/openvoid/history.jsonl"), context.temp_allocator)
	testing.expect(t, strings.contains(string(history), "@unusual-name.txt [redacted]"), string(history))
	info, err := os.stat(join(home, ".local/share/openvoid/history.jsonl"), context.temp_allocator)
	testing.expect(t, err == nil && info.mode == os.perm(0o600))
}

@(test)
tui_gives_text_to_programs :: proc(t: ^testing.T) {
	home, _ := make_project(t)
	long := strings.repeat("line\n", 50_000, context.temp_allocator) // more than a pipe holds
	testing.expect(t, tui.pipe_to({"tee", join(home, "out")}, long))
	written, _ := os.read_entire_file(join(home, "out"), context.temp_allocator)
	testing.expect(t, string(written) == long)
	testing.expect(t, !tui.pipe_to({"false"}, "x"))
	testing.expect(t, !tui.pipe_to({"no-such-program"}, "x"))
}

// The rest of a huge paste must not become keys: its lines would be sent and run.
@(test)
tui_keeps_a_huge_paste_together :: proc(t: ^testing.T) {
	d: tui.Decoder
	defer tui.decoder_destroy(&d)
	text := strings.concatenate({strings.repeat("zwölf\r", tui.MAX_PASTE / 5, context.temp_allocator), "!touch x\r"}, context.temp_allocator)
	stream := strings.concatenate({"\x1b[200~", text, "\x1b[201~a"}, context.temp_allocator)
	pasted := strings.builder_make(context.temp_allocator)
	others := 0
	for start := 0; start < len(stream); start += 65521 {
		tui.feed(&d, transmute([]byte)stream[start:min(start + 65521, len(stream))])
		for {
			key := tui.next_key(&d, false) or_break
			if key.kind == .Paste {
				testing.expect(t, utf8.valid_string(key.text))
				strings.write_string(&pasted, key.text)
			} else {
				others += 1
				testing.expect_value(t, key.text, "a")
			}
		}
	}
	testing.expect(t, strings.to_string(pasted) == text)
	testing.expect_value(t, others, 1)
}

// Code breaks at any place. A space there belongs to it.
@(test)
tui_copies_broken_code_unchanged :: proc(t: ^testing.T) {
	v: tui.View
	defer tui.view_destroy(&v)
	v.color = true
	CODE :: "echo hell world and more words"
	tui.add_text(&v, .Answer, "```\n" + CODE + "\n```")
	for columns in 10 ..= 40 {
		tui.clear_selection(&v)
		shown := tui.render(&v, 20, columns).rows
		for row, i in shown {
			plain := bare(row)
			if at := strings.index(plain, "echo"); at >= 0 {
				for _ in 0 ..< 3 {
					tui.mouse_down(&v, i, tui.text_width(plain[:at]))
					tui.mouse_up(&v)
				}
				testing.expect_value(t, strings.trim_space(tui.selected_text(&v)), CODE)
				break
			}
		}
	}
}
