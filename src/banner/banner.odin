// The start banner: banner.txt, painted with a purple gradient.
package banner

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode/utf8"

@(private)
ART := #load("banner.txt", string)

NAME :: "OpenVoid"

Colors :: enum {
	Plain,
	Indexed, // the 256-color palette
	Truecolor,
}

@(private)
STOPS :: [4][3]f64{{0x6A, 0x00, 0xD6}, {0x8F, 0x00, 0xFF}, {0xC7, 0x7D, 0xFF}, {0xFF, 0x7E, 0xDB}}

// Chooses colors from the values of NO_COLOR, COLORTERM and TERM.
choose_colors :: proc(no_color, colorterm, term: string) -> Colors {
	switch {
	case no_color != "", term == "dumb":
		return .Plain
	case colorterm == "truecolor", colorterm == "24bit":
		return .Truecolor
	}
	return .Indexed
}

// The art is a picture, an empty line and the wordmark.
parts :: proc() -> (picture, wordmark: string) {
	picture, _, wordmark = strings.partition(strings.trim_right(ART, "\n"), "\n\n")
	return
}

// The banner for a terminal with this many columns: everything, or only the
// wordmark, or only the name. Ends with a newline.
render :: proc(columns: int, colors: Colors, allocator := context.allocator) -> string {
	picture, wordmark := parts()
	return compose(picture, wordmark, columns, colors, allocator)
}

compose :: proc(picture, wordmark: string, columns: int, colors: Colors, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	full := max(width(picture), width(wordmark))
	switch {
	case columns >= full:
		paint(&b, picture, full, colors)
		strings.write_byte(&b, '\n')
		paint(&b, wordmark, full, colors)
	case columns >= width(wordmark):
		paint(&b, wordmark, width(wordmark), colors)
	case:
		paint(&b, NAME, len(NAME), colors)
	}
	return strings.to_string(b)
}

@(private)
width :: proc(text: string) -> (columns: int) {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		columns = max(columns, utf8.rune_count_in_string(line))
	}
	return
}

// Same formula as the script that drew the art: mostly left to right, partly
// top to bottom.
@(private)
paint :: proc(b: ^strings.Builder, text: string, columns: int, colors: Colors) {
	rows := strings.count(text, "\n") + 1
	rest := text
	row := 0
	for line in strings.split_lines_iterator(&rest) {
		column := 0
		current := [3]int{-1, -1, -1}
		for r in line {
			if colors != .Plain && r != ' ' {
				color := gradient(0.65 * f64(column) / f64(columns) + 0.35 * f64(row) / f64(rows))
				if color != current {
					write_color(b, color, colors)
					current = color
				}
			}
			strings.write_rune(b, r)
			column += 1
		}
		if current[0] >= 0 {
			strings.write_string(b, "\x1b[0m")
		}
		strings.write_byte(b, '\n')
		row += 1
	}
}

@(private)
gradient :: proc(position: f64) -> (color: [3]int) {
	stops := STOPS
	scaled := clamp(position, 0, 1) * f64(len(stops) - 1)
	i := min(int(scaled), len(stops) - 2)
	for &channel, c in color {
		channel = int(math.round(math.lerp(stops[i][c], stops[i + 1][c], scaled - f64(i))))
	}
	return
}

@(private)
write_color :: proc(b: ^strings.Builder, color: [3]int, colors: Colors) {
	if colors == .Truecolor {
		fmt.sbprintf(b, "\x1b[38;2;%d;%d;%dm", color.r, color.g, color.b)
		return
	}
	// The nearest entry of the palette's 6x6x6 color cube.
	levels := [6]int{0, 95, 135, 175, 215, 255}
	index := 0
	for channel in color {
		nearest := 0
		for level, i in levels {
			if abs(level - channel) < abs(levels[nearest] - channel) {
				nearest = i
			}
		}
		index = index * 6 + nearest
	}
	fmt.sbprintf(b, "\x1b[38;5;%dm", 16 + index)
}
