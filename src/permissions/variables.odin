package permissions

import "core:os"
import "core:slice"
import "core:strings"

// The variables that a command line sets itself, as far as reading it tells. For
// the check in destructive.odin and for rules.

// `split` leaves these in its words. All but the last two end with END, and hold a
// name such as "X" or "{X:-y}".
@(private)
UNQUOTED :: '\x01' // a variable whose value is split into words
@(private)
QUOTED :: '\x02' // one whose value stays together
@(private)
END :: '\x03'
@(private)
SUBSTITUTION :: '\x04' // the output of a command
// And these stay after `put_values`: a variable that may be empty, and one that has a
// value, but nobody knows which.
@(private = "file")
UNKNOWN :: '\x05'
@(private = "file")
UNKNOWN_QUOTED :: '\x06'
@(private = "file")
OPAQUE :: '\x07'
@(private = "file")
GAP :: '\x08' // between words, only inside this file

@(private = "file")
MAX_BRANCHES :: 32 // values that a variable can have from several branches
@(private = "file")
MAX_VALUE :: 4096 // bytes; more is no path
@(private = "file")
MAX_TEXT :: 1 << 20 // written by one command line
@(private = "file")
MAX_NESTED :: 200 // shells inside each other

// Several values: from a loop, or set in one branch only.
@(private)
Variables :: struct {
	values:   map[Variable][]string,
	parents:  []int, // of the shells, see `split`
	outer:    ^Variables, // around sh -c "..." and the like
	outer_shell: int,
	home:     string,
	blocks:   int, // open loops and conditions
	must_be_set: bool, // set -u
	written:  int,
	too_long: bool, // to follow
}

@(private = "file")
Variable :: struct {
	shell: int,
	name:  string,
}

@(private)
variables_inside :: proc(outer: ^Variables, shell: int, parents: []int, home: string) -> Variables {
	return {
		values = make(map[Variable][]string, context.temp_allocator), parents = parents, outer = outer, outer_shell = shell, home = home,
		must_be_set = outer != nil && outer.must_be_set,
	}
}

// Puts the values into the words of a command and remembers what it sets. `inside` has
// what only its own programs see, as in X=1 sh -c '...'.
@(private)
put_values :: proc(v: ^Variables, segment: ^Segment, directory: string) -> (inside: Variables) {
	inside = variables_inside(v, segment.shell, {0}, v.home)
	raw := segment.words[:]
	command := command_words(segment^)
	before := raw[:len(raw) - len(command)]
	result := make([dynamic]string, 0, len(raw), context.temp_allocator)

	for word in before {
		switch word {
		case "if", "while", "until": v.blocks += 1
		}
		value := together(v, segment.shell, word, directory)
		append(&result, value[0] if len(value) > 0 else "")
		if name, added, is_assignment := assigned_name(word); is_assignment {
			if len(command) > 0 {
				assign(&inside, 0, name, added, value, false)
			} else {
				assign(v, segment.shell, name, added, value, segment.maybe || v.blocks > 0)
			}
		}
	}
	start := len(result)
	for word in command {
		append_words(v, &result, segment.shell, word, directory)
	}
	segment.words = result
	if len(result) == start {
		return
	}

	maybe := segment.maybe || v.blocks > 0
	words := result[start:]
	switch os.base(words[0]) {
	case "for", "select":
		v.blocks += 1
		if len(words) > 2 && words[2] == "in" {
			values := make([dynamic]string, context.temp_allocator)
			for word in command[3:] {
				append_words(v, &values, segment.shell, word, directory, keep = true)
			}
			assign_values(v, segment.shell, words[1], values[:], false)
		}
	case "case":
		v.blocks += 1
	case "fi", "done", "esac":
		v.blocks = max(v.blocks - 1, 0)
	case "export", "declare", "typeset", "local", "readonly":
		for word in command[1:] {
			if name, added, is_assignment := assigned_name(word); is_assignment {
				assign(v, segment.shell, name, added, together(v, segment.shell, word, directory), maybe)
			}
		}
	case "env":
		for word in command[1:] {
			if name, added, is_assignment := assigned_name(word); is_assignment {
				assign(&inside, 0, name, added, together(v, segment.shell, word, directory), false)
			}
		}
	case "read", "mapfile", "readarray", "getopts", "printf":
		is_printf := words[0] == "printf"
		for word, i in words[1:] {
			if is_name(word) && (!is_printf || words[i] == "-v") {
				assign_values(v, segment.shell, word, {opaque(word)}, false)
			}
		}
	case "unset":
		for word in words[1:] {
			if is_name(word) {
				assign_values(v, segment.shell, word, {""}, maybe)
			}
		}
	case "set":
		for word in words[1:] {
			v.must_be_set ||= word == "nounset" || strings.has_prefix(word, "-") && !strings.has_prefix(word, "--") && strings.contains(word, "u")
		}
	case "[", "[[", "test":
		// Who asks whether it is empty has thought of that.
		for word in words[1:] {
			if len(word) > 2 && (word[0] == UNKNOWN || word[0] == UNKNOWN_QUOTED) && strings.index_byte(word, END) == len(word) - 1 {
				if name := strings.trim(word[1:len(word) - 1], "{}"); is_name(name) {
					assign_values(v, segment.shell, name, {opaque(name)}, false)
				}
			}
		}
	case "git":
		rest := git_command(words[1:])
		if len(rest) > 0 && rest[0] == "config" {
			for word, i in rest {
				if strings.has_prefix(word, "alias.") && i + 1 < len(rest) {
					assign_values(v, segment.shell, word, {rest[i + 1]}, maybe)
				}
			}
		}
	}
	return
}

// What git runs if its command is an alias that the command line itself defines.
@(private)
git_aliased :: proc(v: ^Variables, arguments: []string) -> [][]string {
	rest := git_command(arguments)
	if len(rest) == 0 {
		return nil
	}
	options := arguments[:len(arguments) - len(rest)]
	key := strings.concatenate({"alias.", rest[0]}, context.temp_allocator)
	values, _ := look_up(v, 0, key)
	for option, i in options {
		if name, _, value := strings.partition(option, "="); i > 0 && options[i - 1] == "-c" && name == key {
			values = make([]string, 1, context.temp_allocator)
			values[0] = value
		}
	}
	found := make([dynamic][]string, context.temp_allocator)
	for value in values {
		words := make([dynamic]string, context.temp_allocator)
		if strings.has_prefix(value, "!") {
			append(&words, "sh", "-c", strings.join({value[1:], strings.join(rest[1:], " ", context.temp_allocator)}, " ", context.temp_allocator))
		} else {
			append(&words, "git")
			append(&words, ..options)
			start := len(words)
			segments, _ := split(value)
			append(&words, ..segments[0].words[:])
			if len(words) == start || words[start] == rest[0] { // git does not follow that
				continue
			}
			append(&words, ..rest[1:])
		}
		append(&found, words[:])
	}
	return found[:]
}

// The word as someone would write it, with "$X" for what is not known.
@(private)
plain :: proc(word: string) -> string {
	if !has_marks(word) {
		return word
	}
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(word) {
		switch word[i] {
		case UNQUOTED, QUOTED, UNKNOWN, UNKNOWN_QUOTED, OPAQUE:
			strings.write_byte(&b, '$')
		case END, SUBSTITUTION:
		case:
			strings.write_byte(&b, word[i])
		}
	}
	return strings.to_string(b)
}

@(private)
plain_words :: proc(words: []string) -> []string {
	result := make([]string, len(words), context.temp_allocator)
	for word, i in words {
		result[i] = plain(word)
	}
	return result
}

// A path in which everything unknown is a name, or nothing where it may be empty.
@(private)
fill :: proc(path: string, empty: bool) -> string {
	if !has_marks(path) {
		return path
	}
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(path); i += 1 {
		switch path[i] {
		case UNKNOWN, UNKNOWN_QUOTED, OPAQUE:
			if path[i] == OPAQUE || !empty {
				strings.write_string(&b, "$V")
			}
			i = mark_end(path, i)
		case:
			strings.write_byte(&b, path[i])
		}
	}
	return strings.to_string(b)
}

@(private)
may_be_empty :: proc(word: string) -> bool {
	return strings.index_byte(word, UNKNOWN) >= 0 || strings.index_byte(word, UNKNOWN_QUOTED) >= 0
}

// Nothing but one value that is not known.
@(private)
is_anything :: proc(word: string) -> bool {
	return len(word) > 0 && word[0] >= UNKNOWN && word[0] <= OPAQUE && mark_end(word, 0) == len(word) - 1
}

// Where `cd` goes. Without a quoted argument that is the home directory.
@(private)
cd_target :: proc(word: string) -> string {
	if word == "" || word[0] != UNKNOWN && word[0] != UNKNOWN_QUOTED {
		return word
	}
	end := mark_end(word, 0)
	switch {
	case end == len(word) - 1 && word[0] == UNKNOWN: return strings.concatenate({"~/", word}, context.temp_allocator)
	case end + 1 < len(word) && word[end + 1] == '/': return strings.concatenate({"/", word}, context.temp_allocator)
	}
	return word
}

// The marks must survive the cleaning of a path.
@(private)
without_slashes_in_marks :: proc(path: string) -> string {
	if !has_marks(path) {
		return path
	}
	result := strings.clone(path, context.temp_allocator)
	bytes := transmute([]byte)result
	for i := 0; i < len(bytes); i += 1 {
		if bytes[i] >= UNKNOWN && bytes[i] <= OPAQUE {
			for end := mark_end(path, i); i < end; i += 1 {
				if bytes[i] == '/' || bytes[i] == '.' {
					bytes[i] = '_'
				}
			}
		}
	}
	return result
}

@(private = "file")
has_marks :: proc(word: string) -> bool {
	for i in 0 ..< len(word) {
		if word[i] >= UNQUOTED && word[i] <= GAP {
			return true
		}
	}
	return false
}

@(private = "file")
mark_end :: proc(word: string, start: int) -> int {
	length := strings.index_byte(word[start:], END)
	return start + length if length >= 0 else len(word) - 1
}

@(private = "file")
opaque :: proc(name: string) -> string {
	return mark(OPAQUE, name)
}

@(private = "file")
mark :: proc(kind: byte, name: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, kind)
	strings.write_string(&b, name)
	strings.write_byte(&b, END)
	return strings.to_string(b)
}

@(private = "file")
is_name :: proc(text: string) -> bool {
	return text != "" && name_length(text) == len(text)
}

// Of the name of a variable at the start of the text.
@(private)
name_length :: proc(text: string) -> int {
	for i in 0 ..< len(text) {
		switch text[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '_':
		case '0' ..= '9':
			if i == 0 {
				return 0
			}
		case:
			return i
		}
	}
	return len(text)
}

// The name in X=value, X+=value and X[1]=value; the last two add to what is there.
@(private = "file")
assigned_name :: proc(word: string) -> (name: string, added, ok: bool) {
	equals: string
	name, equals, _ = strings.partition(word, "=")
	if equals == "" {
		return "", false, false
	}
	if bracket := strings.index_byte(name, '['); bracket >= 0 {
		return name[:bracket], true, is_name(name[:bracket])
	}
	added = strings.has_suffix(name, "+")
	name = strings.trim_suffix(name, "+")
	return name, added, is_name(name)
}

// `words` is the whole assignment, once for each value.
@(private = "file")
assign :: proc(v: ^Variables, shell: int, name: string, added: bool, words: []string, maybe: bool) {
	values := make([dynamic]string, context.temp_allocator)
	old: []string
	if added {
		old, _ = look_up(v, shell, name)
	}
	if len(old) == 0 {
		old = {""}
	}
	for word in words {
		_, _, value := strings.partition(word, "=")
		value, _ = strings.replace_all(value, "\x04", opaque(name), context.temp_allocator)
		for each in old {
			if len(values) >= max(MAX_BRANCHES, len(words)) {
				break
			}
			v.written += len(each) + len(value) + 1
			v.too_long ||= v.written > MAX_TEXT
			append(&values, strings.concatenate({each, value}, context.temp_allocator))
		}
	}
	assign_values(v, shell, name, values[:], maybe)
}

@(private = "file")
assign_values :: proc(v: ^Variables, shell: int, name: string, values: []string, maybe: bool) {
	all := make([dynamic]string, context.temp_allocator)
	if maybe {
		// It may still have the value from before.
		old, _ := look_up(v, shell, name)
		append(&all, ..old)
	}
	for value in values {
		text, _ := strings.replace_all(value, "\x04", opaque(name), context.temp_allocator)
		if len(text) > MAX_VALUE {
			text = opaque(name)
		}
		if !maybe || len(all) < MAX_BRANCHES && !slice.contains(all[:], text) {
			append(&all, text)
		}
	}
	v.values[{shell, name}] = all[:]
}

@(private = "file")
look_up :: proc(v: ^Variables, shell: int, name: string) -> (values: []string, found: bool) {
	if len(v.values) > 0 {
		at := shell
		for steps := 0; ; steps += 1 {
			if values, found = v.values[{at, name}]; found {
				return
			}
			if at == 0 {
				break
			}
			if steps > MAX_NESTED {
				v.too_long = true
				return
			}
			at = v.parents[at]
		}
	}
	if v.outer != nil {
		return look_up(v.outer, v.outer_shell, name)
	}
	return
}

// One word, once for each value that its variables can have.
@(private = "file")
together :: proc(v: ^Variables, shell: int, word, directory: string, split_words := false) -> []string {
	results := make([dynamic]string, 1, context.temp_allocator)
	results[0] = ""
	rest := word
	for rest != "" {
		at := strings.index_any(rest, "\x01\x02")
		literal := rest if at < 0 else rest[:at]
		values: []string = {literal}
		if at == 0 {
			end := mark_end(rest, 0)
			quoted := rest[0] == QUOTED || !split_words
			values = value_of(v, shell, rest[1:end], quoted, directory)
			rest = rest[end + 1:]
		} else {
			rest = rest[len(literal):]
		}
		next := make([dynamic]string, context.temp_allocator)
		// All pairs, or with too many of them, at least each start and each value once.
		pairs := len(results) * len(values)
		most := max(len(results), len(values), MAX_BRANCHES)
		for k in 0 ..< min(pairs, most) {
			start := results[k / len(values) if pairs <= most else k % len(results)]
			value := values[k % len(values)]
			v.written += len(start) + len(value) + 1
			if v.written > MAX_TEXT {
				v.too_long = true
				break
			}
			append(&next, strings.concatenate({start, value}, context.temp_allocator))
		}
		results = next
	}
	return results[:]
}

@(private = "file")
append_words :: proc(v: ^Variables, words: ^[dynamic]string, shell: int, word, directory: string, keep := false) {
	if !has_marks(word) {
		append(words, word)
		return
	}
	only_variables := word[0] == UNQUOTED && strings.index_any(word, "\x02\x04") < 0 && word[len(word) - 1] == END
	if v.too_long {
		append(words, word)
		return
	}
	for each in together(v, shell, word, directory, true) {
		text := each
		for part in strings.split_iterator(&text, "\x08") {
			if part != "" || !only_variables {
				final := part
				if !keep { // of substitutions
					final, _ = strings.replace_all(part, "\x04", "", context.temp_allocator)
				}
				append(words, final)
			}
		}
		if each == "" && !only_variables {
			append(words, "")
		}
	}
}

// `text` is "X" or "{X...}".
@(private = "file")
value_of :: proc(v: ^Variables, shell: int, text: string, quoted: bool, directory: string) -> []string {
	single :: proc(value: string) -> []string {
		values := make([]string, 1, context.temp_allocator)
		values[0] = value
		return values
	}
	name, operation := text, ""
	if strings.has_prefix(text, "{") {
		body := text[1:len(text) - 1]
		size := max(name_length(body), min(len(body), 1)) // others have one character
		name, operation = body[:size], body[size:]
		if end := strings.index_byte(operation, ']'); end > 0 && operation[0] == '[' {
			operation = operation[end + 1:]
		}
		if operation != "" && (name == "#" || name == "!") {
			return single(opaque(text) if name == "#" else mark(UNKNOWN_QUOTED if quoted else UNKNOWN, text))
		}
	}

	values, found := look_up(v, shell, name)
	if !found {
		switch name {
		case "HOME":
			values = single(v.home if operation != "" && v.home != "" else "$HOME")
			found = true
		case "PWD":
			values = single(directory if directory != "" else "$PWD")
			found = true
		case "OLDPWD", "USER", "LOGNAME", "HOSTNAME", "SHELL", "UID", "EUID", "PPID", "RANDOM", "SECONDS", "BASHPID", "LINENO", "$", "?", "#", "!", "-", "0", "_":
			values = single(opaque(name))
			found = true
		}
	}
	unknown := single(mark(UNKNOWN_QUOTED if quoted else UNKNOWN, text))
	if !found && v.must_be_set {
		unknown = single(opaque(text))
	}

	operand := strings.trim_prefix(operation, ":")
	switch {
	case operation == "":
		if !found {
			values = unknown
		}
	case strings.has_prefix(operand, "?"):
		if !found { // from now on it has a value
			values = single(opaque(name))
			assign_values(v, shell, name, values, false)
		}
	case strings.has_prefix(operand, "-"), strings.has_prefix(operand, "="):
		fallback := make([dynamic]string, context.temp_allocator)
		segments, _ := split(operand[1:])
		append(&fallback, ..together(v, shell, strings.join(segments[0].words[:], " ", context.temp_allocator), directory))
		all := make([dynamic]string, context.temp_allocator)
		for value in values {
			if value != "" {
				append(&all, value)
			}
		}
		if len(all) < max(len(values), 1) {
			append(&all, ..fallback[:])
		}
		values = all[:]
		if operand[0] == '=' && !found {
			assign_values(v, shell, name, values, false)
		}
	case found && (operation[0] == '%' || operation[0] == '#'):
		is_end := operation[0] == '%'
		pattern := strings.trim(strings.trim_left(operation, operation[:1]), `"'`)
		cut := make([]string, len(values), context.temp_allocator)
		for value, i in values {
			switch {
			case strings.contains_any(value, "\x04\x05\x06\x07"):
				return unknown
			case is_end && operation == "%/*":
				slash := strings.last_index_byte(value, '/')
				cut[i] = value[:slash] if slash >= 0 else value
			case strings.contains_any(pattern, "*?[\\$\x01\x02"):
				return unknown
			case:
				cut[i] = strings.trim_suffix(value, pattern) if is_end else strings.trim_prefix(value, pattern)
			}
		}
		values = cut
	case:
		return unknown
	}

	if quoted {
		return values
	}
	split_values := make([]string, len(values), context.temp_allocator)
	for value, i in values {
		split_values[i] = value
		if strings.contains_any(value, " \t\n") {
			copy := transmute([]byte)strings.clone(value, context.temp_allocator)
			for j := 0; j < len(copy); j += 1 {
				switch copy[j] {
				case UNKNOWN, UNKNOWN_QUOTED, OPAQUE: j = mark_end(value, j)
				case ' ', '\t', '\n':                 copy[j] = GAP
				}
			}
			split_values[i] = string(copy)
		}
	}
	return split_values
}
