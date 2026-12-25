#+private
package sampler

import "core:sys/linux"
import "core:sys/linux/uring"

Reader :: struct {
	ring:            uring.Ring,
	enabled, native: bool,
}

Target :: struct {
	fd:   linux.Fd,
	buf:  []u8,
	text: string,
	err:  linux.Errno,
}

BATCH :: 64

init_reader :: proc(r: ^Reader) {
	params: linux.IO_Uring_Params
	if uring.init(&r.ring, &params, 256) != nil {
		return
	}
	r.enabled = true
	// linux/io_uring.h, struct io_uring_probe and io_uring_probe_op.
	Op :: struct {opcode, pad: u8, flags: u16, reserved: u32}
	probe: struct {last, count: u8, pad: [14]u8, ops: [64]Op}
	if linux.io_uring_register(r.ring.fd, .REGISTER_PROBE, &probe, len(probe.ops)) == nil {
		for op in probe.ops[:probe.count] {
			if op.opcode == u8(linux.IO_Uring_OP.READ) && op.flags & 1 != 0 {
				r.native = true
			}
		}
	}
}

@(private="file")
ring_read :: proc(r: ^Reader, targets: []Target) -> bool {
	ring := &r.ring
	vecs: [2*BATCH]linux.IO_Vec
	for t, i in targets {
		ok: bool
		if r.native {
			_, ok = uring.read(ring, u64(i), t.fd, t.buf, 0)
		} else {
			vecs[i] = {raw_data(t.buf), uint(len(t.buf))}
			_, ok = uring.readv(ring, u64(i), t.fd, vecs[i:i+1], 0)
		}
		if !ok {
			return false
		}
	}

	// The basic enter call also works on kernels without IORING_ENTER_EXT_ARG.
	pending := uring.flush_sq(ring)
	for pending > 0 {
		n, err := linux.io_uring_enter(ring.fd, pending, 0, {}, nil)
		if err == .EINTR {
			continue
		}
		if err != nil || n == 0 {
			return false
		}
		pending -= u32(n)
	}
	completions: [2*BATCH]linux.IO_Uring_CQE
	done := 0
	for done < len(targets) {
		n, err := uring.copy_cqes(ring, completions[:], 1)
		if err == .EINTR {
			continue
		}
		if err != nil || n == 0 {
			return false
		}
		for result in completions[:n] {
			t := &targets[result.user_data]
			if result.res >= 0 {
				t.text = string(t.buf[:result.res])
			} else {
				t.err = linux.Errno(-result.res)
			}
		}
		done += int(n)
	}
	for t in targets {
		if t.err == .EINVAL || t.err == .EOPNOTSUPP || t.err == .EPERM || t.err == .EINTR {
			return false
		}
	}
	return true
}

read_batch :: proc(r: ^Reader, targets: []Target) {
	if r.enabled {
		if ring_read(r, targets) {
			return
		}
		uring.destroy(&r.ring)
		r.enabled = false
	}
	for &t in targets {
		t.text, t.err = read_at_zero(t.fd, t.buf)
	}
}

sample_procfs :: proc(c: ^Collector, pids: []int) {
	width := 1 if c.current.snapshot.threads else 2
	rollups: [BATCH][4096]u8
	stats: [BATCH][1024]u8
	targets: [2*BATCH]Target
	for base := 0; base < len(pids); base += BATCH {
		batch := pids[base:min(base+BATCH, len(pids))]
		for pid, i in batch {
			p := &c.processes[pid]
			targets[i] = Target{fd = p.rollup, buf = rollups[i][:]}
			if width == 2 {
				targets[i+len(batch)] = Target{fd = p.stat, buf = stats[i][:]}
			}
		}
		read_batch(&c.reader, targets[:len(batch)*width])
		for pid, i in batch {
			t := &targets[i]
			if t.err != nil {
				if t.err != .ESRCH && t.err != .ENOENT {
					c.current.snapshot.status.unreadable += 1
				}
				untrack(c, pid)
				continue
			}
			v := parse_rollup(t.text)
			if v[.PSS] == nil {
				continue
			}
			stat := targets[i+len(batch)].text if width == 2 else ""
			emit_process(c, pid, &c.processes[pid], v, stat)
		}
	}
}
