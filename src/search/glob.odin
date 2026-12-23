// Finds files: glob patterns, .gitignore rules, and a walk over a directory
// that respects them.
package search

import "core:strings"
import "core:unicode/utf8"

// A compiled pattern. `*` and `?` stay within one path component, `**` crosses
// them. Matching takes time proportional to pattern times path, whatever the
// pattern: a project's .gitignore must not be able to stall the program.
Glob :: struct {
	tokens: []Token,
	plain:  string, // the pattern itself if nothing in it is special
	suffix: string, // for "*.log": ".log"
}

@(private)
Token_Kind :: enum {
	Rune,
	Any,       // ?
	Star,      // *
	Everything, // ** at the end
	Folders,   // **/ : zero or more whole components
	In_Folder, // follows Folders: inside one of these components
	Class,     // [a-z]
}

@(private)
Token :: struct {
	kind:    Token_Kind,
	value:   rune,
	ranges:  [][2]rune,
	negated: bool,
}

MAX_PATTERN :: 512

compile_glob :: proc(pattern: string, allocator := context.allocator) -> (glob: Glob, ok: bool) {
	if len(pattern) > MAX_PATTERN {
		return
	}
	runes := utf8.string_to_runes(pattern, context.temp_allocator)
	tokens := make([dynamic]Token, allocator)
	for i := 0; i < len(runes); i += 1 {
		switch r := runes[i]; r {
		case '*':
			stars := i
			for i + 1 < len(runes) && runes[i + 1] == '*' {
				i += 1
			}
			whole := i > stars && (stars == 0 || runes[stars - 1] == '/')
			switch {
			case whole && i + 1 == len(runes):
				append(&tokens, Token{kind = .Everything})
			case whole && runes[i + 1] == '/':
				append(&tokens, Token{kind = .Folders}, Token{kind = .In_Folder})
				i += 1
			case:
				append(&tokens, Token{kind = .Star})
			}
		case '?':
			append(&tokens, Token{kind = .Any})
		case '[':
			class, end, valid := compile_class(runes, i, allocator)
			if valid {
				append(&tokens, class)
				i = end
			} else {
				append(&tokens, Token{kind = .Rune, value = r})
			}
		case '\\':
			if i + 1 < len(runes) {
				i += 1
			}
			append(&tokens, Token{kind = .Rune, value = runes[i]})
		case:
			append(&tokens, Token{kind = .Rune, value = r})
		}
	}
	glob.tokens = tokens[:]
	SPECIAL :: "*?[\\"
	if !strings.contains_any(pattern, SPECIAL) {
		glob.plain = strings.clone(pattern, allocator)
	} else if len(pattern) > 1 && pattern[0] == '*' && !strings.contains_any(pattern[1:], SPECIAL + "/") {
		glob.suffix = strings.clone(pattern[1:], allocator)
	}
	return glob, true
}

@(private)
compile_class :: proc(runes: []rune, start: int, allocator := context.allocator) -> (token: Token, end: int, ok: bool) {
	i := start + 1
	token.kind = .Class
	if i < len(runes) && (runes[i] == '!' || runes[i] == '^') {
		token.negated = true
		i += 1
	}
	ranges := make([dynamic][2]rune, allocator)
	for first := i; i < len(runes); i += 1 {
		if runes[i] == ']' && i > first {
			token.ranges = ranges[:]
			return token, i, true
		}
		if runes[i] == '\\' && i + 1 < len(runes) {
			i += 1
		}
		low := runes[i]
		high := low
		if i + 2 < len(runes) && runes[i + 1] == '-' && runes[i + 2] != ']' {
			high = runes[i + 2]
			i += 2
		}
		append(&ranges, [2]rune{low, high})
	}
	return
}

// Whether the whole path matches. Runs all possible positions in the pattern
// side by side instead of backtracking.
glob_matches :: proc(glob: Glob, path: string) -> bool {
	// Most patterns are this simple, and big projects ask very often.
	if glob.plain != "" {
		return path == glob.plain
	}
	if glob.suffix != "" {
		return strings.has_suffix(path, glob.suffix) && !strings.contains_rune(path[:len(path) - len(glob.suffix)], '/')
	}

	count := len(glob.tokens)
	storage: [2 * (MAX_PATTERN * 2 + 1)]bool = ---
	now, next := storage[:count + 1], storage[count + 1:2 * (count + 1)]
	for &active in storage[:2 * (count + 1)] {
		active = false
	}

	// Marks a position and all that can be reached without reading a rune.
	enter :: proc(tokens: []Token, set: []bool, at: int) {
		at := at
		for {
			set[at] = true
			if at == len(tokens) {
				return
			}
			#partial switch tokens[at].kind {
			case .Star, .Everything: at += 1
			case .Folders:           at += 2
			case:                    return
			}
		}
	}

	enter(glob.tokens, now, 0)
	for r in path {
		alive := false
		for active, at in now[:count] {
			if !active {
				continue
			}
			token := glob.tokens[at]
			target := -1
			switch token.kind {
			case .Rune:       if r == token.value { target = at + 1 }
			case .Any:        if r != '/' { target = at + 1 }
			case .Star:       if r != '/' { target = at }
			case .Everything: target = at
			case .Folders:    if r != '/' { target = at + 1 }
			case .In_Folder:  target = at - 1 if r == '/' else at
			case .Class:
				inside := false
				for range in token.ranges {
					inside ||= range[0] <= r && r <= range[1]
				}
				if r != '/' && inside != token.negated {
					target = at + 1
				}
			}
			if target >= 0 {
				enter(glob.tokens, next, target)
				alive = true
			}
		}
		if !alive {
			return false
		}
		now, next = next, now
		for &active in next {
			active = false
		}
	}
	return now[count]
}

// Turns "a.{b,c}" into "a.b" and "a.c". Returns false for too many results.
expand_braces :: proc(pattern: string, allocator := context.allocator) -> (patterns: []string, ok: bool) {
	LIMIT :: 64
	waiting := make([dynamic]string, context.temp_allocator)
	done := make([dynamic]string, allocator)
	append(&waiting, pattern)
	for len(waiting) > 0 {
		if len(waiting) + len(done) > LIMIT {
			return nil, false
		}
		current := pop(&waiting)
		open := strings.index_byte(current, '{')
		close := -1
		commas := make([dynamic]int, context.temp_allocator)
		if open >= 0 {
			depth := 0
			scan: for i in open ..< len(current) {
				switch current[i] {
				case '{': depth += 1
				case ',': if depth == 1 { append(&commas, i) }
				case '}':
					depth -= 1
					if depth == 0 {
						close = i
						break scan
					}
				}
			}
		}
		if close < 0 || len(commas) == 0 {
			append(&done, strings.clone(current, allocator))
			continue
		}
		append(&commas, close)
		start := open + 1
		for comma in commas {
			append(&waiting, strings.concatenate({current[:open], current[start:comma], current[close + 1:]}, context.temp_allocator))
			start = comma + 1
		}
	}
	return done[:], true
}
