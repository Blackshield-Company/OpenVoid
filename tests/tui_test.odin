package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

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
		{"\x1b[<64;10;5M\x1b[<65;10;5M\x1b[<0;1;1M", "Wheel_Up Wheel_Down"},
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
		return strings.join(rows[:], "|", context.temp_allocator)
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
