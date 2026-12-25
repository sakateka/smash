#+private
package ui

import "../model"

import "core:slice"

// A column displays either a byte measurement or one of the derived fields.
Field :: enum {Name, Count, CPU, Rate, Trend}
Column :: union {model.Metric, Field}

Slot :: struct {
	column: Column,
	width:  int,
}
Layout :: [dynamic; 12]Slot

Sort :: struct {
	key:        Column,
	descending: bool,
}

metric_title :: proc(metric: model.Metric) -> string {
	labels := [model.Metric]string{
		.PSS = "PSS", .Peak = "PEAK", .Anon = "ANON", .File = "FILE",
		.Shmem = "SHMEM", .Swap = "SWAP", .RSS = "RSS", .Dirty = "DIRTY",
		.Swap_PSS = "SWAP_PSS", .Mean = "RSS~", .Read = "READ", .Write = "WRITE",
	}
	return labels[metric]
}

title :: proc(column: Column, threads: bool) -> string {
	switch col in column {
	case model.Metric:
		return metric_title(col)
	case Field:
		switch col {
		case .Name:  return "NAME"
		case .Count: return "THR" if threads else "CNT"
		case .CPU:   return "%CPU"
		case .Rate:  return "RATE"
		case .Trend: return "TREND"
		}
	}
	unreachable()
}

layout :: proc(width: int, s: ^model.Snapshot, live: bool) -> (slots: Layout) {
	// Leave room for the name before adding optional columns. A thread
	// suffix is often the only thing distinguishing two adjacent rows.
	name_width := 33 if s.threads else 17
	if live {
		name_width = clamp(width/3, 14, 33) if s.threads else clamp(width/5, 10, 15)
	}
	first := min(name_width, max(0, width-16))
	append(&slots, Slot{.Name, first})
	remaining := width-first
	procfs := [?]Slot{
		{.Count, 5}, {.PSS, 9}, {.CPU, 6}, {.Rate, 12},
		{.Anon, 9}, {.File, 9}, {.Shmem, 9}, {.Swap, 9},
	}
	stats := [?]Slot{
		{.Count, 5}, {.Peak, 9}, {.Mean, 9}, {.Rate, 12}, {.Read, 9}, {.Write, 9},
	}
	order := stats[:] if s.status.method == .Taskstats else procfs[:]
	trend_slot := Slot{.Trend, 8}
	show_trend := false
	for slot in order {
		if slot.width+1 > remaining {
			break
		}
		remaining -= slot.width+1
		append(&slots, slot)
		if live && slot.column == .Rate && remaining >= trend_slot.width+1 {
			remaining -= trend_slot.width+1
			show_trend = true
		}
	}
	if show_trend {
		append(&slots, trend_slot)
	}
	max_name := 48 if live else name_width
	slots[0].width += min(remaining, max_name-first)
	return
}

@(private="file")
sort_value :: proc(g: ^model.Group, key: Column) -> Maybe(i64) {
	switch col in key {
	case model.Metric:
		return g.totals.bytes[col]
	case Field:
		switch col {
		case .Count: return i64(g.totals.tasks)
		case .CPU:   return g.totals.cpu_ticks
		case .Rate:  return g.rate
		case .Name, .Trend: return nil
		}
	}
	unreachable()
}

@(private="file")
group_less :: proc(a, b: ^model.Group, data: rawptr) -> bool {
	sort := (^Sort)(data)
	if sort.key == .Name {
		return a.name > b.name if sort.descending else a.name < b.name
	}
	x, known_x := sort_value(a, sort.key).?
	y, known_y := sort_value(b, sort.key).?
	if known_x != known_y {
		return known_x
	}
	if x == y {
		return a.name < b.name
	}
	return x > y if sort.descending else x < y
}

sorted_view :: proc(s: ^model.Snapshot, filter: string, order: Sort) -> model.View {
	v := model.make_view(s, filter)
	sort := order
	slice.sort_by_with_data(v.groups[:], group_less, &sort)
	return v
}

visible_count :: proc(v: ^model.View, limit: int) -> int {
	return min(limit, len(v.groups)) if limit > 0 else len(v.groups)
}
