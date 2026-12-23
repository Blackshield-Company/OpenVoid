package provider

// Upper bound for one event, so a broken server cannot exhaust memory.
MAX_SSE_EVENT :: 8 * 1024 * 1024

// Incremental parser for server-sent events. Bytes may be split anywhere,
// including inside a line ending or a UTF-8 sequence. Only `data` fields are
// kept; chat completion streams use nothing else.
SSE_Parser :: struct {
	line:     [dynamic]byte,
	event:    [dynamic]byte,
	has_data: bool,
	after_cr: bool,
}

// Called once per event. Return false to stop parsing.
SSE_Handler :: #type proc(user: rawptr, data: string) -> bool

sse_init :: proc(p: ^SSE_Parser, allocator := context.allocator) {
	p^ = {
		line  = make([dynamic]byte, allocator),
		event = make([dynamic]byte, allocator),
	}
}

sse_destroy :: proc(p: ^SSE_Parser) {
	delete(p.line)
	delete(p.event)
	p^ = {}
}

// Returns false if the handler stopped or an event was too large.
sse_feed :: proc(p: ^SSE_Parser, chunk: []byte, user: rawptr, handler: SSE_Handler) -> bool {
	for c in chunk {
		// CRLF is one line ending, even across two chunks.
		if c == '\n' && p.after_cr {
			p.after_cr = false
			continue
		}
		p.after_cr = c == '\r'

		if c == '\n' || c == '\r' {
			sse_line(p, user, handler) or_return
			continue
		}
		if len(p.line) + len(p.event) >= MAX_SSE_EVENT {
			return false
		}
		append(&p.line, c)
	}
	return true
}

@(private)
sse_line :: proc(p: ^SSE_Parser, user: rawptr, handler: SSE_Handler) -> bool {
	defer clear(&p.line)
	line := string(p.line[:])

	if line == "" {
		if !p.has_data {
			return true
		}
		p.has_data = false
		defer clear(&p.event)
		return handler(user, string(p.event[:]))
	}

	FIELD :: "data"
	if len(line) < len(FIELD) || line[:len(FIELD)] != FIELD {
		return true
	}
	value := line[len(FIELD):]
	if value != "" {
		if value[0] != ':' {
			return true // another field that starts with "data"
		}
		value = value[1:]
		if value != "" && value[0] == ' ' {
			value = value[1:]
		}
	}
	if p.has_data {
		append(&p.event, '\n')
	}
	append(&p.event, value)
	p.has_data = true
	return true
}
