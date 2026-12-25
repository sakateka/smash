package sampler

import "../model"

import "core:math/bits"
import "core:mem"
import "core:sys/linux"
import "core:sys/linux/uring"
import "core:sys/posix"
import "core:time"

Backend :: enum {Auto, Procfs, Netlink}

Options :: struct {
	backend:  Backend,
	scan:     bool,
	io_uring: bool,
}

Failure :: enum {
	Clock_Ticks,
	Smaps_Unavailable,
	Taskstats_Unavailable,
	Request_Failed,
	Reply_Timeout,
	Invalid_Reply,
}

Error :: union {linux.Errno, Failure}

Collector :: struct {
	root, connector:     linux.Fd,
	processes:           map[int]Process,
	netlink:             bool,
	client:              Client,
	reader:              Reader,
	tick:                int,
	ticks_per_sec, cpus: int,
	accounting_seen:     bool,
	arenas:              [2]mem.Dynamic_Arena,
	current, previous:   ^Frame,
}

// Per-task counters belong to the sampler. Only the snapshot leaves the package.
@private
Frame :: struct {
	snapshot:   model.Snapshot,
	start:      time.Tick,
	counters:   map[int]Counter,
	accounting: map[int]Accounting,
}

@private
Counter :: struct {
	start: u64,
	ticks: i64,
}

@private
cpu_delta :: proc(c: ^Collector, id: int, now: Counter) -> Maybe(i64) {
	c.current.counters[id] = now
	if c.current.snapshot.threads != c.previous.snapshot.threads {
		return nil
	}
	old, ok := c.previous.counters[id]
	if !ok || old.start != now.start || now.ticks < old.ticks {
		return nil
	}
	return now.ticks - old.ticks
}

@(private="file")
cpu_count :: proc() -> int {
	mask: [1024]u8
	n, err := linux.sched_getaffinity(0, len(mask), &mask)
	count := 0
	if err == nil {
		for b in mask[:n] {
			count += int(bits.count_ones(b))
		}
	}
	return max(count, 1)
}

init :: proc(c: ^Collector, opts: Options) -> (err: Error) {
	c.root, c.connector, c.client.fd = INVALID, INVALID, INVALID
	for &arena in c.arenas {
		mem.dynamic_arena_init(&arena)
	}
	defer if err != nil { destroy(c) }

	fd, open_err := linux.open("/proc", {.CLOEXEC, .DIRECTORY})
	if open_err != nil {
		return open_err
	}
	c.root = fd
	c.cpus = cpu_count()
	c.ticks_per_sec = int(posix.sysconf(._CLK_TCK))
	if c.ticks_per_sec <= 0 {
		return .Clock_Ticks
	}

	c.netlink = opts.backend == .Netlink
	if !c.netlink && probe_rollup()[.PSS] == nil {
		if opts.backend == .Procfs {
			return .Smaps_Unavailable
		}
		c.netlink = true
	}
	if c.netlink {
		if !open_client(&c.client) {
			return .Taskstats_Unavailable
		}
	} else if opts.io_uring {
		init_reader(&c.reader)
	}
	if !opts.scan {
		c.connector = open_connector()
	}
	return nil
}

destroy :: proc(c: ^Collector) {
	for _, &p in c.processes {
		close_files(&p)
	}
	delete(c.processes)
	if c.root != INVALID {
		linux.close(c.root)
	}
	if c.connector != INVALID {
		close_connector(c.connector)
	}
	if c.client.fd != INVALID {
		linux.close(c.client.fd)
	}
	if c.reader.enabled {
		uring.destroy(&c.reader.ring)
	}
	for &arena in c.arenas {
		mem.dynamic_arena_destroy(&arena)
	}
	c^ = {}
}

// The returned snapshot borrows the collector's storage until the next sample.
// Files and process names outlive each frame and use the caller's allocator.
sample :: proc(c: ^Collector, threads: bool) -> (s: ^model.Snapshot, err: Error) {
	start := time.tick_now()
	c.tick += 1
	arena := &c.arenas[c.tick % 2]
	mem.dynamic_arena_reset(arena)
	allocator := mem.dynamic_arena_allocator(arena)

	c.previous = c.current
	c.current = new(Frame, allocator)
	c.current.start = start
	s = &c.current.snapshot
	s.threads = threads
	elapsed: f64
	if c.previous == nil {
		c.previous = new(Frame, allocator)
	} else {
		elapsed = time.duration_seconds(time.tick_diff(c.previous.start, start))
		s.capacity = elapsed * f64(c.ticks_per_sec * c.cpus)
	}

	if scan_err := discover(c); scan_err != nil {
		return nil, scan_err
	}
	s.status.events = c.connector != INVALID

	context.allocator = allocator
	pids := make([dynamic]int, 0, len(c.processes))
	for pid, p in c.processes {
		if p.err == nil {
			append(&pids, pid)
		}
	}
	if c.netlink {
		if failure := sample_taskstats(c, pids[:]); failure != nil {
			return nil, failure
		}
		s.status.method = .Taskstats
		s.status.no_accounting = !c.accounting_seen
	} else {
		sample_procfs(c, pids[:])
		if c.reader.enabled {
			s.status.method = .Uring_Read if c.reader.native else .Uring_Readv
		}
	}
	model.finish(s, &c.previous.snapshot, elapsed)
	s.status.cost_ms = time.duration_seconds(time.tick_since(start)) * 1000
	return s, nil
}
