package model

import "core:strings"

View :: struct {
	groups:    [dynamic]^Group,
	total:     Totals,
	processes: int,
}

@(private="file")
matches :: proc(name, filter: string) -> bool {
	if filter == "" {
		return true
	}
	for _, i in name {
		if i + len(filter) > len(name) {
			break
		}
		if strings.equal_fold(name[i:i+len(filter)], filter) {
			return true
		}
	}
	return false
}

// The group list uses temporary storage. A filter affects TOTAL, a row limit
// only affects rendering. Thread groups may share PIDs, so count memory by PID.
make_view :: proc(s: ^Snapshot, filter := "") -> (view: View) {
	context.allocator = context.temp_allocator
	view.total.bytes[primary(s)] = 0
	seen: map[int]bool
	for name, g in s.groups {
		if !matches(name, filter) {
			continue
		}
		append(&view.groups, g)
		view.total.tasks += g.totals.tasks
		add(&view.total.cpu_ticks, g.totals.cpu_ticks)
		for pid in g.pids {
			if pid not_in seen {
				seen[pid] = true
				add_bytes(&view.total.bytes, s.processes[pid])
			}
		}
	}
	view.processes = len(seen)
	return
}
