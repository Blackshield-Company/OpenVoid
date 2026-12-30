package tui

import "base:intrinsics"
import "core:fmt"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"

import "../interrupt"

// The real terminal in full-screen mode, and what is on it.
Terminal :: struct {
	rows, columns: int,
	shown:         [dynamic]string, // the rows on the screen; empty: unknown
	active:        bool,
}

// Another screen, no wrapping, pasted text in brackets, buttons and wheel of the
// mouse, and whether someone looks at the terminal.
@(private)
ENTER :: "\x1b[?1049h\x1b[?7l\x1b[?2004h\x1b[?1002h\x1b[?1006h\x1b[?1004h\x1b[2J"
@(private)
LEAVE :: "\x1b[?1004l\x1b[?1006l\x1b[?1002l\x1b[?2004l\x1b[?7h\x1b[0m\x1b[?25h\x1b[?1049l"

// For the signal handler.
@(private)
saved: posix.termios
@(private)
is_active: bool

terminal_enter :: proc(t: ^Terminal) -> bool {
	if posix.tcgetattr(posix.STDIN_FILENO, &saved) != .OK {
		return false
	}
	for signal in ([]posix.Signal{.SIGTERM, .SIGHUP, .SIGABRT, .SIGSEGV, .SIGILL, .SIGTRAP, .SIGBUS, .SIGFPE}) {
		action: posix.sigaction_t
		action.sa_handler = on_fatal_signal
		action.sa_flags = {.RESETHAND}
		posix.sigaction(signal, &action, nil)
	}
	intrinsics.atomic_store(&is_active, true)
	raw := saved
	raw.c_iflag -= {.BRKINT, .ICRNL, .INLCR, .IGNCR, .IXON, .ISTRIP}
	raw.c_lflag -= {.ECHO, .ICANON, .ISIG, .IEXTEN}
	raw.c_cc[.VMIN], raw.c_cc[.VTIME] = 0, 0
	posix.tcsetattr(posix.STDIN_FILENO, .TCSAFLUSH, &raw)
	write_all(ENTER)
	t.active = true
	forget(t)
	return true
}

terminal_leave :: proc(t: ^Terminal) {
	if !t.active {
		return
	}
	restore()
	t.active = false
	forget(t)
	delete(t.shown)
	t.shown = nil
}

@(private)
restore :: proc "contextless" () {
	if intrinsics.atomic_exchange(&is_active, false) {
		write_all(LEAVE)
		posix.tcsetattr(posix.STDIN_FILENO, .TCSAFLUSH, &saved)
	}
}

// Nobody can use a terminal that a dead program left like this.
@(private)
on_fatal_signal :: proc "c" (signal: posix.Signal) {
	restore()
	interrupt.end_groups()
	posix.raise(signal) // RESETHAND: now it has its usual effect
}

// Draws everything again next time.
forget :: proc(t: ^Terminal) {
	for row in t.shown {
		delete(row)
	}
	clear(&t.shown)
}

terminal_size :: proc() -> (rows, columns: int) {
	size: struct {
		rows, columns, width, height: u16,
	}
	if linux.ioctl(linux.Fd(posix.STDOUT_FILENO), linux.TIOCGWINSZ, uintptr(&size)) != 0 || size.rows == 0 || size.columns == 0 {
		return 24, 80
	}
	return int(size.rows), int(size.columns)
}

// Writes the rows that differ from what is on the screen.
draw :: proc(t: ^Terminal, frame: Frame, rows, columns: int) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "\x1b[?2026h\x1b[?25l")
	if t.rows != rows || t.columns != columns || len(t.shown) != rows {
		forget(t)
		t.rows, t.columns = rows, columns
		strings.write_string(&b, "\x1b[0m\x1b[2J")
		for _ in 0 ..< rows {
			append(&t.shown, "")
		}
	}
	for i in 0 ..< rows {
		row := frame.rows[i] if i < len(frame.rows) else ""
		if t.shown[i] == row {
			continue
		}
		fmt.sbprintf(&b, "\x1b[%d;1H%s\x1b[K", i + 1, row)
		delete(t.shown[i])
		t.shown[i] = strings.clone(row)
	}
	fmt.sbprintf(&b, "\x1b[%d;%dH\x1b[?25h\x1b[?2026l", frame.cursor_row + 1, frame.cursor_column + 1)
	write_all(strings.to_string(b))
}

@(private)
write_all :: proc "contextless" (text: string) {
	rest := transmute([]byte)text
	for len(rest) > 0 {
		count, err := linux.write(linux.Fd(posix.STDOUT_FILENO), rest)
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN {
			poll := [1]linux.Poll_Fd{{fd = linux.Fd(posix.STDOUT_FILENO), events = {.OUT}}}
			linux.poll(poll[:], 100)
			continue
		}
		if err != .NONE || count <= 0 {
			return
		}
		rest = rest[count:]
	}
}

// Waits until a key or something on `wake` arrives. `closed`: the terminal is
// gone.
wait_for_input :: proc(d: ^Decoder, wake: linux.Fd, milliseconds: int) -> (typed, closed: bool) {
	poll := [2]linux.Poll_Fd{
		{fd = linux.Fd(posix.STDIN_FILENO), events = {.IN}},
		{fd = wake, events = {.IN}},
	}
	_, err := linux.poll(poll[:], i32(milliseconds))
	if err != .NONE {
		return
	}
	block: [4096]byte
	if .IN in poll[1].revents {
		linux.read(wake, block[:])
	}
	if poll[0].revents != {} {
		count, read_err := linux.read(linux.Fd(posix.STDIN_FILENO), block[:])
		if count > 0 {
			feed(d, block[:count])
			return true, false
		}
		return false, read_err != .EINTR && read_err != .EAGAIN
	}
	return
}

suspend :: proc(t: ^Terminal) {
	terminal_leave(t)
	posix.raise(.SIGTSTP)
	terminal_enter(t)
}
