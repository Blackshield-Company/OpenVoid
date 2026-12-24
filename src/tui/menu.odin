package tui

import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// A choice below the input: commands, files, earlier prompts.
Menu_Item :: struct {
	name:  string,
	about: string,
	value: string, // what it stands for
}

MENU_ROWS :: 8

// Copies the items. The first one is selected.
set_menu :: proc(v: ^View, items: []Menu_Item) {
	clear_menu(v)
	for item in items {
		append(&v.menu, Menu_Item{clean_line(item.name), clean_line(item.about), strings.clone(item.value)})
	}
}

clear_menu :: proc(v: ^View) {
	for item in v.menu {
		delete(item.name)
		delete(item.about)
		delete(item.value)
	}
	clear(&v.menu)
	v.menu_at = 0
}

// From the last one to the first and back.
move_menu :: proc(v: ^View, by: int) {
	if len(v.menu) > 0 {
		v.menu_at = (v.menu_at + by + len(v.menu)) % len(v.menu)
	}
}

@(private)
clean_line :: proc(text: string) -> string {
	line, _ := strings.replace_all(clean(text, context.temp_allocator), "\n", " ", context.temp_allocator)
	return strings.clone(line)
}

@(private)
menu_rows :: proc(v: ^View, width, most: int) -> []string {
	rows := make([dynamic]string, context.temp_allocator)
	limit := min(most, MENU_ROWS, len(v.menu))
	if limit <= 0 {
		return nil
	}
	first := clamp(v.menu_at - limit / 2, 0, len(v.menu) - limit)
	names := 0
	for item in v.menu {
		names = max(names, min(text_width(item.name), width / 2))
	}
	for item, i in v.menu[first:][:limit] {
		selected := first + i == v.menu_at
		name := fit(item.name, max(width - 4, 1))
		gap := strings.repeat(" ", max(names - text_width(name), 0) + 2, context.temp_allocator)
		about := fit(item.about, max(width - 2 - text_width(name) - len(gap), 0))
		mark := Segment{"> ", .User} if selected else Segment{"  ", .Plain}
		if about == "" {
			gap = ""
		}
		wrap(&rows, {{name, .User if selected else .Accent}, {gap, .Plain}, {about, .Dim}}, max(width, 4), mark, {}, false, v.color, context.temp_allocator)
	}
	return rows[:min(limit, len(rows))]
}

// How well `text` fits what was typed: the letters in the same order, best
// together, at the start of a word, and in a short text.
fuzzy :: proc(typed, text: string) -> (score: int, ok: bool) {
	if typed == "" {
		return 0, true
	}
	if at := strings.index(strings.to_lower(text, context.temp_allocator), strings.to_lower(typed, context.temp_allocator)); at >= 0 {
		// The length says little: /edits is as good as /exit for "/e".
		score = 1000 - len(text) / 8
		if at == 0 {
			score += 1000 if len(text) > len(typed) else 2000
		} else if is_start(text, at) {
			score += 500
		}
		return score, true
	}
	rest := typed
	run := 0
	for r, at in text {
		if rest == "" {
			break
		}
		wanted, size := utf8.decode_rune(rest)
		if unicode.to_lower(r) == unicode.to_lower(wanted) {
			run += 1
			score += run * 2 + (8 if is_start(text, at) else 0)
			rest = rest[size:]
		} else {
			run = 0
		}
	}
	return score - len(text) / 4, rest == ""
}

@(private)
is_start :: proc(text: string, at: int) -> bool {
	return at == 0 || strings.index_byte("/_-. ", text[at - 1]) >= 0
}

// The best `limit` items whose name or value fits; equally good ones stay in
// their order. In the temp allocator.
rank :: proc(typed: string, items: []Menu_Item, limit: int) -> []Menu_Item {
	Scored :: struct {
		item:  Menu_Item,
		score: int,
	}
	found := make([dynamic]Scored, context.temp_allocator)
	for item in items {
		if score, ok := fuzzy(typed, item.name); ok {
			append(&found, Scored{item, score})
		}
	}
	slice.stable_sort_by(found[:], proc(a, b: Scored) -> bool { return a.score > b.score })
	result := make([]Menu_Item, min(limit, len(found)), context.temp_allocator)
	for &item, i in result {
		item = found[i].item
	}
	return result
}
