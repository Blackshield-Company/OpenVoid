// Remembers what the file tools changed, so that the user can take it back.
// Changes made by commands are not known here.
package undo

import "core:os"
import "core:strings"

import "../permissions"
import "../tools"

MAX_BYTES :: 64 * 1024 * 1024 // of remembered content; the oldest is dropped

@(private)
Entry :: struct {
	change: permissions.Change,
	prompt: int,
}

Journal :: struct {
	entries: [dynamic]Entry,
	bytes:   int,
	prompt:  int, // the current one; undo works on whole prompts
}

destroy :: proc(j: ^Journal) {
	for entry in j.entries {
		release(j, entry)
	}
	delete(j.entries)
	j^ = {}
}

begin_prompt :: proc(j: ^Journal) {
	j.prompt += 1
}

// For `Gate.changed`, with the journal as data.
record :: proc(data: rawptr, change: permissions.Change) {
	j := (^Journal)(data)
	entry := Entry{prompt = j.prompt}
	entry.change = {
		path    = strings.clone(change.path),
		existed = change.existed,
		before  = strings.clone(change.before),
		after   = strings.clone(change.after),
	}
	append(&j.entries, entry)
	j.bytes += size(entry)
	for j.bytes > MAX_BYTES && len(j.entries) > 0 {
		prompt := j.entries[0].prompt
		for len(j.entries) > 0 && j.entries[0].prompt == prompt {
			release(j, j.entries[0])
			ordered_remove(&j.entries, 0)
		}
	}
}

Outcome :: struct {
	path:    string,
	problem: string, // "" if the file is as it was before
}

// Takes back the changes of the latest prompt that made any. A file that was
// changed again by someone else is left alone. In the temp allocator.
undo_last :: proc(j: ^Journal) -> []Outcome {
	if len(j.entries) == 0 {
		return nil
	}
	return undo_since(j, j.entries[len(j.entries) - 1].prompt)
}

has_changes_since :: proc(j: ^Journal, prompt: int) -> bool {
	return len(j.entries) > 0 && j.entries[len(j.entries) - 1].prompt >= prompt
}

// The same for this prompt and all later ones.
undo_since :: proc(j: ^Journal, prompt: int) -> []Outcome {
	outcomes := make([dynamic]Outcome, context.temp_allocator)
	for has_changes_since(j, prompt) {
		entry := pop(&j.entries)
		path := strings.clone(entry.change.path, context.temp_allocator)
		known: ^Outcome
		for &outcome in outcomes {
			if outcome.path == path {
				known = &outcome
			}
		}
		if known == nil {
			append(&outcomes, Outcome{path = path})
			known = &outcomes[len(outcomes) - 1]
		}
		if known.problem == "" {
			known.problem = revert(entry.change)
		}
		release(j, entry)
	}
	return outcomes[:]
}

@(private)
revert :: proc(change: permissions.Change) -> (problem: string) {
	// A link here would lead to a file that was never ours.
	info, info_err := os.lstat(change.path, context.temp_allocator)
	if info_err != nil || info.type != .Regular {
		return "is no longer there"
	}
	current, err := os.read_entire_file(change.path, context.temp_allocator)
	if err != nil {
		return "cannot be read"
	}
	if string(current) != change.after {
		return "was changed again since"
	}
	if change.existed {
		return tools.write_atomically(change.path, change.before, true)
	}
	if remove_err := os.remove(change.path); remove_err != nil {
		return "cannot be deleted"
	}
	return ""
}

@(private)
size :: proc(entry: Entry) -> int {
	return len(entry.change.path) + len(entry.change.before) + len(entry.change.after)
}

@(private)
release :: proc(j: ^Journal, entry: Entry) {
	j.bytes -= size(entry)
	delete(entry.change.path)
	delete(entry.change.before)
	delete(entry.change.after)
}
