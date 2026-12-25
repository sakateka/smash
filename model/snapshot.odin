package model

import "core:strings"

// A missing measurement is different from a measured zero. All these quantities
// are in bytes, independent of how the user chooses to display them.
Metric :: enum {
	PSS, Anon, File, Shmem, Swap, RSS, Dirty, Swap_PSS,
	Peak, Mean, Read, Write,
}
Bytes :: [Metric]Maybe(i64)

Totals :: struct {
	tasks:     int,
	cpu_ticks: Maybe(i64),
	bytes:     Bytes,
}

Group :: struct {
	name:    string,
	approx:  bool,
	totals:  Totals,
	pids:    [dynamic]int,
	history: History,
	rate:    Maybe(i64),
}

History :: struct {
	values: [48]i64,
	len:    int,
}

Method :: enum {Pread, Uring_Read, Uring_Readv, Taskstats}

Status :: struct {
	method:           Method,
	events:           bool,
	cost_ms:          f64,
	unreadable:       int,
	skipped_fd_limit: int,
	thread_fallbacks: int,
	no_accounting:    bool,
}

Snapshot :: struct {
	threads:   bool,
	capacity:  f64, // CPU ticks available across the affinity mask during the interval
	status:    Status,
	groups:    map[string]^Group,
	processes: map[int]Bytes,
}

primary :: proc(s: ^Snapshot) -> Metric {
	return .Peak if s.status.method == .Taskstats else .PSS
}

@private
add :: proc(dst: ^Maybe(i64), amount: Maybe(i64)) {
	if n, ok := amount.?; ok {
		dst^ = (dst^.? or_else 0) + n
	}
}

@private
add_bytes :: proc(dst: ^Bytes, src: Bytes) {
	for metric in Metric {
		add(&dst[metric], src[metric])
	}
}

// A process owns its memory. Its threads contribute individual CPU deltas.
// Keep the tasks of each process together so a group needs just one PID check.
Task :: struct {
	name:      string,
	approx:    bool,
	cpu_ticks: Maybe(i64),
}

add_process :: proc(s: ^Snapshot, pid: int, bytes: Bytes, tasks: []Task) {
	assert(pid not_in s.processes && len(tasks) > 0)
	s.processes[pid] = bytes
	for task in tasks {
		g := s.groups[task.name]
		if g == nil {
			g = new(Group)
			g.name = strings.clone(task.name)
			s.groups[g.name] = g
		}
		g.approx = g.approx || task.approx
		g.totals.tasks += 1
		add(&g.totals.cpu_ticks, task.cpu_ticks)
		if len(g.pids) == 0 || g.pids[len(g.pids)-1] != pid {
			append(&g.pids, pid)
			add_bytes(&g.totals.bytes, bytes)
		}
	}
}

// Copy the bounded history forward. No group retains a reference to the old arena.
finish :: proc(s, previous: ^Snapshot, elapsed: f64) {
	key := primary(s)
	comparable := previous != nil && previous.threads == s.threads && primary(previous) == key
	for name, g in s.groups {
		value := g.totals.bytes[key].? or_continue
		h := &g.history
		old := previous.groups[name] if comparable else nil
		if old != nil && old.history.len > 0 {
			h.len = min(old.history.len, len(h.values)-1)
			copy(h.values[:h.len], old.history.values[old.history.len-h.len:old.history.len])
			if elapsed > 0 {
				g.rate = i64(f64(value-h.values[h.len-1]) / elapsed)
			}
		}
		h.values[h.len] = value
		h.len += 1
	}
}
