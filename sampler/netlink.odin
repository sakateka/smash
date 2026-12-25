#+private
package sampler

import "core:mem"
import "core:sys/linux"

NL_CONNECTOR :: 11
NL_GENERIC :: 16
NL_ERROR :: 2
NL_DONE :: 3

@(private="file")
Netlink_Address :: struct {
	family:      linux.Address_Family,
	pad:         u16,
	pid, groups: u32,
}

Header :: struct {
	length:      u32,
	kind, flags: u16,
	seq, pid:    u32,
}
#assert(size_of(Header) == 16)

open_socket :: proc(protocol: int, groups: u32) -> linux.Fd {
	fd, err := linux.socket(.NETLINK, .DGRAM, {.CLOEXEC, .NONBLOCK}, linux.Protocol(protocol))
	if err != nil {
		return INVALID
	}
	addr := Netlink_Address{family = .NETLINK, groups = groups}
	if linux.syscall(linux.SYS_bind, fd, &addr, size_of(addr)) != 0 {
		linux.close(fd)
		return INVALID
	}
	size := i32(1 << 20)
	linux.setsockopt(fd, linux.SOL_SOCKET, .RCVBUF, &size)
	return fd
}

send_kernel :: proc(fd: linux.Fd, msg: []u8) -> bool {
	addr := linux.Sock_Addr_Any{family = .NETLINK}
	n, err := linux.sendto(fd, msg, {}, &addr)
	return err == nil && n == len(msg)
}

recv_kernel :: proc(fd: linux.Fd, buf: []u8) -> ([]u8, linux.Errno) {
	addr: linux.Sock_Addr_Any
	n, err := linux.recvfrom(fd, buf, {.TRUNC}, &addr)
	if err != nil {
		return nil, err
	}
	sender, _ := unpack(mem.ptr_to_bytes(&addr), Netlink_Address)
	if sender.pid != 0 || sender.family != .NETLINK || n > len(buf) {
		return nil, .EBADMSG
	}
	return buf[:n], nil
}

// Netlink attributes are four-byte aligned, even when they contain u64 fields.
unpack :: proc(data: []u8, $T: typeid) -> (v: T, ok: bool) {
	if len(data) < size_of(T) {
		return
	}
	copy(mem.ptr_to_bytes(&v), data[:size_of(T)])
	return v, true
}

aligned :: proc(n: int) -> int {
	return (n + 3) &~ 3
}

next_message :: proc(data: ^[]u8) -> (header: Header, body: []u8, ok: bool) {
	header = unpack(data^, Header) or_return
	n := int(header.length)
	if n < size_of(Header) || n > len(data^) {
		return
	}
	body = data^[size_of(Header):n]
	data^ = data^[min(aligned(n), len(data^)):]
	return header, body, true
}

attribute :: proc(data: []u8, kind: u16) -> []u8 {
	Attr :: struct {length, kind: u16}
	rest := data
	for len(rest) >= size_of(Attr) {
		a, _ := unpack(rest, Attr)
		n := int(a.length)
		if n < size_of(Attr) || n > len(rest) {
			return nil
		}
		if a.kind & 0x3fff == kind {
			return rest[size_of(Attr):n]
		}
		rest = rest[min(aligned(n), len(rest)):]
	}
	return nil
}
