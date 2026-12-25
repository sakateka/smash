#+private
package sampler

import "../model"

import "core:mem"
import "core:sys/linux"

Client :: struct {
	fd:     linux.Fd,
	family: u16,
	seq:    u32,
}

// Stable prefix of struct taskstats from linux/taskstats.h. Newer kernels
// append fields, so only require the bytes through write_bytes.
Task_Stats :: struct {
	prefix:                          [128]u8,
	pid, ppid, btime, pad:           u32,
	etime, utime, stime:             u64,
	minflt, majflt:                  u64,
	coremem, virtmem:                u64,
	hiwater_rss, hiwater_vm:         u64,
	chars_read, chars_written:       u64,
	read_syscalls, write_syscalls:   u64,
	read_bytes, write_bytes:         u64,
}
#assert(offset_of(Task_Stats, coremem) == 184)
#assert(offset_of(Task_Stats, hiwater_rss) == 200)
#assert(offset_of(Task_Stats, read_bytes) == 248)

Accounting :: struct {
	birth:        u32,
	coremem, cpu: u64,
}

// coremem advances in MiB-microseconds of CPU time. A sleeping task has no mean.
mean_rss :: proc(old, now: Accounting) -> Maybe(i64) {
	if old.birth != now.birth || now.cpu <= old.cpu || now.coremem < old.coremem {
		return nil
	}
	bytes := (u128(now.coremem-old.coremem) << 20) / u128(now.cpu-old.cpu)
	return i64(min(bytes, u128(max(i64))))
}

CTRL_ID :: 0x10
CTRL_GETFAMILY :: 3
CTRL_FAMILY_NAME :: 2
CTRL_FAMILY_ID :: 1
TASKSTATS_GET :: 1
ATTR_PID :: 1
TYPE_STATS :: 3
TYPE_AGGR_PID :: 4

@(private="file")
request :: proc(client: ^Client, family: u16, cmd: u8, attr: u16, value: []u8) -> bool {
	Query :: struct {
		header:       Header,
		cmd, version: u8,
		reserved:     u16,
		length, kind: u16,
		payload:      [12]u8,
	}
	assert(len(value) <= 12)
	client.seq += 1
	n := int(offset_of(Query, payload)) + aligned(len(value))
	query := Query{
		header = {length = u32(n), kind = family, flags = 1, seq = client.seq},
		cmd = cmd, version = 1, length = u16(4+len(value)), kind = attr,
	}
	copy(query.payload[:], value)
	return send_kernel(client.fd, mem.ptr_to_bytes(&query)[:n])
}

@(private="file")
request_pid :: proc(client: ^Client, pid: int) -> bool {
	// TASKSTATS_CMD_ATTR_TGID omits the extended accounting fields.
	id := u32(pid)
	return request(client, client.family, TASKSTATS_GET, ATTR_PID, mem.ptr_to_bytes(&id))
}

@(private="file")
receive_reply :: proc(client: ^Client, buf: []u8) -> (data: []u8, ok: bool) {
	fds := [1]linux.Poll_Fd{{fd = client.fd, events = {.IN}}}
	n, err := linux.poll(fds[:], 250)
	if err != nil || n <= 0 {
		return
	}
	data, err = recv_kernel(client.fd, buf)
	return data, err == nil && len(data) > 0
}

decode_stats :: proc(body: []u8) -> (stats: Task_Stats, ok: bool) {
	if len(body) < 4 {
		return
	}
	group := attribute(body[4:], TYPE_AGGR_PID)
	return unpack(attribute(group, TYPE_STATS), Task_Stats)
}

open_client :: proc(client: ^Client) -> (ok: bool) {
	client.fd = open_socket(NL_GENERIC, 0)
	if client.fd == INVALID {
		return false
	}
	defer if !ok {
		linux.close(client.fd)
		client.fd = INVALID
	}
	family_name := "TASKSTATS\x00"
	if !request(client, CTRL_ID, CTRL_GETFAMILY, CTRL_FAMILY_NAME, transmute([]u8)family_name) {
		return false
	}
	buf: [8192]u8
	data := receive_reply(client, buf[:]) or_return
	header, body := next_message(&data) or_return
	if header.kind != CTRL_ID || header.seq != client.seq || len(body) < 4 {
		return false
	}
	client.family = unpack(attribute(body[4:], CTRL_FAMILY_ID), u16) or_return

	// Resolving a family does not imply permission to query a PID.
	if !request_pid(client, int(linux.getpid())) {
		return false
	}
	data = receive_reply(client, buf[:]) or_return
	header, body = next_message(&data) or_return
	if header.kind != client.family || header.seq != client.seq {
		return false
	}
	stats := decode_stats(body) or_return
	return stats.pid == u32(linux.getpid())
}

record_stats :: proc(c: ^Collector, stats: Task_Stats) {
	pid := int(stats.pid)
	now := Accounting{stats.btime, stats.coremem, stats.utime + stats.stime}
	c.current.accounting[pid] = now
	v: model.Bytes
	v[.Peak] = i64(stats.hiwater_rss) * 1024
	v[.Read], v[.Write] = i64(stats.read_bytes), i64(stats.write_bytes)
	if old, ok := c.previous.accounting[pid]; ok {
		v[.Mean] = mean_rss(old, now)
	}
	if stats.hiwater_rss | stats.coremem | stats.read_bytes | stats.write_bytes != 0 {
		c.accounting_seen = true
	}
	emit_process(c, pid, &c.processes[pid], v)
}

sample_taskstats :: proc(c: ^Collector, pids: []int) -> Error {
	client := &c.client
	buf: [65536]u8
	for base := 0; base < len(pids); base += BATCH {
		batch := pids[base:min(base+BATCH, len(pids))]
		first := client.seq + 1
		for pid in batch {
			if !request_pid(client, pid) {
				return .Request_Failed
			}
		}
		// Replies can arrive out of order. An exited PID also consumes one reply.
		seen: [BATCH]bool
		remaining := len(batch)
		for remaining > 0 {
			data, ok := receive_reply(client, buf[:])
			if !ok {
				return .Reply_Timeout
			}
			for header, body in next_message(&data) {
				i := int(header.seq - first)
				if i >= len(batch) || seen[i] {
					continue
				}
				seen[i] = true
				remaining -= 1
				if header.kind == NL_ERROR {
					code, _ := unpack(body, i32)
					if code != -i32(linux.Errno.ESRCH) {
						c.current.snapshot.status.unreadable += 1
					}
					continue
				}
				stats, valid := decode_stats(body)
				if !valid || header.kind != client.family || int(stats.pid) != batch[i] {
					return .Invalid_Reply
				}
				record_stats(c, stats)
			}
		}
	}
	return nil
}
