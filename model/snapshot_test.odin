#+test
package model

import "core:testing"

@(test)
thread_totals_follow_the_filter :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := Snapshot{threads = true}
	add_process(&s, 10, #partial Bytes{.PSS = 1024, .Anon = 0}, {
		{"app", false, 1},
		{"app:pool", false, 2},
		{"app:pool", false, 3},
	})
	add_process(&s, 20, #partial Bytes{.PSS = 2048}, {{"app", false, 4}})
	v := make_view(&s)
	testing.expect_value(t, len(v.groups), 2)
	testing.expect_value(t, v.total.tasks, 4)
	testing.expect_value(t, v.processes, 2)
	testing.expect_value(t, v.total.bytes[.PSS].?, 3072)
	testing.expect_value(t, v.total.cpu_ticks.?, 10)
	testing.expect_value(t, v.total.bytes[.Anon].?, 0)
	testing.expect(t, v.total.bytes[.File] == nil)
	testing.expect_value(t, s.groups["app:pool"].totals.bytes[.PSS].?, 1024)

	v = make_view(&s, "POOL")
	testing.expect_value(t, len(v.groups), 1)
	testing.expect_value(t, v.processes, 1)
	testing.expect_value(t, v.total.bytes[.PSS].?, 1024)
	testing.expect_value(t, v.total.tasks, 2)
	testing.expect_value(t, v.total.cpu_ticks.?, 5)
}

@(test)
bounded_history_and_rate :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	prev: Snapshot
	for tick in 1 ..= 50 {
		s: Snapshot
		add_process(&s, 1, #partial Bytes{.PSS = i64(tick)}, {{name = "app"}})
		finish(&s, &prev, 0.5)
		prev = s
	}
	g := prev.groups["app"]
	testing.expect_value(t, g.history.len, 48)
	testing.expect_value(t, g.history.values[0], 3)
	testing.expect_value(t, g.history.values[47], 50)
	testing.expect_value(t, g.rate.?, 2)

	threads := Snapshot{threads = true}
	add_process(&threads, 1, #partial Bytes{.PSS = 200}, {{name = "app"}})
	finish(&threads, &prev, 1)
	testing.expect(t, threads.groups["app"].rate == nil)
	testing.expect_value(t, threads.groups["app"].history.len, 1)
}
