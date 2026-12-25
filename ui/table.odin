package ui

import "../model"

import "core:fmt"
import "core:strings"

@private
describe :: proc(s: ^model.Snapshot) -> string {
	sources := [model.Method]string{
		.Pread       = "smaps_rollup · pread",
		.Uring_Read  = "smaps_rollup · io_uring(read)",
		.Uring_Readv = "smaps_rollup · io_uring(readv)",
		.Taskstats   = "taskstats · netlink",
	}
	discovery := "cn_proc" if s.status.events else "scan"
	group := " · by thread" if s.threads else ""
	return fmt.tprintf("%s · %s%s", sources[s.status.method], discovery, group)
}

@private
size_text :: proc(value: Maybe(i64), live: bool) -> string {
	if n, ok := value.?; ok {
		return human_bytes(n)
	}
	return "·" if live else "n/a"
}

@(private="file")
cell :: proc(g: ^model.Group, slot: Slot, capacity: f64, live: bool) -> string {
	switch col in slot.column {
	case model.Metric:
		return size_text(g.totals.bytes[col], live)
	case Field:
		switch col {
		case .Name:  return safe_text(g.name)
		case .Count: return fmt.tprintf("%d", g.totals.tasks)
		case .Trend: return trend(&g.history, slot.width)
		case .CPU:
			if live && g.totals.cpu_ticks == nil { return "·" }
			return percent(g.totals.cpu_ticks, capacity)
		case .Rate:
			rate, ok := g.rate.?
			if !ok { return "·" if live else "n/a" }
			if rate == 0 { return "" if live else "0 B/s" }
			return fmt.tprintf("%s%s/s", "+" if rate > 0 else "-", human_bytes(abs(rate)))
		}
	}
	unreachable()
}

@(private="file")
cell_style :: proc(g: ^model.Group, col: Column, primary: model.Metric) -> string {
	if col == primary { return "\x1b[1;36m" }
	if col == .Trend { return "\x1b[36m" }
	if col == .Name && g.approx { return "\x1b[2m" }
	if col == .Rate && g.rate != nil {
		return "\x1b[33m" if g.rate.? > 0 else "\x1b[32m"
	}
	return ""
}

@private
write_row :: proc(b: ^strings.Builder, slots: Layout, s: ^model.Snapshot, g: ^model.Group, live: bool, sort := Sort{}) {
	for slot, i in slots {
		if i > 0 { strings.write_byte(b, ' ') }
		text, style: string
		if g == nil {
			text = title(slot.column, s.threads)
			if live && slot.column == sort.key {
				text = fmt.tprintf("%s%s", text, "▼" if sort.descending else "▲")
			}
		} else {
			text = cell(g, slot, s.capacity, live)
			if live {
				style = cell_style(g, slot.column, model.primary(s))
			}
		}
		strings.write_string(b, style)
		write_cell(b, text, slot.width, slot.column == .Name)
		if style != "" { strings.write_string(b, "\x1b[22;39m") }
	}
}

@private
summary :: proc(s: ^model.Snapshot, v: ^model.View, width: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	key := model.primary(s)
	fmt.sbprintf(&b, "TOTAL %s %s", size_text(v.total.bytes[key], false), metric_title(key))
	if s.threads {
		add_field(&b, width, fmt.tprintf("%d thr · %d proc · %d names", v.total.tasks, v.processes, len(v.groups)))
	} else {
		add_field(&b, width, fmt.tprintf("%d proc · %d prog", v.processes, len(v.groups)))
	}
	if v.total.cpu_ticks != nil {
		add_field(&b, width, fmt.tprintf("cpu %s%%", percent(v.total.cpu_ticks, s.capacity)))
	}
	parts := [?]model.Metric{.Anon, .File, .Shmem}
	for part in parts {
		if value, ok := v.total.bytes[part].?; ok {
			field := fmt.tprintf("%s %s", metric_title(part), human_bytes(value))
			if !add_field(&b, width, field) { break }
		}
	}
	return strings.to_string(b)
}

@private
warnings :: proc(status: model.Status) -> string {
	b := strings.builder_make(context.temp_allocator)
	if status.unreadable > 0 {
		fmt.sbprintf(&b, "%d unreadable processes (partial total)  ", status.unreadable)
	}
	if status.skipped_fd_limit > 0 {
		fmt.sbprintf(&b, "%d skipped (open file limit)  ", status.skipped_fd_limit)
	}
	if status.thread_fallbacks > 0 {
		fmt.sbprintf(&b, "%d missing thread lists  ", status.thread_fallbacks)
	}
	if status.no_accounting {
		strings.write_string(&b, "No accounting data. Check CONFIG_TASK_XACCT and CONFIG_TASK_IO_ACCOUNTING")
	}
	return strings.trim_space(strings.to_string(b))
}

// Plain output and interactive frames are valid until the temporary allocator is reset.
plain :: proc(s: ^model.Snapshot, limit: int) -> string {
	v := sorted_view(s, "", {model.primary(s), true})
	slots := layout(140, s, false)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "smash · %s · %.2f ms/sample\n\n%s\n\n", describe(s), s.status.cost_ms, summary(s, &v, 140))
	write_row(&b, slots, s, nil, false)
	strings.write_byte(&b, '\n')
	for g in v.groups[:visible_count(&v, limit)] {
		write_row(&b, slots, s, g, false)
		strings.write_byte(&b, '\n')
	}
	if warning := warnings(s.status); warning != "" {
		fmt.sbprintf(&b, "\n%s\n", warning)
	}
	return strings.to_string(b)
}
