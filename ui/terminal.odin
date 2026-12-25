package ui

import "core:fmt"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:terminal"

Error :: enum {None, Signal_Handler, Read_Settings, Set_Mode, Poll, Read}
Event :: enum {Idle, Redraw, Quit}

Terminal :: struct {
	saved: posix.termios,
	stop:  bool,
}

@(private="file")
request_stop :: proc "contextless" (data: rawptr) -> bool {
	sync.atomic_store((^bool)(data), true)
	return true
}

// The signal handler borrows term.stop, so keep term at a stable address.
open :: proc(term: ^Terminal) -> (err: Error) {
	if !terminal.set_termination_handler(request_stop, &term.stop) {
		return .Signal_Handler
	}
	defer if err != nil { terminal.set_termination_handler(nil, nil) }

	if posix.tcgetattr(0, &term.saved) != .OK {
		return .Read_Settings
	}
	raw := term.saved
	raw.c_lflag -= {.ICANON, .ECHO, .ISIG}
	raw.c_iflag -= {.IXON}
	raw.c_cc[.VMIN] = 1
	raw.c_cc[.VTIME] = 0
	if posix.tcsetattr(0, .TCSAFLUSH, &raw) != .OK {
		return .Set_Mode
	}
	fmt.print("\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?1006h")
	return nil
}

close :: proc(term: ^Terminal) {
	fmt.print("\x1b[0m\x1b[?1006l\x1b[?1000l\x1b[?25h\x1b[?1049l")
	posix.tcsetattr(0, .TCSAFLUSH, &term.saved)
	terminal.set_termination_handler(nil, nil)
}

size :: proc() -> (width, height: int) {
	w, h, ok := terminal.get_terminal_size()
	if !ok || w <= 0 || h <= 0 {
		return 80, 24
	}
	return w, h
}

poll :: proc(term: ^Terminal, state: ^State, wait_ms: i32) -> (Event, Error) {
	if sync.atomic_load(&term.stop) {
		return .Quit, nil
	}
	fds := [1]linux.Poll_Fd{{fd = 0, events = {.IN}}}
	n, err := linux.poll(fds[:], wait_ms)
	if err == .EINTR { return .Idle, nil }
	if err != nil { return .Quit, .Poll }
	if n == 0 { return .Idle, nil }
	if .IN not_in fds[0].revents { return .Quit, nil }

	input: [512]u8
	count, read_err := linux.read(0, input[:])
	if read_err == .EINTR { return .Idle, nil }
	if read_err != nil { return .Quit, .Read }
	if count == 0 || !handle_input(state, string(input[:count])) {
		return .Quit, nil
	}
	return .Redraw, nil
}
