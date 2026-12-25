package ui

import "../model"

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:time"

State :: struct {
	threads:                 bool,
	interval_ms:             int,
	top:                     int,
	sort:                    Sort,
	selected, scroll, page:  int,
	paused, detail, editing: bool,
	filter:                  [dynamic; 128]u8,
	layout:                  Layout,
	header:                  int,
	count:                   int,
}

@(private="file")
clock :: proc() -> string {
	t := posix.time_t(time.to_unix_seconds(time.now()))
	tm: posix.tm
	if posix.localtime_r(&t, &tm) == nil { return "" }
	return fmt.tprintf("%02d:%02d:%02d", tm.tm_hour, tm.tm_min, tm.tm_sec)
}

@(private="file")
line :: proc(b: ^strings.Builder, y, width: int, text: string, style := "") {
	value, _ := fit(text, width)
	fmt.sbprintf(b, "\x1b[%d;1H\x1b[2K%s%s\x1b[0m", y, style, value)
}

render :: proc(ui: ^State, s: ^model.Snapshot, width, height: int) -> string {
	if ui.sort.key == nil {
		ui.sort = {model.primary(s), true}
	}
	filter := string(ui.filter[:])
	v := sorted_view(s, filter, ui.sort)
	ui.count = visible_count(&v, ui.top)
	ui.selected = clamp(ui.selected, 0, max(0, ui.count-1))
	screen := strings.builder_make(context.temp_allocator)
	b := &screen
	if width < 30 || height < 6 {
		strings.write_string(b, "\x1b[2J")
		line(b, 1, width, "smash · enlarge terminal", "\x1b[1;36m")
		return strings.to_string(screen)
	}

	warning := warnings(s.status)
	ui.header = 3
	if warning != "" { ui.header += 1 }
	detail := ui.detail && ui.count > 0 && height >= ui.header+5
	bottom := height-1
	if detail { bottom -= 3 }
	ui.page = bottom-ui.header
	ui.scroll = clamp(ui.scroll, max(0, ui.selected-ui.page+1), ui.selected)
	ui.scroll = min(ui.scroll, max(0, ui.count-ui.page))
	ui.layout = layout(width, s, true)

	right := fmt.tprintf("%.1fs", f64(ui.interval_ms)/1000)
	if width >= 55 {
		right = fmt.tprintf("%s  %s", clock(), right)
	}
	left := strings.builder_make(context.temp_allocator)
	strings.write_string(&left, "▎smash")
	if ui.paused { strings.write_string(&left, " PAUSED") }
	add_field(&left, width-len(right)-1, describe(s))
	strings.write_string(b, "\x1b[H\x1b[2K\x1b[1;36m")
	write_cell(b, strings.to_string(left), width-len(right)-1, true)
	fmt.sbprintf(b, " \x1b[0m%s", right)
	line(b, 2, width, summary(s, &v, width), "\x1b[1m")
	if warning != "" { line(b, 3, width, warning, "\x1b[33m") }

	fmt.sbprintf(b, "\x1b[%d;1H\x1b[2K\x1b[1;36m", ui.header)
	write_row(b, ui.layout, s, nil, true, ui.sort)
	strings.write_string(b, "\x1b[0m")
	for i in 0 ..< ui.page {
		index := ui.scroll+i
		y := ui.header+i+1
		fmt.sbprintf(b, "\x1b[%d;1H\x1b[2K", y)
		if index >= ui.count {
			if i == 0 { strings.write_string(b, "No matching processes") }
			continue
		}
		if index == ui.selected { strings.write_string(b, "\x1b[48;5;24m") }
		write_row(b, ui.layout, s, v.groups[index], true)
		strings.write_string(b, "\x1b[0m")
	}
	if detail {
		draw_detail(b, s, v.groups[ui.selected], bottom+1, width)
	}

	status := strings.builder_make(context.temp_allocator)
	if ui.editing {
		fmt.sbprintf(&status, "/%s▏", safe_text(filter))
		add_field(&status, width, "Enter apply · Esc clear")
	} else {
		if filter != "" {
			fmt.sbprintf(&status, "/%s  Esc clear", safe_text(filter))
		}
		add_field(&status, width, fmt.tprintf("%d/%d · %.2f ms",
			min(ui.selected+1, ui.count), ui.count, s.status.cost_ms))
		hints := [?]string{"/ filter", "s sort", "t threads", "↵ details", "Space pause", "r reverse"}
		for hint in hints {
			if !add_field(&status, width-8, hint) { break }
		}
		add_field(&status, width, "q quit")
	}
	line(b, height, width, strings.to_string(status), "\x1b[7m")
	return strings.to_string(screen)
}

@(private="file")
draw_detail :: proc(b: ^strings.Builder, s: ^model.Snapshot, row: ^model.Group, y, width: int) {
	first := fmt.tprintf("▎%s  %d %s · %d proc", safe_text(row.name), row.totals.tasks,
		title(.Count, s.threads), len(row.pids))
	line(b, y, width, first, "\x1b[1;36m")
	metrics := strings.builder_make(context.temp_allocator)
	procfs := [?]model.Metric{.PSS, .RSS, .Swap, .Dirty, .Swap_PSS, .Anon, .File, .Shmem}
	stats := [?]model.Metric{.Peak, .Mean, .Read, .Write}
	fields := stats[:] if s.status.method == .Taskstats else procfs[:]
	for col in fields {
		field := fmt.tprintf("%s %s", metric_title(col), size_text(row.totals.bytes[col], false))
		if !add_field(&metrics, width, field) { break }
	}
	line(b, y+1, width, strings.to_string(metrics))
	last := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&last, "%s  PID", trend(&row.history, min(24, width/3)))
	for pid in row.pids {
		fmt.sbprintf(&last, " %d", pid)
		if strings.builder_len(last) > width+48 { break }
	}
	line(b, y+2, width, strings.to_string(last))
}
