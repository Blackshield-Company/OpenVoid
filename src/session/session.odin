// Append-only JSONL transcript, one file per run, readable only by the owner.
package session

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:time"

import "../provider"
import "../textutil"
import "../userfile"

Session :: struct {
	file:    ^os.File,
	path:    string,
	secrets: []string, // redacted from every record; not owned
	allocator: runtime.Allocator, // of `path`
}

// What `--resume` takes.
id :: proc(s: ^Session) -> string {
	return strings.trim_suffix(s.path[strings.last_index_byte(s.path, '/') + 1:], ".jsonl")
}

@(private)
Start_Record :: struct {
	time:      string,
	type:      string,
	version:   string,
	model:     string,
	workspace: string,
}

@(private)
Message_Record :: struct {
	time:         string,
	type:         string,
	role:         string,
	content:      string,
	typed:        string `json:"typed,omitempty"`,
	automatic:    bool `json:"automatic,omitempty"`,
	tool_calls:   []provider.Tool_Call `json:"tool_calls,omitempty"`,
	tool_call_id: string `json:"tool_call_id,omitempty"`,
	status:       string `json:"status,omitempty"`, // "error" for a failed tool call
}

open :: proc(home: string, secrets: []string, allocator := context.allocator) -> (s: Session, err: os.Error) {
	dir := directory(home)
	if dir_err := userfile.make_folder(dir); dir_err != nil {
		return {}, dir_err
	}

	now := time.now()
	year, month, day := time.date(now)
	hour, minute, second, nanos := time.precise_clock_from_time(now)
	path := fmt.aprintf(
		"%s/%04d%02d%02dT%02d%02d%02d.%09dZ-%d.jsonl",
		dir, year, int(month), day, hour, minute, second, nanos, os.get_pid(),
		allocator = allocator,
	)
	file, open_err := os.open(path, {.Write, .Append, .Create, .Excl}, os.perm(0o600))
	if open_err != nil {
		delete(path, allocator)
		return {}, open_err
	}
	take(file, 0)
	return {file, path, secrets, allocator}, nil
}

// Keeps other processes from going on with the same transcript: /rewind in one
// would drop messages of the other. The lock ends with the file. Waits a
// little, because the last process may be about to end. A file system that has
// no locks is no reason to refuse.
@(private)
take :: proc(file: ^os.File, patience: time.Duration) -> bool {
	start := time.tick_now()
	for {
		if linux.flock(linux.Fd(os.fd(file)), {.EX, .NB}) != .EAGAIN {
			return true
		}
		if time.tick_since(start) >= patience {
			return false
		}
		time.sleep(20 * time.Millisecond)
	}
}

close :: proc(s: ^Session) {
	if s.file != nil {
		os.close(s.file)
	}
	delete(s.path, s.allocator)
	s^ = {}
}

write_start :: proc(s: ^Session, version, model, workspace: string) -> os.Error {
	return write(s, Start_Record {
		time      = timestamp(),
		type      = "start",
		version   = version,
		model     = clean(s, model),
		workspace = clean(s, workspace),
	})
}

write_message :: proc(s: ^Session, message: provider.Message) -> os.Error {
	calls := make([]provider.Tool_Call, len(message.tool_calls), context.temp_allocator)
	for call, i in message.tool_calls {
		calls[i] = {
			id        = clean(s, call.id),
			name      = clean(s, call.name),
			arguments = clean(s, call.arguments),
		}
	}
	write(s, Message_Record {
		time         = timestamp(),
		type         = "message",
		role         = provider.role_name(message.role),
		content      = clean(s, message.content),
		typed        = clean(s, message.typed),
		automatic    = message.automatic,
		tool_calls   = calls,
		tool_call_id = clean(s, message.tool_call_id),
		status       = "error" if message.failed else "",
	}) or_return
	// Records of their own: the first message must stay short, see `summarize`.
	for image in message.images {
		write(s, Image_Record{timestamp(), "image", image.type, image.data, image.width, image.height}) or_return
	}
	return nil
}

// A picture of the message before it.
@(private)
Image_Record :: struct {
	time:   string,
	type:   string,
	media:  string,
	data:   string,
	width:  int,
	height: int,
}

// Records that the pictures of the last `count` messages are gone.
write_no_images :: proc(s: ^Session, count: int) -> os.Error {
	return write(s, Drop_Record{timestamp(), "no_images", count})
}

// Records that the last `count` messages are gone.
write_drop :: proc(s: ^Session, count: int) -> os.Error {
	return write(s, Drop_Record{timestamp(), "drop", count})
}

@(private)
Drop_Record :: struct {
	time:  string,
	type:  string,
	count: int,
}

// Goes on in a new transcript that starts with `messages`. The old one stays
// as it is. On an error nothing changes.
fork :: proc(s: ^Session, home, version, model, workspace: string, messages: []provider.Message) -> os.Error {
	next := open(home, s.secrets, s.allocator) or_return
	err := write_start(&next, version, model, workspace)
	for message in messages {
		if err != nil {
			break
		}
		err = write_message(&next, message)
	}
	if err != nil {
		os.remove(next.path)
		close(&next)
		return err
	}
	close(s)
	s^ = next
	return nil
}

// Records that the conversation was replaced with `summary`, or cleared.
write_restart :: proc(s: ^Session, summary: string) -> os.Error {
	return write(s, Restart_Record{timestamp(), "restart", clean(s, summary)})
}

@(private)
Restart_Record :: struct {
	time:    string,
	type:    string,
	content: string,
}

@(private)
write :: proc(s: ^Session, record: any) -> os.Error {
	if s.file == nil {
		return nil
	}
	data, marshal_err := json.marshal(record, {}, context.temp_allocator)
	if marshal_err != nil {
		return .Invalid_Argument
	}
	// One write per record, so a crash cannot leave a line without its newline.
	line := strings.concatenate({string(data), "\n"}, context.temp_allocator)
	_, err := os.write_string(s.file, line)
	return err
}

// The JSON encoder turns invalid UTF-8 into escapes that are not JSON.
@(private)
clean :: proc(s: ^Session, value: string) -> string {
	redacted := textutil.redact(value, s.secrets, context.temp_allocator)
	return strings.to_valid_utf8(redacted, "\ufffd", context.temp_allocator)
}

@(private)
timestamp :: proc() -> string {
	text, _ := time.time_to_rfc3339(time.now(), 0, true, context.temp_allocator)
	return text
}
