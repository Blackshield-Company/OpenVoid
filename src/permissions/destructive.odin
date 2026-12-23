package permissions

import "core:os"
import "core:strconv"
import "core:strings"

// Explains why a shell command looks clearly destructive, or returns "".
//
// This is a pattern check for accidents and careless models, not a boundary:
// variables, encodings, scripts and aliases all get past it. It errs towards
// asking.
destructive_reason :: proc(command, root, home: string) -> string {
	return scan(command, root, home, 0, false)
}

// The part of it that also holds with full access: commands that wipe the home
// directory or a disk, which nothing brings back.
wipe_reason :: proc(command, root, home: string) -> string {
	return scan(command, root, home, 0, true)
}

@(private = "file")
MAX_DEPTH :: 4 // of commands inside arguments, as in sh -c "sh -c ..."

// One simple command: the words between two separators.
@(private = "file")
Segment :: struct {
	words:        [dynamic]string,
	piped:        bool, // reads the output of another command
	substitution: bool, // contains $(...), `...` or <(...)
}

@(private = "file")
scan :: proc(command, root, home: string, depth: int, only_wipes: bool) -> string {
	if depth > MAX_DEPTH {
		return "it nests commands too deeply to check"
	}
	segments := split(command)
	fetches := false
	directory := root // follows `cd`
	for segment in segments {
		words := command_words(segment)
		if len(words) == 0 {
			continue
		}
		if os.base(words[0]) == "cd" {
			directory = expand(words[1] if len(words) > 1 else "~", directory, home)
			continue
		}
		for word, i in words {
			if strings.has_prefix(word, ">") && (is_disk(strings.trim_left(word, ">|")) || i + 1 < len(words) && is_disk(words[i + 1])) {
				return "it writes directly to a disk"
			}
		}
		for start in 0 ..< len(words) {
			if !may_start_command(words, start) {
				continue
			}
			current := words[start:]
			name := os.base(current[0])
			switch name {
			case "curl", "wget", "fetch", "aria2c", "nc", "ncat", "socat":
				fetches = true
			}
			if reason := check(name, current, directory, root, home, depth, only_wipes); reason != "" {
				return reason
			}
		}
	}
	if !fetches || only_wipes {
		return ""
	}
	for segment in segments {
		words := command_words(segment)
		for start in 0 ..< len(words) {
			if !may_start_command(words, start) {
				continue
			}
			name := os.base(words[start])
			runs_text := is_shell(name) || name == "eval" || name == "source" || name == "."
			if segment.substitution && runs_text || segment.piped && runs_its_input(words[start:]) {
				return "it runs code straight from the network"
			}
		}
	}
	return ""
}

@(private = "file")
check :: proc(name: string, words: []string, directory, root, home: string, depth: int, only_wipes: bool) -> string {
	arguments := words[1:]
	switch name {
	case "sudo", "doas", "pkexec", "su":
		return "" if only_wipes else "it asks for administrator rights"

	case "dd":
		for word in arguments {
			if strings.has_prefix(word, "of=/dev/") && !is_harmless_device(word[len("of="):]) {
				return "it writes directly to a device"
			}
		}

	case "wipefs", "blkdiscard", "shred", "sgdisk", "tee":
		for word in arguments {
			if is_disk(word) {
				return "it writes directly to a disk"
			}
		}

	case "rm":
		recursive, only_operands: bool
		for word in arguments {
			switch {
			case only_operands:
			case word == "--":
				only_operands = true
			case word == "--no-preserve-root":
				return "it deletes the root directory"
			case strings.has_prefix(word, "--r"): // --recursive can be shortened
				recursive = true
			case strings.has_prefix(word, "-") && !strings.has_prefix(word, "--"):
				recursive ||= strings.contains_any(word, "rR")
			}
		}
		if !recursive {
			return ""
		}
		for word in arguments {
			if covers_home(word, directory, home) {
				return "it deletes the root or home directory"
			}
		}

	case "find":
		deletes, covers, options: bool
		for word in arguments {
			options ||= strings.has_prefix(word, "-")
			covers ||= !options && covers_home(word, directory, home)
			deletes ||= word == "-delete" || os.base(word) == "rm"
		}
		if deletes && covers {
			return "it deletes files in the root or home directory"
		}

	case "git":
		if only_wipes {
			return ""
		}
		pushes := false
		for word in arguments {
			switch {
			case word == "push":
				pushes = true
			case !pushes:
			case strings.has_prefix(word, "--force"), word == "--mirror", strings.has_prefix(word, "+"),
			     strings.has_prefix(word, "-") && !strings.has_prefix(word, "--") && strings.contains(word, "f"):
				return "it overwrites history on a git remote"
			}
		}

	case "eval":
		return scan(strings.join(arguments, " ", context.temp_allocator), directory, home, depth + 1, only_wipes)

	case:
		if name == "mkfs" || strings.has_prefix(name, "mkfs.") {
			return "it formats a file system"
		}
		if is_shell(name) {
			for word in arguments {
				if reason := scan(word, directory, home, depth + 1, only_wipes); reason != "" {
					return reason
				}
			}
		}
	}
	return ""
}

// Whether deleting `word` would delete the home directory or one above it.
@(private = "file")
covers_home :: proc(word, directory, home: string) -> bool {
	if word == "" || strings.has_prefix(word, "-") {
		return false
	}
	path := word
	// "dir/*" is everything in dir.
	slash := strings.last_index_byte(path, '/')
	last := path[slash + 1:]
	if strings.contains(last, "*") && strings.trim(last, "*.?![]") == "" {
		path = path[:slash + 1] if slash >= 0 else "."
	}
	target := expand(path, directory, home)
	return target == "/" || home != "" && within(target, home)
}

// Absolute form of a path as the shell would see it, without following links.
@(private = "file")
expand :: proc(word, directory, home: string) -> string {
	path := word
	for prefix in ([]string{"~", "$HOME", "${HOME}"}) {
		if rest := strings.trim_prefix(word, prefix); len(rest) < len(word) && (rest == "" || rest[0] == '/') {
			path = strings.concatenate({home, rest}, context.temp_allocator)
			break
		}
	}
	if !strings.has_prefix(path, "/") {
		path = strings.concatenate({directory, "/", path}, context.temp_allocator)
	}
	cleaned, _ := os.clean_path(path, context.temp_allocator)
	return cleaned
}

@(private = "file")
is_disk :: proc(path: string) -> bool {
	name := strings.trim_prefix(path, "/dev/")
	if len(name) == len(path) {
		return false
	}
	for start in ([]string{"sd", "hd", "vd", "nvme", "mmcblk", "md", "dm-", "mapper/", "disk/"}) {
		if strings.has_prefix(name, start) {
			return true
		}
	}
	return false
}

@(private = "file")
is_harmless_device :: proc(path: string) -> bool {
	switch path {
	case "/dev/null", "/dev/zero", "/dev/full", "/dev/stdout", "/dev/stderr", "/dev/tty":
		return true
	}
	return strings.has_prefix(path, "/dev/fd/") || strings.has_prefix(path, "/dev/shm/")
}

@(private = "file")
is_shell :: proc(name: string) -> bool {
	switch name {
	case "sh", "bash", "dash", "zsh", "ksh", "fish", "ash", "busybox":
		return true
	}
	return false
}

// Whether an interpreter reads its program from standard input: it has no
// script and no program text among its arguments.
@(private = "file")
runs_its_input :: proc(words: []string) -> bool {
	name := os.base(words[0])
	program_options := "c"
	switch {
	case is_shell(name):
	case strings.has_prefix(name, "python"):
		program_options = "cm"
	case name == "perl", name == "ruby", name == "node", name == "php":
		program_options = "er"
	case:
		return false
	}
	for i := 1; i < len(words); i += 1 {
		word := words[i]
		switch {
		case word == "-", word == "-s", word == "/dev/stdin", word == "<", word == ">":
			return true
		case word == "-o", word == "-O":
			i += 1 // has a value
		case strings.has_prefix(word, "--"):
		case strings.has_prefix(word, "-"):
			if strings.contains_any(word, program_options) {
				return false
			}
			if is_shell(name) && strings.contains(word, "s") {
				return true
			}
		case:
			return is_shell(word) // busybox sh
		}
	}
	return true
}

// Whether a command may start at this word: at the first one, and after `env`,
// `xargs` and the like, which run their arguments, at any later one.
@(private = "file")
may_start_command :: proc(words: []string, start: int) -> bool {
	if start == 0 {
		return true
	}
	switch os.base(words[0]) {
	case "sudo", "doas", "pkexec", "env", "nohup", "nice", "ionice", "timeout", "exec", "command", "builtin", "xargs", "stdbuf", "setsid", "busybox":
		return true
	case "find":
		return strings.has_prefix(words[start - 1], "-exec") || strings.has_prefix(words[start - 1], "-ok")
	}
	return false
}

// The words of a command, without leading variables and shell keywords.
@(private = "file")
command_words :: proc(segment: Segment) -> []string {
	words := segment.words[:]
	for word, i in words {
		switch word {
		case "if", "then", "elif", "else", "while", "until", "do", "!", "{", "time":
			continue
		}
		name, equals, _ := strings.partition(word, "=")
		if equals == "" || name == "" || strings.contains_any(name, "/-$ ") {
			return words[i:]
		}
	}
	return nil
}

// What was interrupted by a substitution or a subshell.
@(private = "file")
Frame :: struct {
	segment: Segment,
	word:    strings.Builder,
	in_word: bool,
	quote:   byte,
	closer:  byte,
}

// Splits a command line roughly like a shell. Commands in substitutions become
// segments of their own.
@(private = "file")
split :: proc(s: string) -> []Segment {
	context.allocator = context.temp_allocator
	segments: [dynamic]Segment
	stack: [dynamic]Frame
	f := Frame{word = strings.builder_make()}

	end_word :: proc(f: ^Frame) {
		if f.in_word {
			append(&f.segment.words, strings.clone(strings.to_string(f.word)))
		}
		strings.builder_reset(&f.word)
		f.in_word = false
	}
	end_segment :: proc(f: ^Frame, segments: ^[dynamic]Segment, next_is_piped := false) {
		end_word(f)
		append(segments, f.segment)
		f.segment = {piped = next_is_piped}
	}
	enter :: proc(f: ^Frame, stack: ^[dynamic]Frame, closer: byte) {
		append(stack, f^)
		f^ = {word = strings.builder_make(), closer = closer}
	}

	for i := 0; i < len(s); i += 1 {
		c := s[i]
		next := s[i + 1] if i + 1 < len(s) else 0

		if f.quote == '\'' {
			if c == '\'' {
				f.quote = 0
			} else {
				strings.write_byte(&f.word, c)
			}
			continue
		}
		if c == '\\' {
			if f.quote == '"' && !strings.contains_rune("$`\"\\\n", rune(next)) {
				strings.write_byte(&f.word, c)
				continue
			}
			i += 1
			if next != '\n' && next != 0 {
				strings.write_byte(&f.word, next)
				f.in_word = true
			}
			continue
		}
		if c == f.closer && f.quote == 0 && len(stack) > 0 {
			end_segment(&f, &segments)
			f = pop(&stack)
			continue
		}
		if c == '`' || c == '$' && next == '(' {
			f.segment.substitution = true
			f.in_word = true
			enter(&f, &stack, '`' if c == '`' else ')')
			i += 0 if c == '`' else 1
			continue
		}
		if f.quote == '"' {
			if c == '"' {
				f.quote = 0
			} else {
				strings.write_byte(&f.word, c)
			}
			continue
		}

		switch c {
		case '\'', '"':
			f.quote = c
			f.in_word = true
		case ' ', '\t', '\r':
			end_word(&f)
		case '\n', ';', ')':
			end_segment(&f, &segments)
		case '#':
			if f.in_word {
				strings.write_byte(&f.word, c)
				continue
			}
			for i + 1 < len(s) && s[i + 1] != '\n' {
				i += 1
			}
		case '(':
			end_word(&f)
			enter(&f, &stack, ')')
		case '&':
			if next == '>' || i > 0 && (s[i - 1] == '>' || s[i - 1] == '<') {
				continue // a redirection, not a separator
			}
			end_segment(&f, &segments)
		case '|':
			if i > 0 && s[i - 1] == '>' {
				continue
			}
			end_segment(&f, &segments, next_is_piped = next != '|')
			if next == '|' || next == '&' {
				i += 1
			}
		case '<', '>':
			if _, is_number := strconv.parse_uint(strings.to_string(f.word), 10); is_number {
				strings.builder_reset(&f.word) // 2> is one operator
				f.in_word = false
			}
			end_word(&f)
			if next == '(' {
				f.segment.substitution = true
				enter(&f, &stack, ')')
				i += 1
				continue
			}
			append(&f.segment.words, s[i:i + 1])
		case:
			strings.write_byte(&f.word, c)
			f.in_word = true
		}
	}
	end_segment(&f, &segments)
	for len(stack) > 0 { // unfinished: the shell would refuse it
		f = pop(&stack)
		end_segment(&f, &segments)
	}
	return segments[:]
}
