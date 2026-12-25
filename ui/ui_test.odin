#+test
package ui

import "../model"

import "core:strings"
import "core:testing"

@(test)
safe_names :: proc(t: ^testing.T) {
	testing.expect_value(t, safe_text("name\x1b[H\n"), "name?[H?")
	compact, w := fit("ёжики", 4)
	testing.expect_value(t, compact, "ёжи~")
	testing.expect_value(t, w, 4)
}

@(test)
units_and_braille :: proc(t: ^testing.T) {
	testing.expect_value(t, size_text(nil, false), "n/a")
	testing.expect_value(t, human_bytes(0), "0 B")
	testing.expect_value(t, human_bytes(1536), "1.50 KiB")
	testing.expect_value(t, human_bytes(10<<20), "10.0 MiB")
	testing.expect_value(t, human_bytes(100<<30), "100 GiB")
	testing.expect_value(t, percent(100, 400), "25.0")
	h := model.History{len = 3}
	h.values[0], h.values[1], h.values[2] = 1000, 0, 1
	testing.expect_value(t, trend(&h, 1), "⣸")
	testing.expect_value(t, trend(&model.History{}, 1), "⠀")
}

@(test)
keys_and_mouse :: proc(t: ^testing.T) {
	ui := State{
		sort = {.PSS, true}, count = 10, header = 3, interval_ms = 2000,
		layout = layout(90, &model.Snapshot{}, true),
	}
	testing.expect(t, handle_input(&ui, "j\x1b[Bt -"))
	testing.expect(t, ui.selected == 0 && ui.threads && ui.paused && ui.interval_ms == 1000)
	testing.expect(t, handle_input(&ui, "/ёя\x7f\r"))
	testing.expect_value(t, string(ui.filter[:]), "ё")
	testing.expect(t, handle_input(&ui, "\x1b[<0;2;3M"))
	testing.expect_value(t, ui.sort, Sort{.Name, false})
	testing.expect(t, handle_input(&ui, "\x1b"))
	testing.expect(t, !handle_input(&ui, "q"))
}

@(test)
layout_fits_and_labels_the_source :: proc(t: ^testing.T) {
	for mode in 0 ..< 4 {
		s := model.Snapshot{threads = mode & 2 != 0}
		if mode & 1 != 0 { s.status.method = .Taskstats }
		for width in 30 ..= 160 {
			slots := layout(width, &s, true)
			used := len(slots)-1
			for slot in slots {
				used += slot.width
				if s.status.method == .Taskstats {
					testing.expect(t, slot.column != .CPU)
				}
			}
			testing.expect(t, used <= width)
			testing.expect_value(t, title(slots[2].column, s.threads), "PEAK" if mode & 1 != 0 else "PSS")
		}
	}
}

@(test)
sort_ties_and_missing_rates :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s, prev := model.Snapshot{}, model.Snapshot{}
	model.add_process(&prev, 1, #partial model.Bytes{.PSS = 101}, {{name = "b"}})
	model.finish(&prev, nil, 0)
	model.add_process(&s, 1, #partial model.Bytes{.PSS = 100}, {{name = "b", cpu_ticks = 1}})
	model.add_process(&s, 2, #partial model.Bytes{.PSS = 100}, {{name = "a", cpu_ticks = 3}})
	model.finish(&s, &prev, 1)
	v := sorted_view(&s, "", {.PSS, true})
	testing.expect_value(t, v.groups[0].name, "a")
	testing.expect_value(t, visible_count(&v, 1), 1)
	testing.expect_value(t, v.total.bytes[.PSS].?, 200)
	v = sorted_view(&s, "", {.CPU, false})
	testing.expect_value(t, v.groups[0].name, "b")
	v = sorted_view(&s, "", {.Rate, true})
	testing.expect_value(t, v.groups[0].name, "b")
	testing.expect(t, strings.contains(plain(&s, 0), "-1 B/s"))
}

@(test)
plain_and_live_taskstats :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := model.Snapshot{status = {method = .Taskstats, events = true}}
	model.add_process(&s, 1, #partial model.Bytes{.Peak = 1024}, {{name = "small"}})
	model.add_process(&s, 2, #partial model.Bytes{.Peak = 3072, .Read = 120}, {{name = "large"}})
	model.finish(&s, nil, 0)
	text := plain(&s, 1)
	testing.expect(t, strings.contains(text, "TOTAL 4.00 KiB PEAK"))
	testing.expect(t, strings.contains(text, "large") && !strings.contains(text, "small"))
	testing.expect(t, !strings.contains(text, "%CPU") && !strings.contains(text, "\x1b"))
	state := State{interval_ms = 2000}
	frame := render(&state, &s, 100, 20)
	testing.expect(t, strings.contains(frame, "PEAK▼") && strings.contains(frame, "cn_proc"))
	testing.expect(t, handle_input(&state, "/large\r"))
	frame = render(&state, &s, 100, 20)
	testing.expect(t, strings.contains(frame, "TOTAL 3.00 KiB PEAK"))
	testing.expect(t, !strings.contains(frame, "small"))
}
