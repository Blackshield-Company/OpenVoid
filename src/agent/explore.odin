package agent

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:thread"

import "../permissions"
import "../provider"
import "../skills"
import "../textutil"
import "../tools"

HELPER_MAX_TURNS     :: 30
OWN_HELPER_MAX_TURNS :: 60
// So many helpers work at the same time.
MAX_HELPERS :: 4

@(private)
READING_TOOLS := [?]string{"read_file", "list_dir", "grep", "glob"}

// These change nothing either.
@(private)
TALKING_TOOLS := [?]string{"skill", "explore", "web_fetch", "web_search", "todo", "ask_user", "read_command", "remember"}

@(private)
EXPLORE_SPEC :: provider.Tool_Spec {
	name = "explore",
	description = "Gives a question about the workspace to a helper that searches and reads with a context of its own, and returns only its answer. " +
		"Use it for broad questions that need many files. The helper does not know this conversation and cannot change anything. " +
		"Several calls in one reply work at the same time.",
	parameters = `{"type":"object","properties":{"question":{"type":"string","description":"Everything the helper needs to know, and what to report"}},"required":["question"]}`,
}

@(private)
HELPER_NOTE :: "\n\nYou are a helper: you can only search and read. Another agent asked you a question and sees nothing but your last message. " +
	"Answer the question completely and briefly, with file names and line numbers. Say what you could not find."

@(private)
OWN_HELPER_NOTE :: "\n\nYou are a helper named %s. Another agent gave you a task and sees nothing but your last message, so report there " +
	"what you did and found. Your instructions:\n\n%s"

// The helpers that the model can give work to. Must outlive the agent.
Helpers :: struct {
	options: ^Options, // of the main agent
	own:     []skills.Agent,
}

// Offers the tools `explore` and, if there are own agents, `agent`.
helpers :: proc(h: ^Helpers, allocator := context.allocator) -> tools.External {
	specs := make([dynamic]provider.Tool_Spec, allocator)
	append(&specs, EXPLORE_SPEC)
	if len(h.own) > 0 {
		b := strings.builder_make(allocator)
		strings.write_string(&b, "Gives a task to one of these helpers, which works on it with a context of its own and returns only its report. " +
			"It does not know this conversation.\n")
		for own in h.own {
			fmt.sbprintf(&b, "\n- %s: %s", own.name, own.description)
		}
		append(&specs, provider.Tool_Spec {
			name = "agent",
			description = strings.to_string(b),
			parameters = `{"type":"object","properties":{"name":{"type":"string"},"task":{"type":"string","description":"Everything the helper needs to know, and what to report"}},"required":["name","task"]}`,
		})
	}
	return {h, specs[:], call_helper}
}

@(private)
call_helper :: proc(data: rawptr, name, arguments: string, allocator: runtime.Allocator) -> tools.Result {
	job, problem := prepare_helper((^Helpers)(data), name, arguments)
	if problem != "" {
		return {output = strings.clone(problem, allocator), failed = true}
	}
	// A model of its own needs a connection of its own.
	model: provider.Provider
	if job.model != "" && job.options.model.branch != nil {
		ok: bool
		if model, ok = job.options.model.branch(job.options.model.data, job.model); ok {
			job.options.model = model
		}
	}
	defer if model.destroy != nil {
		model.destroy(model.data)
	}
	return run_helper(&job, allocator)
}

@(private)
Helper_Job :: struct {
	options: Options,
	task:    string,
	model:   string,
	gate:    permissions.Gate,
	quiet:   bool, // refuses all side effects and never asks, so it can run beside others
	// For one that runs beside others:
	result:  tools.Result,
	said:    [dynamic]Remark,
	thread:  ^thread.Thread,
}

// What a helper beside others wants to tell the user. Heap.
@(private)
Remark :: struct {
	warning: string, // or, if it is empty:
	usage:   provider.Usage,
	model:   string,
}

// The texts are in the temp allocator.
@(private)
prepare_helper :: proc(h: ^Helpers, name, arguments: string) -> (job: Helper_Job, problem: string) {
	args, _ := textutil.parse_object(arguments, context.temp_allocator)
	job.options = h.options^
	options := &job.options
	key := "question" if name == EXPLORE_SPEC.name else "task"
	job.task, _ = textutil.string_field(args, key)
	if strings.trim_space(job.task) == "" {
		return {}, fmt.tprintf("missing string argument %q", key)
	}

	options.helper = true
	options.session = nil
	options.external = nil
	options.restored = nil
	options.observer.text = proc(_: rawptr, _: provider.Text_Kind, _: string) {}
	if name == EXPLORE_SPEC.name {
		options.helper_tools = READING_TOOLS[:]
		options.max_turns = HELPER_MAX_TURNS
		options.instructions = strings.concatenate({options.instructions, HELPER_NOTE}, context.temp_allocator)
	} else {
		own := find_own(h, args)
		if own == nil {
			return {}, "there is no helper with that name"
		}
		options.helper_tools = OWN_TOOLS[:] if own.every_tool else own.tools
		options.max_turns = OWN_HELPER_MAX_TURNS
		options.instructions = strings.concatenate({options.instructions, fmt.tprintf(OWN_HELPER_NOTE, own.name, own.instructions)}, context.temp_allocator)
		job.model = own.model
	}
	job.quiet = only_reads(options.helper_tools)
	return job, ""
}

@(private)
OWN_TOOLS := [?]string{"read_file", "list_dir", "grep", "glob", "edit_file", "write_file", "run_command", "web_fetch"}

@(private)
find_own :: proc(h: ^Helpers, args: json.Object) -> ^skills.Agent {
	name, _ := textutil.string_field(args, "name")
	for &own in h.own {
		if own.name == name {
			return &own
		}
	}
	return nil
}

@(private)
only_reads :: proc(names: []string) -> bool {
	for name in names {
		if !slice.contains(READING_TOOLS[:], name) {
			return false
		}
	}
	return true
}

@(private)
run_helper :: proc(job: ^Helper_Job, allocator: runtime.Allocator) -> tools.Result {
	if job.quiet {
		// Whatever the helper tries, this gate refuses all side effects.
		job.gate = job.options.gate^
		job.gate.read_only = true
		job.gate.changed = nil
		job.options.gate = &job.gate
	}
	helper: Agent
	if init(&helper, job.options) != nil {
		return {output = strings.clone("out of memory", allocator), failed = true}
	}
	defer destroy(&helper)
	if err := run(&helper, job.task); err.kind != .None {
		return {output = strings.concatenate({"the helper failed: ", err.message}, allocator), failed = true}
	}
	answer := strings.trim_space(helper.history[len(helper.history) - 1].content)
	if answer == "" {
		return {output = strings.clone("the helper gave no answer", allocator), failed = true}
	}
	return {output = strings.clone(answer, allocator)}
}

// How many of the first calls can run at the same time: helpers that only read.
@(private)
count_together :: proc(a: ^Agent, calls: []provider.Tool_Call) -> int {
	if a.model.branch == nil {
		return 1
	}
	count := 0
	for call in calls[:min(len(calls), MAX_HELPERS)] {
		source := external_source(a, call.name)
		if source == nil || source.call != call_helper {
			break
		}
		job, problem := prepare_helper((^Helpers)(source.data), call.name, call.arguments)
		if problem != "" || !job.quiet {
			break
		}
		count += 1
	}
	return max(count, 1)
}

// Runs such calls, each in a thread with a connection of its own. What crosses
// threads is allocated on the heap, whatever the context says.
@(private)
run_together :: proc(a: ^Agent, calls: []provider.Tool_Call, results: []tools.Result) {
	heap := runtime.heap_allocator()
	jobs := make([]Helper_Job, len(calls), context.temp_allocator)
	for call, i in calls {
		jobs[i], _ = prepare_helper((^Helpers)(external_source(a, call.name).data), call.name, call.arguments)
		job := &jobs[i]
		model := job.options.model
		connected: bool
		job.options.model, connected = model.branch(model.data, job.model)
		if !connected {
			job.options.model, connected = model.branch(model.data, "")
		}
		if !connected {
			job.options.model = {}
			job.result = {output = strings.clone("the helper has no connection to the model", heap), failed = true}
			continue
		}
		job.said = make([dynamic]Remark, heap)
		job.options.observer = {
			data    = job,
			usage   = proc(data: rawptr, usage: provider.Usage, model: string) {
				append(&(^Helper_Job)(data).said, Remark{usage = usage, model = strings.clone(model, runtime.heap_allocator())})
			},
			warning = proc(data: rawptr, message: string) {
				append(&(^Helper_Job)(data).said, Remark{warning = strings.clone(message, runtime.heap_allocator())})
			},
		}
		job.thread = thread.create_and_start_with_data(job, proc(data: rawptr) {
			job := (^Helper_Job)(data)
			job.result = run_helper(job, runtime.heap_allocator())
		})
	}
	for &job, i in jobs {
		if job.thread != nil {
			thread.join(job.thread)
			thread.destroy(job.thread)
		}
		for remark in job.said {
			if remark.warning != "" && a.observer.warning != nil {
				a.observer.warning(a.observer.data, remark.warning)
			} else if remark.warning == "" && a.observer.usage != nil {
				a.observer.usage(a.observer.data, remark.usage, remark.model)
			}
			delete(remark.warning, heap)
			delete(remark.model, heap)
		}
		delete(job.said)
		if job.options.model.destroy != nil {
			job.options.model.destroy(job.options.model.data)
		}
		results[i] = {output = strings.clone(job.result.output, context.temp_allocator), failed = job.result.failed}
		delete(job.result.output, heap)
	}
}
