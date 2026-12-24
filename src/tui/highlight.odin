package tui

import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// Words that are special in at least one common language. One list is enough:
// it only decides about colors.
@(private)
KEYWORDS := [?]string {
	"and", "as", "async", "await", "bool", "break", "case", "cast", "catch", "chan", "char", "class", "const", "context", "continue", "def",
	"default", "defer", "del", "delete", "distinct", "do", "done", "elif", "else", "enum", "esac", "except", "export", "extends", "extern",
	"false", "fi", "finally", "float", "fn", "for", "foreign", "from", "func", "function", "global", "go", "goto", "if", "impl", "implements",
	"import", "in", "int", "interface", "is", "lambda", "let", "local", "long", "loop", "map", "match", "mod", "module", "mut", "namespace",
	"new", "nil", "none", "None", "nonlocal", "not", "null", "or", "or_break", "or_continue", "or_else", "or_return", "package", "pass",
	"private", "proc", "protected", "pub", "public", "raise", "range", "return", "select", "self", "Self", "short", "signed", "sizeof",
	"static", "string", "struct", "super", "switch", "template", "then", "this", "throw", "trait", "transmute", "true", "True", "False", "try",
	"type", "typedef", "typename", "union", "unsafe", "unsigned", "use", "using", "var", "virtual", "void", "volatile", "when", "where",
	"while", "with", "yield",
}

// How a language writes a comment that goes to the end of the line.
@(private)
comment_mark :: proc(language: string) -> string {
	switch language {
	case "py", "python", "sh", "bash", "zsh", "fish", "shell", "rb", "ruby", "yaml", "yml", "toml", "ini", "make", "makefile", "dockerfile", "r", "perl", "pl", "nix", "cmake", "conf":
		return "#"
	case "sql", "lua", "haskell", "hs", "ada", "elm":
		return "--"
	case "json", "text", "txt", "md", "markdown", "diff", "html", "xml", "css":
		return ""
	}
	return "//"
}

// The name of the language from the end of a path.
language_of :: proc(path: string) -> string {
	name := path[strings.last_index_byte(path, '/') + 1:]
	if name == "Makefile" || name == "Dockerfile" {
		return strings.to_lower(name, context.temp_allocator)
	}
	return name[strings.last_index_byte(name, '.') + 1:]
}

// Colors one line of source code. In the temp allocator.
code_styles :: proc(line, language: string) -> []Segment {
	parts := make([dynamic]Segment, context.temp_allocator)
	if language == "diff" {
		style := Style.Code
		switch {
		case strings.has_prefix(line, "+"): style = .Added
		case strings.has_prefix(line, "-"): style = .Removed
		case strings.has_prefix(line, "@"): style = .Accent
		}
		append(&parts, Segment{line, style})
		return parts[:]
	}
	mark := comment_mark(language)
	at, plain_from := 0, 0
	flush :: proc(parts: ^[dynamic]Segment, line: string, from, to: int) {
		if to > from {
			append(parts, Segment{line[from:to], .Code})
		}
	}
	for at < len(line) {
		c := line[at]
		end := at
		style := Style.Code
		switch {
		// "#" also counts pages and colors, so only after a space.
		case mark != "" && strings.has_prefix(line[at:], mark) && (mark != "#" || at == 0 || line[at - 1] == ' '):
			end, style = len(line), .Comment
		case c == '"', c == '\'', c == '`':
			end = at + 1
			for end < len(line) && line[end] != c {
				end += 2 if line[end] == '\\' && c != '`' else 1
			}
			// An apostrophe or a lifetime is no string.
			if end >= len(line) {
				end = at
				at += 1
				continue
			}
			end, style = end + 1, .String
		case c >= '0' && c <= '9':
			for end < len(line) && (is_name(line[end]) || line[end] == '.') {
				end += 1
			}
			style = .Number
		case is_name(c):
			for end < len(line) && is_name(line[end]) {
				end += 1
			}
			if slice.contains(KEYWORDS[:], line[at:end]) {
				style = .Keyword
			} else {
				at = end
				continue
			}
		case:
			_, size := utf8.decode_rune(line[at:])
			at += max(size, 1)
			continue
		}
		flush(&parts, line, plain_from, at)
		append(&parts, Segment{line[at:end], style})
		at, plain_from = end, end
	}
	flush(&parts, line, plain_from, len(line))
	return parts[:]
}

@(private)
is_name :: proc(c: byte) -> bool {
	return c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c >= 0x80
}
