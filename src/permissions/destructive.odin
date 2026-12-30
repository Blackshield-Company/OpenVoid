package permissions

import "core:os"
import "core:strconv"
import "core:strings"

// Explains why a shell command looks clearly destructive, or returns "".
//
// This is a pattern check for accidents and careless models, not a boundary:
// encodings, scripts, and variables from elsewhere get past it. It errs towards
// asking.
destructive_reason :: proc(command, root, home: string) -> string {
	return scan(command, root, home, 0, false, nil)
}

// The part of it that also holds with full access: commands that wipe the home
// directory or a disk, which nothing brings back.
wipe_reason :: proc(command, root, home: string) -> string {
	return scan(command, root, home, 0, true, nil)
}

// The simple commands in a command line, for rules that ask or forbid: each with
// one space between its words and no quotes, also behind `env` and the like and
// inside sh -c "...". A git command is there without its global options too, and
// a program with a path also by its name. In the temp allocator.
simple_commands :: proc(command: string) -> []string {
	found := make([dynamic]string, context.temp_allocator)
	collect_commands(&found, command, 0, nil)
	return found[:]
}

@(private = "file")
collect_commands :: proc(found: ^[dynamic]string, command: string, depth: int, outer: ^Variables) {
	if depth > MAX_DEPTH {
		return
	}
	segments, parents := split(command)
	variables := variables_inside(outer, 0, parents, "")
	for &segment in segments {
		inside := put_values(&variables, &segment, "")
		words := command_words(segment)
		for start in 0 ..< len(words) {
			if !may_start_command(words, start) {
				continue
			}
			if start > 0 && len(words) > MAX_WRAPPED { // `scan` asks about these
				return
			}
			if !collect_command(found, words[start:], depth, &inside) {
				return
			}
		}
	}
}

// False if there are too many.
@(private = "file")
collect_command :: proc(found: ^[dynamic]string, words: []string, depth: int, inside: ^Variables) -> bool {
	MAX_COMMANDS :: 2000 // a real command line has a handful
	if len(found) >= MAX_COMMANDS || depth > MAX_DEPTH {
		return false
	}
	current := plain_words(words)
	name := os.base(current[0])
	append(found, strings.join(current, " ", context.temp_allocator))
	if name != current[0] {
		append(found, strings.join({name, strings.join(current[1:], " ", context.temp_allocator)}, " ", context.temp_allocator))
	}
	if name == "git" {
		if rest := git_command(current[1:]); len(rest) < len(current) - 1 {
			append(found, strings.join({name, strings.join(rest, " ", context.temp_allocator)}, " ", context.temp_allocator))
		}
		for aliased in git_aliased(inside, words[1:]) {
			collect_command(found, aliased, depth + 1, inside) or_return
		}
	}
	if is_shell(name) || takes_command_text(name) || name == "eval" {
		for word in current[1:] {
			if strings.contains(word, " ") {
				collect_commands(found, word, depth + 1, inside)
			}
		}
		if name == "eval" {
			collect_commands(found, strings.join(current[1:], " ", context.temp_allocator), depth + 1, inside)
		}
	}
	return true
}

// Without the options before the name of the git command.
@(private)
git_command :: proc(arguments: []string) -> []string {
	for i := 0; i < len(arguments); i += 1 {
		switch arguments[i] {
		case "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env", "--super-prefix", "--attr-source":
			i += 1 // has a value
		case:
			if !strings.has_prefix(arguments[i], "-") {
				return arguments[i:]
			}
		}
	}
	return nil
}

@(private = "file")
MAX_DEPTH :: 4 // of commands inside arguments, as in sh -c "sh -c ..."

// Words after `env` and the like. Each may be a command, so the work grows with
// the square of their number.
@(private = "file")
MAX_WRAPPED :: 500

// One simple command: the words between two separators.
@(private)
Segment :: struct {
	words:        [dynamic]string,
	piped:        bool, // reads the output of another command
	maybe:        bool, // depends on the one before, as after && and ||
	substitution: bool, // contains $(...), `...` or <(...)
	shell:        int, // which one runs it, see `split`
	inner:        [dynamic]int, // the shells of its substitutions
}

@(private = "file")
scan :: proc(command, root, home: string, depth: int, only_wipes: bool, outer: ^Variables) -> string {
	if depth > MAX_DEPTH {
		return "it nests commands too deeply to check"
	}
	segments, parents := split(command)
	variables := variables_inside(outer, 0, parents, home)
	fetches := false
	directories := make([]string, len(parents), context.temp_allocator) // of each shell; they follow `cd`
	directories[0] = root
	pushed := make([][dynamic]string, len(parents), context.temp_allocator) // by `pushd`
	for &each in pushed {
		each.allocator = context.temp_allocator
	}
	fetching := make([]bool, len(parents), context.temp_allocator) // the shells that use the network
	for &segment in segments {
		directory := directory_of(segment.shell, parents, directories)
		inside := put_values(&variables, &segment, directory)
		if variables.too_long {
			return "it is too long to check"
		}
		words := command_words(segment)
		command_name := os.base(words[0]) if len(words) > 0 else ""
		if command_name == "popd" {
			if len(pushed[segment.shell]) > 0 {
				directories[segment.shell] = pop(&pushed[segment.shell])
			}
			continue
		}
		if command_name == "cd" || command_name == "pushd" {
			if command_name == "pushd" {
				append(&pushed[segment.shell], directory)
			}
			target := "~"
			for word in words[1:] {
				if word == ">" || word == "<" {
					break
				}
				if len(word) < 2 || word[0] != '-' {
					target = word
					break
				}
			}
			directories[segment.shell] = expand(cd_target(target), directory, home)
			continue
		}
		for word, i in segment.words {
			if strings.has_prefix(word, ">") && (is_disk(strings.trim_left(word, ">|")) || i + 1 < len(segment.words) && is_disk(segment.words[i + 1])) {
				return "it writes directly to a disk"
			}
		}
		if len(words) > MAX_WRAPPED && may_start_command(words, 1) {
			return "it is too long to check"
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
				fetching[segment.shell] = true
			}
			if reason := check(name, current, directory, home, depth, only_wipes, &inside); reason != "" {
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
			from_network := false
			if is_interpreter(name) && has_program_from_substitution(words[start:]) {
				for uses, shell in fetching {
					from_network ||= uses && is_inside(shell, segment.inner[:], parents)
				}
			}
			if from_network || segment.substitution && runs_text || segment.piped && runs_its_input(words[start:]) {
				return "it runs code straight from the network"
			}
		}
	}
	return ""
}

// A subshell starts where its parent is and does not move it.
@(private = "file")
directory_of :: proc(shell: int, parents: []int, directories: []string) -> string {
	at := shell
	for directories[at] == "" { // the first one has a directory
		at = parents[at]
	}
	directory := directories[at]
	for each := shell; each != at; each = parents[each] {
		directories[each] = directory
	}
	return directory
}

// Whether a shell is one of these, or was started in one.
@(private = "file")
is_inside :: proc(shell: int, outer: []int, parents: []int) -> bool {
	for at := shell; at > 0; at = parents[at] {
		for each in outer {
			if at == each {
				return true
			}
		}
	}
	return false
}

@(private = "file")
is_interpreter :: proc(name: string) -> bool {
	return strings.has_prefix(name, "python") || name == "perl" || name == "ruby" || name == "node" || name == "php"
}

// As in python3 -c "$(curl ...)", where nothing else is in the argument.
@(private = "file")
has_program_from_substitution :: proc(words: []string) -> bool {
	for i in 1 ..< len(words) - 1 {
		if words[i + 1] == "" && (words[i] == "-c" || words[i] == "-e" || words[i] == "-r") {
			return true
		}
	}
	return false
}

@(private = "file")
check :: proc(name: string, words: []string, directory, home: string, depth: int, only_wipes: bool, inside: ^Variables) -> string {
	if depth > MAX_DEPTH {
		return "it nests commands too deeply to check"
	}
	arguments := words[1:]
	switch name {
	case "sudo", "sudoedit", "doas", "pkexec", "su", "run0", "runuser":
		return "" if only_wipes else "it asks for administrator rights"

	case "dd":
		for word in arguments {
			if strings.has_prefix(word, "of=/dev/") && !is_harmless_device(word[len("of="):]) {
				return "it writes directly to a device"
			}
			if strings.has_prefix(word, "of=") && is_anything(word[len("of="):]) && !only_wipes {
				return "it writes to a place that the check does not know"
			}
		}

	case "wipefs", "blkdiscard", "shred", "sgdisk", "sfdisk", "fdisk", "parted", "mkswap", "tee", "cp", "truncate":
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
		if covers := covers_home(arguments, directory, home, only_wipes); covers != .No {
			return "it deletes the root or home directory" if covers == .Yes else UNKNOWN_FOLDER
		}

	case "chmod", "chown", "chgrp":
		if only_wipes {
			return ""
		}
		recursive := false
		for word in arguments {
			recursive ||= word == "--recursive" || strings.has_prefix(word, "-") && !strings.has_prefix(word, "--") && strings.contains(word, "R")
		}
		if !recursive {
			return ""
		}
		if covers := covers_home(arguments, directory, home, only_wipes); covers != .No {
			return "it changes who may use everything in the root or home directory" if covers == .Yes else UNKNOWN_FOLDER
		}

	case "find":
		deletes, options: bool
		folders := make([dynamic]string, context.temp_allocator)
		for word in arguments {
			if !options && (word == "-L" || word == "-H" || word == "-P") {
				continue // before the folders
			}
			options ||= strings.has_prefix(word, "-")
			if !options {
				append(&folders, word)
			}
			deletes ||= word == "-delete" || os.base(word) == "rm"
		}
		if !deletes {
			return ""
		}
		if covers := covers_home(folders[:], directory, home, only_wipes); covers != .No {
			return "it deletes files in the root or home directory" if covers == .Yes else UNKNOWN_FOLDER
		}

	case "git":
		for aliased in git_aliased(inside, arguments) {
			if reason := check(aliased[0], aliased, directory, home, depth + 1, only_wipes, inside); reason != "" {
				return reason
			}
		}
		for word, i in arguments {
			// A new alias, even if nothing uses it yet.
			if i > 0 && strings.has_prefix(arguments[i - 1], "alias.") && strings.has_prefix(word, "!") {
				return scan(plain(word[1:]), directory, home, depth + 1, only_wipes, inside)
			}
		}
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
			case word == "--delete", word == "-d", word == "--prune", len(word) > 1 && word[0] == ':':
				return "it deletes branches or tags on a git remote"
			}
		}

	case "eval":
		return scan(strings.join(plain_words(arguments), " ", context.temp_allocator), directory, home, depth + 1, only_wipes, inside)

	case "alias":
		for word in arguments {
			_, _, value := strings.partition(word, "=")
			if reason := scan(plain(value), directory, home, depth + 1, only_wipes, inside); reason != "" {
				return reason
			}
		}

	case:
		if name == "mkfs" || strings.has_prefix(name, "mkfs.") {
			return "it formats a file system"
		}
		if is_shell(name) || takes_command_text(name) {
			for word in arguments {
				if reason := scan(plain(word), directory, home, depth + 1, only_wipes, inside); reason != "" {
					return reason
				}
			}
		}
	}
	return ""
}

@(private = "file")
UNKNOWN_FOLDER :: "it works on a folder named by a variable, and if that is empty, on the root or home directory"

@(private = "file")
Coverage :: enum {
	No,
	If_Empty, // a variable that this command line does not set
	Yes,
}

// Whether one of the paths is the home directory or one above it.
@(private = "file")
covers_home :: proc(paths: []string, directory, home: string, only_sure: bool) -> (result: Coverage) {
	for path in paths {
		if path_covers_home(fill(path, false), fill(directory, false), home) {
			return .Yes
		}
		if (may_be_empty(path) || may_be_empty(directory)) && path_covers_home(fill(path, true), fill(directory, true), home) && !only_sure {
			result = .If_Empty
		}
	}
	return
}

@(private = "file")
path_covers_home :: proc(word, directory, home: string) -> bool {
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
	cleaned, _ := os.clean_path(without_slashes_in_marks(path), context.temp_allocator)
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

// Other programs with a command line among their arguments, as in env -S "make x".
@(private = "file")
takes_command_text :: proc(name: string) -> bool {
	switch name {
	case "env", "watch", "script", "flock", "trap", "parallel":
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
	case "sudo", "doas", "pkexec", "env", "nohup", "nice", "ionice", "timeout", "exec", "command", "builtin", "xargs", "stdbuf", "setsid", "busybox",
	     "time", "coproc", "parallel", "watch", "flock", "strace", "ltrace", "taskset", "chrt", "unshare", "nsenter", "chroot", "setpriv", "systemd-run",
	     "fakeroot", "unbuffer", "xvfb-run", "dbus-run-session":
		return true
	case "find":
		return strings.has_prefix(words[start - 1], "-exec") || strings.has_prefix(words[start - 1], "-ok")
	}
	return false
}

// The words of a command, without leading variables, redirections, shell
// keywords and the name of a function that begins there.
@(private)
command_words :: proc(segment: Segment) -> []string {
	words := segment.words[:]
	for i := 0; i < len(words); i += 1 {
		word := words[i]
		if i + 1 < len(words) && words[i + 1] == "{" {
			continue
		}
		switch word {
		case "if", "then", "elif", "else", "while", "until", "do", "!", "{", "function":
			continue
		case "time":
			if i + 1 < len(words) && words[i + 1] == "-p" {
				i += 1
			}
			continue
		case "<", ">":
			for i + 1 < len(words) && (words[i + 1] == "<" || words[i + 1] == ">") {
				i += 1
			}
			i += 1 // the file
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
	escapes: bool, // the quote is $'...'
	closer:  byte,
	shell:   int,
	fed:     bool, // all of it reads the output of another command
}

// A <<WORD whose text begins after the line.
@(private = "file")
Heredoc :: struct {
	word: string,
	tabs: bool, // <<-: tabs before the text do not count
}

// Splits a command line roughly like a shell. Commands in substitutions become
// segments of their own. Subshells have numbers; `parents` says in which one
// each began, and 0 is the shell itself. Variables and substitutions leave the marks
// that `put_values` replaces.
@(private)
split :: proc(s: string) -> (result: []Segment, parents: []int) {
	context.allocator = context.temp_allocator
	segments: [dynamic]Segment
	shells: [dynamic]int
	append(&shells, 0)
	heredocs: [dynamic]Heredoc
	stack: [dynamic]Frame
	f := Frame{word = strings.builder_make()}

	end_word :: proc(f: ^Frame) {
		if f.in_word {
			append(&f.segment.words, strings.clone(strings.to_string(f.word)))
		}
		strings.builder_reset(&f.word)
		f.in_word = false
	}
	end_segment :: proc(f: ^Frame, segments: ^[dynamic]Segment, next_is_piped := false, maybe := false) {
		end_word(f)
		append(segments, f.segment)
		f.segment = {piped = next_is_piped || f.fed, maybe = maybe, shell = f.shell}
	}
	enter :: proc(f: ^Frame, stack: ^[dynamic]Frame, shells: ^[dynamic]int, closer: byte, fed := false) {
		append(stack, f^)
		append(shells, f.shell)
		shell := len(shells) - 1
		f^ = {word = strings.builder_make(), closer = closer, shell = shell, fed = fed, segment = {piped = fed, shell = shell}}
	}

	for i := 0; i < len(s); i += 1 {
		c := s[i]
		next := s[i + 1] if i + 1 < len(s) else 0

		if f.quote == '\'' {
			if c == '\'' {
				f.quote, f.escapes = 0, false
			} else if c == '\\' && f.escapes && next != 0 {
				i += write_escape(&f.word, s[i + 1:])
			} else {
				write_literal(&f.word, c)
			}
			continue
		}
		if c == '\\' {
			if f.quote == '"' && !strings.contains_rune("$`\"\\\n", rune(next)) {
				write_literal(&f.word, c)
				continue
			}
			i += 1
			if next != '\n' && next != 0 {
				write_literal(&f.word, next)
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
			strings.write_byte(&f.word, SUBSTITUTION)
			append(&f.segment.inner, len(shells))
			enter(&f, &stack, &shells, '`' if c == '`' else ')')
			i += 0 if c == '`' else 1
			continue
		}
		if c == '$' {
			if next == '\'' && f.quote == 0 {
				f.quote, f.escapes, f.in_word = '\'', true, true
				i += 1
				continue
			}
			if name := variable_at(s[i + 1:]); name != "" {
				strings.write_byte(&f.word, QUOTED if f.quote == '"' else UNQUOTED)
				strings.write_string(&f.word, name)
				strings.write_byte(&f.word, END)
				f.in_word = true
				i += len(name)
				continue
			}
			if next == '"' && f.quote == 0 {
				continue // a text to translate
			}
		}
		if f.quote == '"' {
			if c == '"' {
				f.quote = 0
			} else {
				write_literal(&f.word, c)
			}
			continue
		}

		switch c {
		case '\'', '"':
			f.quote = c
			f.in_word = true
		case ' ', '\t', '\r':
			end_word(&f)
		case '\n':
			end_segment(&f, &segments)
			// Texts for commands come here. A quote in one is only a quote there, but
			// what looks like a command may be one, as in bash <<EOF.
			for each in heredocs {
				text, length := heredoc_text(s[i + 1:], each)
				i += length
				inner, inner_parents := split(text)
				offset := len(shells)
				for parent, number in inner_parents {
					append(&shells, f.shell if number == 0 else parent + offset)
				}
				for segment in inner {
					append(&segments, segment)
					segments[len(segments) - 1].shell += offset
					for &each in segments[len(segments) - 1].inner {
						each += offset
					}
				}
			}
			clear(&heredocs)
		case ';', ')':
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
			if strings.has_suffix(strings.to_string(f.word), "=") {
				strings.write_byte(&f.word, SUBSTITUTION) // the elements of an array
			}
			end_word(&f)
			enter(&f, &stack, &shells, ')', fed = f.segment.piped && len(f.segment.words) == 0)
		case '&':
			if next == '>' || i > 0 && (s[i - 1] == '>' || s[i - 1] == '<') {
				continue // a redirection, not a separator
			}
			end_segment(&f, &segments, maybe = next == '&' || i > 0 && s[i - 1] == '&')
		case '|':
			if i > 0 && s[i - 1] == '>' {
				continue
			}
			end_segment(&f, &segments, next_is_piped = next != '|', maybe = next == '|')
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
				enter(&f, &stack, &shells, ')')
				i += 1
				continue
			}
			append(&f.segment.words, s[i:i + 1])
			if c == '<' && next == '<' {
				append(&f.segment.words, "<")
				i += 1
				if i + 1 < len(s) && s[i + 1] == '<' {
					i += 1 // <<< has its text right there
				} else if heredoc, length := heredoc_word(s[i + 1:]); heredoc.word != "" {
					for letter in transmute([]byte)heredoc.word {
						write_literal(&f.word, letter)
					}
					f.in_word = true
					end_word(&f)
					append(&heredocs, heredoc)
					i += length
				}
			}
		case:
			write_literal(&f.word, c)
			f.in_word = true
		}
	}
	end_segment(&f, &segments)
	for len(stack) > 0 { // unfinished: the shell would refuse it
		f = pop(&stack)
		end_segment(&f, &segments)
	}
	return segments[:], shells[:]
}

// Control characters mean something in words, see variables.odin.
@(private = "file")
write_literal :: proc(b: ^strings.Builder, c: byte) {
	strings.write_byte(b, '?' if c > 0 && c < 9 else c)
}

// What the text after a "$" names, such as "X" or "{X:-y}"; "" if nothing.
@(private = "file")
variable_at :: proc(s: string) -> string {
	if s == "" {
		return ""
	}
	switch s[0] {
	case '0' ..= '9', '@', '*', '#', '?', '$', '!', '-':
		return s[:1]
	case '{':
		depth := 0
		for i in 0 ..< min(len(s), 1000) {
			switch s[i] {
			case '{':          depth += 1
			case '`', 1 ..= 8: return "" // the command is looked at as such
			case '(':
				if s[i - 1] == '$' {
					return ""
				}
			case '}':
				depth -= 1
				if depth == 0 {
					return s[:i + 1] if i > 1 else ""
				}
			}
		}
		return ""
	}
	return s[:name_length(s)]
}

// Writes what an escape in $'...' stands for, and returns its length without the
// backslash.
@(private = "file")
write_escape :: proc(b: ^strings.Builder, s: string) -> int {
	digits :: proc(s: string, base, most: int) -> (value, count: int) {
		for count < min(len(s), most) {
			digit, ok := strconv.parse_int(s[count:count + 1], base)
			if !ok {
				break
			}
			value = value * base + digit
			count += 1
		}
		return
	}
	switch s[0] {
	case 'n':      strings.write_byte(b, '\n')
	case 't':      strings.write_byte(b, '\t')
	case 'r':      strings.write_byte(b, '\r')
	case 'v', 'f': strings.write_byte(b, ' ')
	case 'a', 'b', 'e', 'E':
		strings.write_byte(b, '?')
	case 'c':
		strings.write_byte(b, '?')
		return min(2, len(s))
	case '0' ..= '7':
		value, count := digits(s, 8, 3)
		write_literal(b, byte(value))
		return count
	case 'x', 'u', 'U':
		value, count := digits(s[1:], 16, 2 if s[0] == 'x' else 4 if s[0] == 'u' else 8)
		if count == 0 {
			strings.write_byte(b, '\\')
			strings.write_byte(b, s[0])
		} else if s[0] == 'x' || value < 0x80 {
			write_literal(b, byte(value))
		} else {
			strings.write_rune(b, rune(value) if value <= 0x10ffff else '?')
		}
		return 1 + count
	case:
		write_literal(b, s[0])
	}
	return 1
}

// The word after "<<", which ends the text later.
@(private = "file")
heredoc_word :: proc(s: string) -> (heredoc: Heredoc, length: int) {
	i := 0
	if strings.has_prefix(s, "-") {
		heredoc.tabs = true
		i = 1
	}
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	word := strings.builder_make()
	quote: byte
	for ; i < len(s); i += 1 {
		c := s[i]
		switch {
		case c == '\n', quote == 0 && strings.contains_rune(" \t\r;&|<>()", rune(c)):
			heredoc.word = strings.to_string(word)
			return heredoc, i
		case quote != 0 && c == quote:             quote = 0
		case quote == 0 && (c == '\'' || c == '"'): quote = c
		case quote == 0 && c == '\\':
		case:                                      strings.write_byte(&word, c)
		}
	}
	return {}, 0 // no text follows
}

// The text up to the line with the word, and the length with that line. Without
// such a line it was something else, as in $((1 << n)).
@(private = "file")
heredoc_text :: proc(s: string, heredoc: Heredoc) -> (text: string, length: int) {
	for start := 0; start < len(s); {
		end := strings.index_byte(s[start:], '\n')
		end = len(s) if end < 0 else start + end
		line := s[start:end]
		if (strings.trim_left(line, "\t") if heredoc.tabs else line) == heredoc.word {
			return s[:start], min(end + 1, len(s))
		}
		start = end + 1
	}
	return "", 0
}
