package tests

import "core:strings"
import "core:testing"

import "../src/banner"

@(test)
banner_fits_the_terminal :: proc(t: ^testing.T) {
	art := #load("../src/banner/banner.txt", string)
	testing.expect_value(t, banner.render(64, .Plain, context.temp_allocator), art)
	testing.expect_value(t, banner.render(200, .Plain, context.temp_allocator), art)
	// The wordmark is as wide as the picture, so nothing lies in between.
	testing.expect_value(t, banner.render(63, .Plain, context.temp_allocator), "OpenVoid\n")
	testing.expect_value(t, banner.render(1, .Plain, context.temp_allocator), "OpenVoid\n")

	// With a wider picture, the wordmark is the step in between.
	testing.expect_value(t, banner.compose("******", "word", 6, .Plain, context.temp_allocator), "******\n\nword\n")
	testing.expect_value(t, banner.compose("******", "word", 5, .Plain, context.temp_allocator), "word\n")
	testing.expect_value(t, banner.compose("******", "word", 3, .Plain, context.temp_allocator), "OpenVoid\n")
}

@(test)
banner_colors :: proc(t: ^testing.T) {
	// The left edge is the first color; the middle is 0.325 of the way.
	testing.expect_value(t, banner.compose("**", "", 2, .Truecolor, context.temp_allocator),
		"\x1b[38;2;106;0;214m*\x1b[38;2;142;0;254m*\x1b[0m\n\n")
	indexed := banner.render(64, .Indexed, context.temp_allocator)
	testing.expect(t, strings.contains(indexed, "\x1b[38;5;") && !strings.contains(indexed, "38;2"))
	testing.expect(t, strings.has_prefix(banner.render(64, .Truecolor, context.temp_allocator), strings.repeat(" ", 16, context.temp_allocator)))

	// Without the colors, it is the same art.
	for colors in ([]banner.Colors{.Indexed, .Truecolor}) {
		testing.expect_value(t, strip(banner.render(64, colors, context.temp_allocator)), #load("../src/banner/banner.txt", string))
	}

	testing.expect_value(t, banner.choose_colors("", "truecolor", "xterm"), banner.Colors.Truecolor)
	testing.expect_value(t, banner.choose_colors("", "24bit", "xterm"), banner.Colors.Truecolor)
	testing.expect_value(t, banner.choose_colors("", "", "xterm-256color"), banner.Colors.Indexed)
	testing.expect_value(t, banner.choose_colors("1", "truecolor", "xterm"), banner.Colors.Plain)
	testing.expect_value(t, banner.choose_colors("", "", "dumb"), banner.Colors.Plain)
}
