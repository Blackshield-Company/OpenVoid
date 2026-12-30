package tools

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:text/regex"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

import "../interrupt"
import "../permissions"
import "../search"
import "../textutil"

MAX_GREP_MATCHES   :: 200
MAX_GREP_OUTPUT    :: 32 * 1024
MAX_GREP_LINE      :: 300
MAX_GREP_FILE_SIZE :: 8 * 1024 * 1024
MAX_GLOB_RESULTS   :: 200
SEARCH_TIMEOUT     :: 20 * time.Second

@(private)
Clock :: struct {
	start:   time.Tick,
	expired: bool,
}

@(private)
clock_stop :: proc(clock: ^Clock) -> bool {
	if time.tick_since(clock.start) > SEARCH_TIMEOUT {
		intrinsics.atomic_store(&clock.expired, true)
	}
	return intrinsics.atomic_load(&clock.expired) || interrupt.requested()
}

// The directory or file a search starts at: the workspace unless given.
@(private)
start_argument :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> (path: string, refusal: Result, ok: bool) {
	if _, given := args["path"]; !given {
		return gate.root, {}, true
	}
	path, _, refusal, ok = path_argument(gate, args, allocator)
	if ok && !os.exists(path) {
		return "", failure(allocator, "no such file or directory"), false
	}
	return
}

// The gate to walk with, and what goes in front of the names it finds. Outside
// the workspace, which needs full access, the start takes the workspace's place.
@(private)
search_base :: proc(gate: ^permissions.Gate, start: string) -> (base: permissions.Gate, prefix: string) {
	base = gate^
	if !permissions.contains(gate, start) {
		base.root = start
		prefix = start if start == "/" else strings.concatenate({start, "/"}, context.temp_allocator)
	}
	return
}

@(private)
compile_globs :: proc(pattern: string) -> (globs: []search.Glob, ok: bool) {
	patterns := search.expand_braces(pattern, context.temp_allocator) or_return
	globs = make([]search.Glob, len(patterns), context.temp_allocator)
	for each, i in patterns {
		globs[i] = search.compile_glob(strings.trim_prefix(each, "./"), context.temp_allocator) or_return
	}
	return globs, true
}

@(private)
matches_any :: proc(globs: []search.Glob, name: string) -> bool {
	for each in globs {
		if search.glob_matches(each, name) {
			return true
		}
	}
	return false
}

@(private)
glob_files :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result {
	pattern, has_pattern := textutil.string_field(args, "pattern")
	if !has_pattern || pattern == "" {
		return failure(allocator, "missing string argument \"pattern\"")
	}
	// A bare name such as "*.odin" is looked for everywhere.
	if !strings.contains(pattern, "/") {
		pattern = strings.concatenate({"**/", pattern}, context.temp_allocator)
	}
	State :: struct {
		using clock: Clock,
		globs:       []search.Glob,
		prefix:      int, // of names, up to the start directory
		found:       [dynamic]Found,
	}
	Found :: struct {
		name:     string,
		modified: i64,
	}
	state := State{start = time.tick_now()}
	state.found = make([dynamic]Found, context.temp_allocator)
	valid: bool
	if state.globs, valid = compile_globs(pattern); !valid {
		return failure(allocator, "the pattern is too long or has too many alternatives")
	}
	start, refusal, ok := start_argument(gate, args, allocator)
	if !ok {
		return refusal
	}
	if !permissions.is_directory(start) {
		return failure(allocator, "path is not a directory")
	}
	base, outside := search_base(gate, start)
	if start != base.root {
		state.prefix = len(start) - len(base.root) + (1 if base.root == "/" else 0)
	}

	walk := search.Walk {
		gate = &base,
		data = &state,
		visit = proc(data: rawptr, file: search.File) -> bool {
			state := (^State)(data)
			if matches_any(state.globs, file.name[state.prefix:]) {
				info, err := os.lstat(file.path, context.temp_allocator)
				append(&state.found, Found{file.name, info.modification_time._nsec if err == nil else 0})
			}
			return true
		},
		stop = proc(data: rawptr) -> bool { return clock_stop(&(^State)(data).clock) },
	}
	search.walk(&walk, start)

	// What was changed last is most likely what the task is about.
	slice.stable_sort_by(state.found[:], proc(a, b: Found) -> bool { return a.modified > b.modified })
	b := strings.builder_make(allocator)
	for file in state.found[:min(len(state.found), MAX_GLOB_RESULTS)] {
		fmt.sbprintf(&b, "%s%s\n", outside, file.name)
	}
	switch {
	case len(state.found) == 0:
		strings.write_string(&b, "no files match")
	case len(state.found) > MAX_GLOB_RESULTS:
		fmt.sbprintf(&b, "[truncated: the %d newest of %d files]", MAX_GLOB_RESULTS, len(state.found))
	}
	if state.expired {
		strings.write_string(&b, "\n[stopped early: the search took too long; narrow it with path]")
	}
	return {output = strings.to_string(b)}
}

@(private)
Grep :: struct {
	using clock:  Clock,
	pattern:      regex.Regular_Expression,
	literals:     []string, // every match contains all of them; longest first
	plain:        bool,     // the pattern is nothing but the first literal
	ignore_case:  bool,     // then the literals are in lower case
	outside:      string,   // in front of the names, see `search_base`
	env_files:    bool,     // search those too
	files:        []search.File,
	results:      []File_Matches, // one per file, on the heap
	next:         int,            // the next file to search, taken atomically
}

@(private)
File_Matches :: struct {
	text:  string, // whole lines of output
	count: int,
	note:  enum {None, Env, Big},
}

@(private)
GREP_THREADS :: 8
@(private)
GREP_BATCH :: 2048 // files; after each, there may be enough matches

@(private)
grep :: proc(gate: ^permissions.Gate, args: json.Object, allocator: runtime.Allocator) -> Result {
	pattern, has_pattern := textutil.string_field(args, "pattern")
	if !has_pattern || pattern == "" {
		return failure(allocator, "missing string argument \"pattern\"")
	}
	if problem := pattern_problem(pattern); problem != "" {
		return failure(allocator, "%s", problem)
	}
	g := Grep{start = time.tick_now()}
	g.ignore_case, _ = args["ignore_case"].(json.Boolean)
	g.literals, g.plain = required_literals(pattern)
	flags := regex.Flags{.Unicode, .No_Capture}
	if strings.contains_rune(pattern, '|') && has_negated_set(pattern) {
		flags += {.No_Optimization} // it would turn [^a]|b into [^ab]
	}
	if g.ignore_case {
		flags += {.Case_Insensitive}
		for &literal in g.literals {
			literal = strings.to_lower(literal, context.temp_allocator)
		}
	}
	err: regex.Error
	g.pattern, err = regex.create(adapted_pattern(pattern, g.ignore_case), flags, context.temp_allocator, context.temp_allocator)
	if err != nil {
		return failure(allocator, "not a valid regular expression: %v", err)
	}

	List :: struct {
		clock: ^Clock,
		globs: []search.Glob,
		files: [dynamic]search.File,
	}
	list := List{clock = &g.clock, files = make([dynamic]search.File, context.temp_allocator)}
	if name, given := textutil.string_field(args, "glob"); given && name != "" {
		if !strings.contains(name, "/") {
			name = strings.concatenate({"**/", name}, context.temp_allocator)
		}
		valid: bool
		if list.globs, valid = compile_globs(name); !valid {
			return failure(allocator, "the glob is too long or has too many alternatives")
		}
	}
	start, refusal, ok := start_argument(gate, args, allocator)
	if !ok {
		return refusal
	}
	g.env_files = gate.full_access
	if permissions.is_directory(start) {
		base: permissions.Gate
		base, g.outside = search_base(gate, start)
		walk := search.Walk {
			gate = &base,
			data = &list,
			visit = proc(data: rawptr, file: search.File) -> bool {
				list := (^List)(data)
				if list.globs == nil || matches_any(list.globs, file.name) {
					append(&list.files, file)
				}
				return true
			},
			stop = proc(data: rawptr) -> bool { return clock_stop((^List)(data).clock) },
		}
		search.walk(&walk, start)
	} else {
		append(&list.files, search.File{start, relative(gate, start)})
	}

	b := strings.builder_make(allocator)
	matches, env_files, big_files: int
	full := false
	for first := 0; first < len(list.files) && !full && !clock_stop(&g.clock); first += GREP_BATCH {
		g.files = list.files[first:min(first + GREP_BATCH, len(list.files))]
		g.results = make([]File_Matches, len(g.files), context.temp_allocator)
		g.next = 0
		grep_batch(&g)
		for result in g.results {
			env_files += 1 if result.note == .Env else 0
			big_files += 1 if result.note == .Big else 0
			text := result.text
			for line in strings.split_after_iterator(&text, "\n") {
				if full {
					break
				}
				strings.write_string(&b, line)
				matches += 1
				full = matches >= MAX_GREP_MATCHES || strings.builder_len(b) >= MAX_GREP_OUTPUT
			}
			delete(result.text, runtime.heap_allocator())
		}
	}

	if matches == 0 {
		strings.write_string(&b, "no matches\n")
	}
	if full {
		fmt.sbprintf(&b, "[stopped after %d matches; narrow the search]\n", matches)
	}
	if g.expired {
		strings.write_string(&b, "[stopped early: the search took too long; narrow it with path or glob]\n")
	}
	if env_files > 0 {
		fmt.sbprintf(&b, "[skipped %d .env files; read_file asks the user for them]\n", env_files)
	}
	if big_files > 0 {
		fmt.sbprintf(&b, "[skipped %d files over %d MiB]\n", big_files, MAX_GREP_FILE_SIZE / 1024 / 1024)
	}
	return {output = strings.to_string(b)}
}

// Searches `files`, with more threads if there are many.
@(private)
grep_batch :: proc(g: ^Grep) {
	threads: [GREP_THREADS - 1]^thread.Thread
	count := min(len(g.files) / 32, os.get_processor_core_count() - 1, len(threads))
	for i in 0 ..< count {
		threads[i] = thread.create_and_start_with_poly_data(g, grep_worker)
	}
	grep_worker(g)
	for each in threads[:max(count, 0)] {
		if each != nil {
			thread.join(each)
			thread.destroy(each)
		}
	}
}

@(private)
grep_worker :: proc(g: ^Grep) {
	// Results outlive the thread, so they cannot be in its temp allocator.
	context.allocator = runtime.heap_allocator()
	buffer, folded: [dynamic]byte
	defer delete(buffer)
	defer delete(folded)
	for !clock_stop(&g.clock) {
		at := intrinsics.atomic_add(&g.next, 1)
		if at >= len(g.files) {
			return
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		g.results[at] = grep_file(g, g.files[at], &buffer, &folded)
	}
}

@(private)
grep_file :: proc(g: ^Grep, file: search.File, buffer, folded: ^[dynamic]byte) -> (result: File_Matches) {
	if !g.env_files && permissions.is_env_file(file.name) {
		result.note = .Env
		return
	}
	if !read_searchable(file.path, buffer, &result) {
		return
	}
	text := string(buffer[:])
	haystack := text // where the literals are looked for
	if g.ignore_case && len(g.literals) > 0 {
		resize(folded, len(buffer))
		for c, i in buffer {
			folded[i] = c | 0x20 if c - 'A' < 26 else c
		}
		haystack = string(folded[:])
	}

	b: strings.Builder
	groups: [10]string
	positions: [10][2]int
	capture := regex.Capture{groups = groups[:], pos = positions[:]}
	number := 0
	lines: for at := 0; at < len(text); {
		if len(g.literals) > 0 {
			// Jump to the next line that can match.
			next := strings.index(haystack[at:], g.literals[0])
			if next < 0 {
				break
			}
			line_start := strings.last_index_byte(text[at:at + next], '\n') + 1
			number += strings.count(text[at:at + line_start], "\n")
			at += line_start
		}
		start := at
		end := strings.index_byte(text[at:], '\n')
		end = len(text) if end < 0 else at + end
		line := strings.trim_suffix(text[at:end], "\r")
		number += 1
		at = end + 1

		if !g.plain {
			for literal in g.literals {
				if !strings.contains(haystack[start:end], literal) {
					continue lines
				}
			}
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			if number % 1024 == 0 && clock_stop(&g.clock) {
				break
			}
			_, found := regex.match_with_preallocated_capture(g.pattern, line, &capture)
			if !found {
				continue
			}
		}
		shown, cut := line, ""
		if len(shown) > MAX_GREP_LINE {
			size := MAX_GREP_LINE
			for size > 0 && !utf8.rune_start(shown[size]) {
				size -= 1
			}
			shown, cut = shown[:size], "..."
		}
		fmt.sbprintf(&b, "%s%s:%d: %s%s\n", g.outside, file.name, number, shown, cut)
		result.count += 1
		if result.count >= MAX_GREP_MATCHES {
			break
		}
	}
	result.text = strings.to_string(b)
	return
}

// Reads a file into `buffer`, unless it is large or binary.
@(private)
read_searchable :: proc(path: string, buffer: ^[dynamic]byte, result: ^File_Matches) -> bool {
	fd, opened := search.open_exactly(path)
	if !opened {
		return false
	}
	defer linux.close(fd)
	info: linux.Stat
	if linux.fstat(fd, &info) != .NONE || !linux.S_ISREG(info.mode) {
		return false
	}
	if info.size > MAX_GREP_FILE_SIZE {
		result.note = .Big
		return false
	}
	resize(buffer, int(info.size))
	size := 0
	for size < len(buffer) {
		count, err := linux.read(fd, buffer[size:])
		if err == .EINTR {
			continue
		}
		if err != .NONE || count <= 0 {
			break
		}
		if size == 0 && bytes.index_byte(buffer[:min(count, 8192)], 0) >= 0 {
			return false
		}
		size += count
	}
	resize(buffer, size)
	return true
}

// The library turns "x{1000}" into a thousand copies, and these multiply.
@(private)
pattern_problem :: proc(pattern: string) -> string {
	if len(pattern) > 1000 {
		return "the pattern is too long"
	}
	if strings.contains_any(pattern, "\n\x00") {
		return "the pattern cannot contain a line break; every line is searched on its own"
	}
	for i := 0; i < len(pattern); i += 1 {
		if pattern[i] != '\\' || i + 1 == len(pattern) {
			continue
		}
		i += 1
		switch pattern[i] {
		case 'd', 'D', 'w', 'W', 's', 'S', 'b', 'B', 'f', 'n', 'r', 't':
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
			// The library would drop the backslash without a word.
			return fmt.tprintf("\\%c is not supported in patterns", pattern[i])
		}
	}
	copies := 1
	for c, i in pattern {
		if c != '{' {
			continue
		}
		rest := pattern[i + 1:]
		end := strings.index_byte(rest, '}')
		if end < 0 {
			continue
		}
		low, _, high := strings.partition(rest[:end], ",")
		a, _ := strconv.parse_int(low, 10)
		b, _ := strconv.parse_int(high, 10)
		copies *= clamp(max(a, b), 1, 10_000)
		if copies > 2000 {
			return "the repetition counts in the pattern are too large"
		}
	}
	return ""
}

// Escapes what the library reads differently from other engines: "]" at the
// start of a class, "{" as text, "#", and a dash that is no range, after \w and the like or before
// a backslash. The last can even stop the whole program. Groups do not capture,
// because the library counts them and allows only a few. With `ignore_case`, letters
// whose other form the library does not know get it here.
@(private)
adapted_pattern :: proc(pattern: string, ignore_case := false) -> string {
	b := strings.builder_make(context.temp_allocator)
	in_class, after_set := false, false
	for i := 0; i < len(pattern); i += 1 {
		c := pattern[i]
		next := pattern[i + 1] if i + 1 < len(pattern) else 0
		switch {
		case c >= 0x80 && ignore_case:
			letter, size := utf8.decode_rune(pattern[i:])
			text := pattern[i:i + size]
			i += size - 1
			more := other_cases(letter)
			next = pattern[i + 1] if i + 1 < len(pattern) else 0
			switch {
			case more == "" || in_class && (next == '-' || strings.has_suffix(strings.to_string(b), "-")): // a range
				strings.write_string(&b, text)
			case in_class:
				fmt.sbprintf(&b, "%s%s", text, more)
			case:
				fmt.sbprintf(&b, "[%s%s]", text, more)
			}
			after_set = false
			continue
		case c == '\\' && next >= 0x80:
			continue // means the same without
		case c == '\\' && next != 0:
			strings.write_byte(&b, c)
			strings.write_byte(&b, next)
			i += 1
			after_set = strings.contains_rune("dDwWsS", rune(next))
			continue
		case c == '[' && !in_class:
			in_class = true
			strings.write_byte(&b, c)
			if next == '^' {
				strings.write_byte(&b, next)
				i += 1
			}
			if i + 1 < len(pattern) && pattern[i + 1] == ']' {
				strings.write_string(&b, "\\]")
				i += 1
			}
			after_set = false
			continue
		case c == ']':
			in_class = false
		case c == '(' && !in_class && next != '?':
			strings.write_string(&b, "(?:")
			after_set = false
			continue
		case c == '{' && !in_class && !is_repetition(pattern[i:]):
			strings.write_byte(&b, '\\') // as in "struct {"
		case c == '#' && !in_class:
			strings.write_byte(&b, '\\') // a comment for the library
		case c == '-' && in_class && (after_set || next == '\\'):
			strings.write_byte(&b, '\\')
		}
		strings.write_byte(&b, c)
		after_set = false
	}
	return strings.to_string(b)
}

// The small and large forms of letters that core:unicode misses, such as the comma
// letters of Romanian. "" for all others. In the temp allocator.
@(private)
other_cases :: proc(letter: rune) -> string {
	switch letter { // the only one with three
	case '\u03a3': return "\u03c3\u03c2"
	case '\u03c3': return "\u03a3\u03c2"
	case '\u03c2': return "\u03a3\u03c3"
	}
	for pair in ([][2]rune{{0x0400, 0x0450}, {0x040d, 0x045d}, {0x04c0, 0x04cf}}) {
		if letter == pair[0] || letter == pair[1] {
			return fmt.tprint(pair[1] if letter == pair[0] else pair[0])
		}
	}
	// Here a small letter follows each large one.
	for row in ([][2]rune{{0x01f8, 0x01f9}, {0x0218, 0x021f}, {0x0222, 0x0233}, {0x0246, 0x024f}, {0x048a, 0x048f}, {0x04c5, 0x04ce}, {0x04ec, 0x04ed}, {0x04f6, 0x052f}}) {
		if letter >= row[0] && letter <= row[1] {
			return fmt.tprint(row[0] + (letter - row[0]) ~ 1)
		}
	}
	return ""
}

@(private)
has_negated_set :: proc(pattern: string) -> bool {
	for part in ([]string{"[^", "\\D", "\\W", "\\S"}) {
		if strings.contains(pattern, part) {
			return true
		}
	}
	return false
}

@(private)
is_repetition :: proc(text: string) -> bool {
	end := strings.index_byte(text, '}')
	if end < 2 {
		return false
	}
	for c in text[1:end] {
		if c != ',' && (c < '0' || c > '9') {
			return false
		}
	}
	return text[1:end] != "," && strings.count(text[1:end], ",") <= 1
}

// Texts that every match must contain, longest first, so that most files and
// lines never reach the slow matcher. `whole` if the pattern is only that.
@(private)
required_literals :: proc(pattern: string) -> (literals: []string, whole: bool) {
	if strings.contains_rune(pattern, '|') {
		return
	}
	runs := make([dynamic]string, context.temp_allocator)
	run := strings.builder_make(context.temp_allocator)
	finish :: proc(runs: ^[dynamic]string, run: ^strings.Builder) {
		if strings.builder_len(run^) > 0 {
			append(runs, strings.clone(strings.to_string(run^), context.temp_allocator))
		}
		strings.builder_reset(run)
	}
	whole = true
	depth := 0
	for i := 0; i < len(pattern); i += 1 {
		c := pattern[i]
		is_text := true
		switch c {
		case '\\':
			i += 1
			if i >= len(pattern) {
				return nil, false
			}
			c = pattern[i]
			switch c {
			case 'd', 'D', 'w', 'W', 's', 'S', 'b', 'B':
				is_text = false
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
				return nil, false // \x41 and the like
			case 0x80 ..= 0xff:
				is_text = false
			}
		case '[':
			// Skips the class; "]" may come first in it.
			i += 1
			if i < len(pattern) && pattern[i] == '^' {
				i += 1
			}
			for first := i; i < len(pattern) && (pattern[i] != ']' || i == first); i += 1 {
				if pattern[i] == '\\' {
					i += 1
				}
			}
			is_text = false
		case '(':
			depth += 1
			is_text = false
		case ')':
			depth -= 1
			is_text = false
		case '{':
			// The digits of a repetition are no text.
			for i < len(pattern) && pattern[i] != '}' {
				i += 1
			}
			is_text = false
		case '.', '^', '$', '*', '+', '?', '}', ']':
			is_text = false
		case 0x80 ..= 0xff:
			is_text = false // a repetition would apply to more than this byte
		}
		repeated := i + 1 < len(pattern) && strings.contains_rune("*?{+", rune(pattern[i + 1]))
		if !is_text || depth > 0 || repeated {
			whole = false
			finish(&runs, &run)
			continue
		}
		strings.write_byte(&run, c)
	}
	finish(&runs, &run)
	slice.sort_by(runs[:], proc(a, b: string) -> bool { return len(a) > len(b) })
	return runs[:], whole
}
