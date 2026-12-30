package permissions

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

import "../textutil"
import "../userfile"

Effect :: enum {
	None, // no rule says anything
	Allow,
	Ask,
	Deny,
}

// Patterns know one wildcard: * for any text, also with slashes.
Rule :: struct {
	effect:  Effect,
	tool:    string,
	pattern: string, // of the subject, see `judge`; "" for every use of the tool
	exact:   bool,   // `pattern` is the subject itself
	folder:  string, // canonical workspace it is for; "" for all
}

COMMAND_TOOL :: "run_command"

rules_path :: proc(home: string, allocator := context.allocator) -> string {
	return fmt.aprintf("%s/.config/openvoid/permissions.json", home, allocator = allocator)
}

// What the rules say about a use of a tool. The strictest rule wins, whatever
// the order. The subject is the command, the path in the workspace, or the
// arguments of a tool from elsewhere.
judge :: proc(gate: ^Gate, tool, subject: string) -> (effect: Effect) {
	commands: []string
	for rule in gate.rules {
		if rule.effect <= effect || rule.folder != "" && rule.folder != gate.root || !matches(rule.tool, tool) {
			continue
		}
		covered := rule.pattern == "" || rule.exact && rule.pattern == subject || !rule.exact && matches(rule.pattern, subject)
		if tool == COMMAND_TOOL && rule.pattern != "" && !rule.exact {
			if rule.effect == .Allow {
				// "git *" must not allow "git status; rm -r src".
				covered &&= !strings.contains_any(subject, CHAINING)
			} else {
				rest := subject
				for part in strings.split_multi_iterate(&rest, CHAINS[:]) {
					covered ||= matches(rule.pattern, strings.trim_space(part))
				}
				if !covered {
					if commands == nil {
						commands = simple_commands(subject)
					}
					for each in commands {
						covered ||= matches(rule.pattern, each)
					}
				}
			}
		}
		if covered {
			effect = rule.effect
		}
	}
	return
}

@(private)
CHAINING :: ";&|`$()<>{}\n\r"
@(private)
CHAINS := [?]string{";", "&", "|", "`", "$(", "(", ")", "\n"}

@(private)
matches :: proc(pattern, text: string) -> bool {
	pattern, text := pattern, text
	// Where to go on when the text after the last * turns out not to fit.
	star, retry := -1, 0
	at, seen := 0, 0
	for seen < len(text) {
		if at < len(pattern) && pattern[at] == '*' {
			star, retry = at, seen
			at += 1
		} else if at < len(pattern) && pattern[at] == text[seen] {
			at += 1
			seen += 1
		} else if star >= 0 {
			retry += 1
			at, seen = star + 1, retry
		} else {
			return false
		}
	}
	for at < len(pattern) && pattern[at] == '*' {
		at += 1
	}
	return at == len(pattern)
}

// "tool" or "tool:pattern", as in --allow and --deny.
parse_rule :: proc(effect: Effect, text: string) -> Rule {
	tool, _, pattern := strings.partition(text, ":")
	return {effect = effect, tool = tool, pattern = pattern}
}

load_rules :: proc(home: string, allocator := context.allocator) -> (rules: [dynamic]Rule, problem: string) {
	rules = make([dynamic]Rule, allocator)
	name := rules_path(home, context.temp_allocator)
	file, open_err := os.open(name)
	if open_err == .Not_Exist {
		return
	}
	if open_err != nil {
		return rules, fmt.aprintf("cannot read %s: %s", name, os.error_string(open_err), allocator = allocator)
	}
	defer os.close(file)
	info, stat_err := os.fstat(file, context.temp_allocator)
	if stat_err != nil || info.mode & os.perm(0o022) != {} {
		return rules, fmt.aprintf("%s can be changed by other users; check it, then run: chmod 600 %s", name, name, allocator = allocator)
	}
	data, read_err := os.read_entire_file(file, context.temp_allocator)
	object, ok := textutil.parse_object(string(data), context.temp_allocator)
	list, is_list := object["rules"].(json.Array)
	if read_err != nil || !ok || !is_list || len(object) != 1 {
		return rules, fmt.aprintf("%s must be a JSON object with a list \"rules\"", name, allocator = allocator)
	}
	for value, i in list {
		rule, fault := read_rule(value, allocator)
		if fault != "" {
			return rules, fmt.aprintf("%s: rule %d %s", name, i + 1, fault, allocator = allocator)
		}
		append(&rules, rule)
	}
	return
}

@(private)
read_rule :: proc(value: json.Value, allocator: runtime.Allocator) -> (rule: Rule, fault: string) {
	object, is_object := value.(json.Object)
	if !is_object {
		return {}, "is not an object"
	}
	for key, member in object {
		text, is_text := member.(json.String)
		if !is_text || text == "" {
			return {}, fmt.tprintf("needs a text for %q", key)
		}
		switch key {
		case "effect":
			switch text {
			case "allow": rule.effect = .Allow
			case "ask":   rule.effect = .Ask
			case "deny":  rule.effect = .Deny
			case:         return {}, "needs the effect allow, ask or deny"
			}
		case "tool":
			rule.tool = strings.clone(text, allocator)
		case "pattern", "exact":
			if rule.pattern != "" {
				return {}, "can have a pattern or an exact text, not both"
			}
			rule.pattern, rule.exact = strings.clone(text, allocator), key == "exact"
		case "folder":
			rule.folder = strings.clone(text, allocator)
		case:
			return {}, fmt.tprintf("has an unknown member %q", key)
		}
	}
	if rule.effect == .None || rule.tool == "" {
		return {}, "needs an effect and a tool"
	}
	return
}

// Adds a rule to those in use and to the file. It counts for this session
// even if there is a problem with the file.
remember_rule :: proc(gate: ^Gate, rule: Rule) -> (problem: string) {
	rule := rule
	allocator := gate.rules.allocator
	rule.tool, rule.pattern, rule.folder = strings.clone(rule.tool, allocator), strings.clone(rule.pattern, allocator), strings.clone(rule.folder, allocator)
	append(&gate.rules, rule)

	// Read again: another session may have added something.
	saved: [dynamic]Rule
	saved, problem = load_rules(gate.home, context.temp_allocator)
	if problem != "" {
		return
	}
	append(&saved, rule)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "{\n  \"rules\": [")
	for each, i in saved {
		strings.write_string(&b, "\n    {" if i == 0 else ",\n    {")
		NAMES := [Effect]string{.None = "", .Allow = "allow", .Ask = "ask", .Deny = "deny"}
		write_member(&b, "effect", NAMES[each.effect], true)
		write_member(&b, "tool", each.tool)
		write_member(&b, "exact" if each.exact else "pattern", each.pattern)
		write_member(&b, "folder", each.folder)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "\n  ]\n}\n")
	if err := userfile.store(rules_path(gate.home, context.temp_allocator), transmute([]byte)strings.to_string(b)); err != nil {
		return fmt.tprintf("cannot save the rule: %s", os.error_string(err))
	}
	return ""
}

@(private)
write_member :: proc(b: ^strings.Builder, key, value: string, first := false) {
	if value == "" {
		return
	}
	text, _ := json.marshal(value, allocator = context.temp_allocator)
	fmt.sbprintf(b, "%s%q: %s", "" if first else ", ", key, string(text))
}
