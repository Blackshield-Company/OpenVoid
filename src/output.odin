package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

import "agent"
import "provider"
import "session"

// One line of `stdio` or `--output stream-json`; `--output json` prints only the last,
// the result. Members that say nothing are left out.
Output_Event :: struct {
	type:      string,
	session:   string `json:"session,omitempty"`,
	workspace: string `json:"workspace,omitempty"`,
	model:     string `json:"model,omitempty"`,
	id:        string `json:"id,omitempty"`,
	name:      string `json:"name,omitempty"`,
	arguments: string `json:"arguments,omitempty"`,
	text:      string `json:"text,omitempty"`,
	failed:    bool `json:"failed,omitempty"`,
	mode:      string `json:"mode,omitempty"`,
}

Output_Usage :: struct {
	input:       int,
	cache_read:  int,
	cache_write: int,
	output:      int,
}

Output_Result :: struct {
	type:        string,
	ok:          bool,
	exit_code:   int,
	text:        string,
	error:       string `json:"error,omitempty"`,
	session:     string `json:"session,omitempty"`,
	duration_ms: i64,
	requests:    int,
	usage:       Output_Usage,
}

emit :: proc(event: Output_Event) {
	event := event
	for text in ([]^string{&event.session, &event.workspace, &event.model, &event.id, &event.name, &event.arguments, &event.text}) {
		text^ = strings.to_valid_utf8(text^, "\ufffd", context.temp_allocator)
	}
	print_json(event)
}

@(private = "file")
output_mutex: sync.Mutex

print_json :: proc(value: any) {
	data, err := json.marshal(value, {}, context.temp_allocator)
	if err != nil {
		fmt.eprintln("openvoid: cannot write an event as JSON")
		return
	}
	// `stdio` has two threads that write.
	sync.guard(&output_mutex)
	fmt.println(string(data))
}

emit_usage :: proc(usage: provider.Usage) {
	Usage_Event :: struct {
		type:  string,
		usage: Output_Usage,
	}
	print_json(Usage_Event{"usage", {usage.input, usage.cache_read, usage.cache_write, usage.output}})
}

// `silent`: the last answer belongs to an earlier prompt.
emit_result :: proc(ui: ^UI, a: ^agent.Agent, err: provider.Error, code: int, took: time.Duration, silent := false) {
	result := Output_Result{type = "result", ok = code == 0, exit_code = code, duration_ms = i64(time.duration_milliseconds(took))}
	last := a.history[len(a.history) - 1]
	if code == 0 && !silent && last.role == .Assistant {
		result.text = strings.to_valid_utf8(last.content, "\ufffd", context.temp_allocator)
	}
	result.error = strings.to_valid_utf8(err.message, "\ufffd", context.temp_allocator)
	if a.session != nil {
		result.session = session.id(a.session)
	}
	for each in ui.tally {
		result.requests += each.requests
		result.usage.input += each.usage.input
		result.usage.cache_read += each.usage.cache_read
		result.usage.cache_write += each.usage.cache_write
		result.usage.output += each.usage.output
	}
	print_json(result)
}
