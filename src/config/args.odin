package config

import "core:fmt"
import "core:strings"

Command :: enum {
	Repl,
	Run,
	Help,
	Version,
}

Args :: struct {
	command:    Command,
	prompt:     string,
	flags:      Overrides,
	assume_yes: bool,
}

// Parses arguments, without the program name. `problem` is empty on success.
parse_args :: proc(argv: []string, allocator := context.allocator) -> (args: Args, problem: string) {
	have_prompt, only_positional: bool

	for i := 0; i < len(argv); i += 1 {
		arg := argv[i]

		if only_positional || !strings.has_prefix(arg, "-") || arg == "-" {
			switch {
			case args.command == .Repl && arg == "run" && !only_positional:
				args.command = .Run
			case args.command == .Run && !have_prompt:
				args.prompt = arg
				have_prompt = true
			case args.command == .Run:
				return {}, "run takes a single prompt; put it in quotes"
			case:
				return {}, fmt.aprintf("unknown command %q", arg, allocator = allocator)
			}
			continue
		}

		name, _, inline_value := strings.partition(arg, "=")
		has_inline := strings.contains(arg, "=")

		switch name {
		case "--model", "--base-url":
			value := inline_value
			if !has_inline {
				i += 1
				if i < len(argv) {
					value = argv[i]
				}
			}
			if value == "" {
				return {}, fmt.aprintf("%s needs a value", name, allocator = allocator)
			}
			if name == "--model" {
				args.flags.model = value
			} else {
				args.flags.base_url = value
			}
			continue
		}

		switch arg {
		case "--":
			only_positional = true
		case "--help", "-h":
			return {command = .Help}, ""
		case "--version":
			return {command = .Version}, ""
		case "--yes", "-y":
			args.assume_yes = true
		case:
			return {}, fmt.aprintf("unknown option %q", arg, allocator = allocator)
		}
	}

	if args.command == .Run && strings.trim_space(args.prompt) == "" {
		return {}, "run needs a prompt"
	}
	return
}
