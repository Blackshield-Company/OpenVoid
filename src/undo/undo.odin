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

// A file of which not every change is known any more.
@(private)
Lost :: struct {
	path:   string,
	prompt: int, // the latest one with such a change
}

Journal :: struct {
	entries: [dynamic]Entry,
	lost:    [dynamic]Lost,
	bytes:   int,
	prompt:  int, // the current one; undo works on whole prompts
}

destroy :: proc(j: ^Journal) {
	for entry in j.entries {
		release(j, entry)
	}
	delete(j.entries)
	for each in j.lost {
		delete(each.path)
	}
	delete(j.lost)
	j^ = {}
}

begin_prompt :: proc(j: ^Journal) {
	j.prompt += 1
}

// For `Gate.changed`, with the journal as data.
record :: proc(data: rawptr, change: permissions.Change) {
	j := (^Journal)(data)
	// Many edits of a large file would fill the journal. Between those of one
	// prompt nobody can go back, so the first and the last state are enough.
	#reverse for &earlier in j.entries {
		if earlier.prompt != j.prompt {
			break
		}
		if earlier.change.path == change.path {
			if earlier.change.after != change.before {
				break
			}
			j.bytes += len(change.after) - len(earlier.change.after)
			delete(earlier.change.after)
			earlier.change.after = strings.clone(change.after)
			shrink(j)
			return
		}
	}
	entry := Entry{prompt = j.prompt}
	entry.change = {
		path    = strings.clone(change.path),
		existed = change.existed,
		before  = strings.clone(change.before),
		after   = strings.clone(change.after),
	}
	append(&j.entries, entry)
	j.bytes += size(entry)
	shrink(j)
}

@(private)
shrink :: proc(j: ^Journal) {
	drop: for j.bytes > MAX_BYTES && len(j.entries) > 0 {
		entry := j.entries[0]
		ordered_remove(&j.entries, 0)
		defer release(j, entry)
		for &each in j.lost {
			if each.path == entry.change.path {
				each.prompt = entry.prompt
				continue drop
			}
		}
		append(&j.lost, Lost{strings.clone(entry.change.path), entry.prompt})
	}
}

Outcome :: struct {
	path:    string,
	problem: string, // "" if the file is as it was before
}

// Takes back the changes of the latest prompt that made any. A file that was
// changed again by someone else is left alone. In the temp allocator.
undo_last :: proc(j: ^Journal) -> []Outcome {
	return undo_since(j, latest(j))
}

has_changes_since :: proc(j: ^Journal, prompt: int) -> bool {
	return latest(j) >= max(prompt, 0)
}

// The last prompt that changed something, or -1.
@(private)
latest :: proc(j: ^Journal) -> (prompt: int) {
	prompt = -1
	if len(j.entries) > 0 {
		prompt = j.entries[len(j.entries) - 1].prompt
	}
	for each in j.lost {
		prompt = max(prompt, each.prompt)
	}
	return
}

// The same for this prompt and all later ones.
undo_since :: proc(j: ^Journal, prompt: int) -> []Outcome {
	outcomes := make([dynamic]Outcome, context.temp_allocator)
	// Half of the way back would be a state that the file never should have.
	#reverse for each, i in j.lost {
		if each.prompt >= prompt {
			append(&outcomes, Outcome{strings.clone(each.path, context.temp_allocator), "was changed by too much to remember it all"})
			delete(each.path)
			unordered_remove(&j.lost, i)
		}
	}
	for len(j.entries) > 0 && j.entries[len(j.entries) - 1].prompt >= prompt {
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
