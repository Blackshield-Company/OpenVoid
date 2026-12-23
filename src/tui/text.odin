package tui

import "core:strings"
import "core:unicode/utf8"

Style :: enum {
	Plain,
	Dim,
	Bold,
	Heading,
	Code,
	User,
	Accent,
	Added,
	Removed,
	Warning,
	Error,
}

Segment :: struct {
	text:  string,
	style: Style,
}

@(private)
CODES := [Style]string {
	.Plain   = "",
	.Dim     = "\x1b[2m",
	.Bold    = "\x1b[1m",
	.Heading = "\x1b[1;38;5;141m",
	.Code    = "\x1b[38;5;183m",
	.User    = "\x1b[1;38;5;212m",
	.Accent  = "\x1b[38;5;135m",
	.Added   = "\x1b[38;5;114m",
	.Removed = "\x1b[38;5;203m",
	.Warning = "\x1b[38;5;221m",
	.Error   = "\x1b[1;38;5;203m",
}

@(private)
code :: proc(style: Style, color: bool) -> string {
	if color {
		return CODES[style]
	}
	#partial switch style {
	case .Plain, .Code, .Added, .Accent: return ""
	case .Dim, .Removed:                 return "\x1b[2m"
	}
	return "\x1b[1m"
}

// Columns that text takes on the screen.
text_width :: proc(text: string) -> int {
	_, _, width := utf8.grapheme_count(text)
	return width
}

// The start of `text` that fits.
fit :: proc(text: string, width: int) -> string {
	used := 0
	it := utf8.decode_grapheme_iterator_make(text)
	for part, grapheme in utf8.decode_grapheme_iterate(&it) {
		used += grapheme.width
		if used > width {
			return text[:grapheme.byte_index]
		}
		_ = part
	}
	return text
}

// Breaks one line of text into rows of at most `width` columns, at spaces if
// `words`. The text must be free of control characters. `indent` goes in front
// of every row but the first, which gets `first`.
wrap :: proc(rows: ^[dynamic]string, segments: []Segment, width: int, first, indent: Segment, words, color: bool, allocator := context.allocator) {
	Cell :: struct {
		text:  string,
		width: int,
		style: Style,
	}
	cells := make([dynamic]Cell, context.temp_allocator)
	for segment in segments {
		it := utf8.decode_grapheme_iterator_make(segment.text)
		for part, grapheme in utf8.decode_grapheme_iterate(&it) {
			append(&cells, Cell{part, grapheme.width, segment.style})
		}
	}

	start, prefix := 0, first
	for {
		room := max(width - text_width(prefix.text), 2)
		end, used, gap := start, 0, -1
		for end < len(cells) && used + cells[end].width <= room {
			if cells[end].text == " " {
				gap = end
			}
			used += cells[end].width
			end += 1
		}
		if end == start && end < len(cells) {
			end += 1
		}
		next := end
		if words && end < len(cells) && cells[end].text != " " && gap > start {
			end, next = gap, gap + 1
		} else if words && end < len(cells) && cells[end].text == " " {
			next = end + 1
		}

		b := strings.builder_make(allocator)
		style := Style.Plain
		write :: proc(b: ^strings.Builder, current: ^Style, text: string, style: Style, color: bool) {
			if style != current^ {
				if code(current^, color) != "" {
					strings.write_string(b, "\x1b[0m")
				}
				strings.write_string(b, code(style, color))
				current^ = style
			}
			strings.write_string(b, text)
		}
		if prefix.text != "" {
			write(&b, &style, prefix.text, prefix.style, color)
		}
		for cell in cells[start:end] {
			write(&b, &style, cell.text, cell.style, color)
		}
		if code(style, color) != "" {
			strings.write_string(&b, "\x1b[0m")
		}
		append(rows, strings.to_string(b))
		start, prefix = next, indent
		if start >= len(cells) {
			return
		}
	}
}

// Finds `code` and **bold** in a line. In the temp allocator.
inline_styles :: proc(line: string, base: Style) -> []Segment {
	segments := make([dynamic]Segment, context.temp_allocator)
	rest := line
	for rest != "" {
		at := strings.index_any(rest, "`*")
		if at < 0 {
			break
		}
		mark, style := "`", Style.Code
		if rest[at] == '*' {
			mark, style = "**", .Bold
		}
		body := rest[at:]
		length := -1
		if strings.has_prefix(body, mark) {
			length = strings.index(body[len(mark):], mark)
		}
		if length <= 0 {
			skip := at + 1
			append(&segments, Segment{rest[:skip], base})
			rest = rest[skip:]
			continue
		}
		append(&segments, Segment{rest[:at], base}, Segment{body[len(mark):][:length], style})
		rest = body[len(mark) * 2 + length:]
	}
	append(&segments, Segment{rest, base})
	return segments[:]
}
