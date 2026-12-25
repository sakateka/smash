#+private
package sampler

import "core:mem"
import "core:sys/linux"

@(private="file")
Connector_Header :: struct {
	idx, val, seq, ack: u32,
	length, flags:      u16,
}
#assert(size_of(Connector_Header) == 20)

@(private="file")
control_connector :: proc(fd: linux.Fd, op: u32) -> bool {
	Request :: struct {header: Header, cn: Connector_Header, op: u32}
	request := Request{
		header = {length = size_of(Request), kind = NL_DONE, seq = 1, pid = u32(linux.getpid())},
		cn     = {idx = 1, val = 1, seq = 1, length = size_of(u32)},
		op     = op,
	}
	return send_kernel(fd, mem.ptr_to_bytes(&request))
}

open_connector :: proc() -> linux.Fd {
	fd := open_socket(NL_CONNECTOR, 1)
	if fd != INVALID && !control_connector(fd, 1) {
		linux.close(fd)
		return INVALID
	}
	return fd
}

close_connector :: proc(fd: linux.Fd) {
	control_connector(fd, 2)
	linux.close(fd)
}

Process_Event :: enum u32 {
	Fork = 1,
	Exec = 2,
	Comm = 0x200,
	Exit = 0x80000000,
}

decode_event :: proc(body: []u8) -> (event: Process_Event, pid: int, ok: bool) {
	cn := unpack(body, Connector_Header) or_return
	if cn.idx != 1 || cn.val != 1 || int(cn.length) > len(body)-size_of(cn) {
		return
	}
	payload := body[size_of(cn):size_of(cn)+int(cn.length)]
	event = unpack(payload, Process_Event) or_return
	// proc_event starts with what, cpu and a 64-bit timestamp. A fork carries
	// the parent pid/tgid pair before the child's pair.
	offset := 16
	#partial switch event {
	case .Fork: offset += 8
	case .Exec, .Exit, .Comm:
	case: return
	}
	if len(payload) < offset+8 {
		return
	}
	pair, _ := unpack(payload[offset:], [2]u32)
	if pair[0] != pair[1] || pair[1] == 0 {
		return
	}
	return event, int(pair[1]), true
}

// On overflow the event stream is incomplete. Ask discover to rescan immediately.
drain_events :: proc(c: ^Collector) -> bool {
	buf: [16384]u8
	for {
		data, err := recv_kernel(c.connector, buf[:])
		#partial switch err {
		case .EAGAIN: return true
		case .EINTR: continue
		case .ENOBUFS: return false
		case .NONE:
		case:
			close_connector(c.connector)
			c.connector = INVALID
			return false
		}
		for len(data) > 0 {
			header, body, valid := next_message(&data)
			if !valid || header.kind == NL_ERROR {
				return false
			}
			event, pid, ok := decode_event(body)
			if !ok {
				continue
			}
			switch event {
			case .Exit:
				untrack(c, pid)
			case .Exec, .Fork:
				// An exec replaces the address space behind smaps_rollup.
				untrack(c, pid)
				track(c, pid)
			case .Comm:
				track(c, pid)
			}
		}
	}
}
