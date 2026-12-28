package tools

import "base:intrinsics"
import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

import "../interrupt"
import "../permissions"
import "../provider"
import "../textutil"

MAX_JOBS     :: 8 // running at the same time
MAX_JOB_WAIT :: 120 // seconds

// Commands that run while the model goes on, such as a server. They end with
// OpenVoid. Used by one thread; each job has another one that reads its output.
Jobs :: struct {
	gate: ^permissions.Gate,
	list: [dynamic]^Job,
}

Job :: struct {
	command: string,
	process: os.Process,
	reader:  ^os.File,
	thread:  ^thread.Thread,
	stop:    bool, // atomic
	// Under the mutex:
	mutex:   sync.Mutex,
	fresh:   [dynamic]byte, // output that nobody has read yet
	lost:    int, // bytes dropped from its start
	exited:  bool,
	code:    int,
}

@(private)
JOB_SPECS := [?]provider.Tool_Spec {
	{
		name = "start_command",
		description = "Start a shell command in the background, such as a server or a watcher, and go on at once. The user is asked first. " +
			"Returns a number for read_command and stop_command. For everything that ends by itself, use run_command.",
		parameters = `{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}`,
	},
	{
		name = "read_command",
		description = "Get the output that a background command has written since the last time, and whether it still runs.",
		parameters = `{"type":"object","properties":{"id":{"type":"integer"},"wait":{"type":"integer","description":"Up to so many seconds for new output, default 0"}},"required":["id"]}`,
	},
	{
		name = "stop_command",
		description = "Stop a background command.",
		parameters = `{"type":"object","properties":{"id":{"type":"integer"}},"required":["id"]}`,
	},
}

jobs_external :: proc(jobs: ^Jobs) -> External {
	return {jobs, JOB_SPECS[:], call_job}
}

// Stops all of them.
jobs_destroy :: proc(jobs: ^Jobs) {
	for job in jobs.list {
		intrinsics.atomic_store(&job.stop, true)
	}
	for job in jobs.list {
		reap_job(job)
		delete(job.fresh)
		delete(job.command, runtime.heap_allocator())
		free(job, runtime.heap_allocator())
	}
	delete(jobs.list)
	jobs.list = nil
}

// For the user.
job_line :: proc(job: ^Job) -> string {
	sync.guard(&job.mutex)
	return fmt.tprintf("%s: %s", fmt.tprintf("ended with %d", job.code) if job.exited else "running", job.command)
}

job_stop :: proc(job: ^Job) {
	intrinsics.atomic_store(&job.stop, true)
	reap_job(job)
}

@(private)
reap_job :: proc(job: ^Job) {
	if job.thread != nil {
		thread.join(job.thread)
		thread.destroy(job.thread)
		job.thread = nil
	}
	if job.reader != nil {
		os.close(job.reader)
		job.reader = nil
	}
}

@(private)
call_job :: proc(data: rawptr, name, arguments: string, allocator: runtime.Allocator) -> Result {
	jobs := (^Jobs)(data)
	args, ok := textutil.parse_object(arguments, context.temp_allocator)
	if !ok {
		return failure(allocator, "arguments are not a valid JSON object")
	}
	if name == "start_command" {
		return start_job(jobs, args, allocator)
	}
	number, has_number := count_argument(args, "id", 0)
	if !has_number || number < 1 || number > len(jobs.list) {
		return failure(allocator, "there is no background command with that id")
	}
	job := jobs.list[number - 1]
	if name == "stop_command" {
		job_stop(job)
		return read_job(job, 0, allocator)
	}
	seconds := 0
	if wait, given := args["wait"]; given && (wait.(json.Float) or_else 1) != 0 {
		if seconds, ok = count_argument(args, "wait", 0); !ok {
			return failure(allocator, "wait must be a positive number of seconds")
		}
	}
	return read_job(job, min(seconds, MAX_JOB_WAIT), allocator)
}

@(private)
start_job :: proc(jobs: ^Jobs, args: json.Object, allocator: runtime.Allocator) -> Result {
	command, ok := textutil.string_field(args, "command")
	if !ok {
		return failure(allocator, "missing string argument \"command\"")
	}
	running := 0
	for job in jobs.list {
		sync.lock(&job.mutex)
		exited := job.exited
		sync.unlock(&job.mutex)
		if exited {
			reap_job(job)
		} else {
			running += 1
		}
	}
	if running >= MAX_JOBS {
		return failure(allocator, "%d commands already run in the background; stop one first", running)
	}
	if denied, allowed := approve_command(jobs.gate, command, " in the background", allocator); !allowed {
		return denied
	}
	process, reader, problem := start_shell(jobs.gate.root, command, jobs.gate.isolation, permissions.wrapper(jobs.gate), "")
	if problem != "" {
		return failure(allocator, "%s", problem)
	}
	job := new(Job, runtime.heap_allocator())
	job.command, job.process, job.reader = strings.clone(command, runtime.heap_allocator()), process, reader
	job.fresh = make([dynamic]byte, runtime.heap_allocator())
	previous := context.allocator
	context.allocator = runtime.heap_allocator()
	job.thread = thread.create_and_start_with_data(job, follow_job)
	context.allocator = previous
	if jobs.list == nil {
		jobs.list = make([dynamic]^Job, runtime.heap_allocator())
	}
	append(&jobs.list, job)
	return {output = fmt.aprintf("started, id %d", len(jobs.list), allocator = allocator)}
}

@(private)
read_job :: proc(job: ^Job, seconds: int, allocator: runtime.Allocator) -> Result {
	start := time.tick_now()
	for !interrupt.requested() && time.tick_since(start) < time.Duration(seconds) * time.Second {
		sync.lock(&job.mutex)
		news := len(job.fresh) > 0 || job.exited
		sync.unlock(&job.mutex)
		if news {
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	sync.lock(&job.mutex)
	exited := job.exited
	b := strings.builder_make(allocator)
	if exited {
		fmt.sbprintf(&b, "ended, exit code: %d\n", job.code)
	} else {
		strings.write_string(&b, "still running\n")
	}
	if job.lost > 0 {
		fmt.sbprintf(&b, "[%d bytes left out]\n", job.lost)
	}
	if len(job.fresh) == 0 {
		strings.write_string(&b, "no new output")
	}
	strings.write_bytes(&b, job.fresh[:])
	clear(&job.fresh)
	job.lost = 0
	sync.unlock(&job.mutex)
	if exited {
		reap_job(job)
	}
	return {output = strings.to_string(b)}
}

// The thread of a job.
@(private)
follow_job :: proc(data: rawptr) {
	PAUSE :: 200 // milliseconds
	job := (^Job)(data)
	state: os.Process_State
	open := true
	for !state.exited {
		if intrinsics.atomic_load(&job.stop) {
			kill_running(job.process)
			state, _ = os.process_wait(job.process)
			break
		}
		if open {
			entry := posix.pollfd{fd = posix.FD(os.fd(job.reader)), events = {.IN}}
			if posix.poll(&entry, 1, PAUSE) > 0 {
				open = read_output(job)
			}
		}
		err: os.Error
		state, err = os.process_wait(job.process, 0 if open else PAUSE * time.Millisecond)
		if err != nil && err != .Timeout {
			break
		}
	}
	kill_group(job.process) // what the shell left behind
	drain_start := time.tick_now()
	for time.tick_since(drain_start) < time.Second {
		entry := posix.pollfd{fd = posix.FD(os.fd(job.reader)), events = {.IN}}
		if posix.poll(&entry, 1, 0) <= 0 || !read_output(job) {
			break
		}
	}
	sync.guard(&job.mutex)
	job.exited, job.code = true, state.exit_code
}

// False at the end of the output.
@(private)
read_output :: proc(job: ^Job) -> bool {
	block: [4096]byte
	count, _ := os.read(job.reader, block[:])
	if count <= 0 {
		return false
	}
	sync.guard(&job.mutex)
	append(&job.fresh, ..block[:count])
	if len(job.fresh) > 2 * MAX_OUTPUT_TAIL {
		surplus := len(job.fresh) - MAX_OUTPUT_TAIL
		copy(job.fresh[:], job.fresh[surplus:])
		resize(&job.fresh, MAX_OUTPUT_TAIL)
		job.lost += surplus
	}
	return true
}
