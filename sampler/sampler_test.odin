#+test
package sampler

import "core:mem"
import "core:sys/linux"
import "core:sys/linux/uring"
import "core:testing"

@(test)
rollup_preserves_absent_fields :: proc(t: ^testing.T) {
	text := "1000-2000 ---p [rollup]\nRss: 40 kB\nPss: 18 kB\nPss_Anon:\t0 kB\n" +
	        "Pss_File: 17 kB\nPss_Shmem: 1 kB\nPss_Dirty: 3 kB\nSwapPss: 4 kB\nSwap: 12"
	v := parse_rollup(text)
	testing.expect_value(t, v[.PSS].?, 18*1024)
	testing.expect_value(t, v[.RSS].?, 40*1024)
	testing.expect_value(t, v[.Anon].?, 0)
	testing.expect_value(t, v[.File].?, 17*1024)
	testing.expect_value(t, v[.Shmem].?, 1024)
	testing.expect_value(t, v[.Dirty].?, 3*1024)
	testing.expect_value(t, v[.Swap_PSS].?, 4096)
	testing.expect(t, v[.Swap] == nil)
	testing.expect(t, parse_rollup("Rss: 9 kB\nPss: 4x kB\n")[.PSS] == nil)
	testing.expect(t, parse_rollup("Pss: 8 kB\n")[.Anon] == nil)
}

@(test)
stat_fields_and_task_lifetimes :: proc(t: ^testing.T) {
	text := "7 (Web (a) b) R 1 7 7 0 -1 0 0 0 0 0 11 22 0 0 20 0 1 0 547 0 0\n"
	name, counter, ok := parse_stat(text)
	testing.expect(t, ok)
	testing.expect_value(t, name, "Web (a) b")
	testing.expect_value(t, counter, Counter{547, 33})
	_, _, ok = parse_stat(text[:30])
	testing.expect(t, !ok)

	context.allocator = context.temp_allocator
	c := Collector{current = new(Frame), previous = new(Frame)}
	testing.expect(t, cpu_delta(&c, 7, counter) == nil)
	c.current, c.previous = c.previous, c.current
	testing.expect_value(t, cpu_delta(&c, 7, {547, 40}).?, 7)
	testing.expect(t, cpu_delta(&c, 7, {548, 100}) == nil)
	testing.expect(t, cpu_delta(&c, 7, {547, 20}) == nil)
	c.current.snapshot.threads = true
	testing.expect(t, cpu_delta(&c, 7, {547, 40}) == nil)
}

@(test)
executable_and_thread_names :: proc(t: ^testing.T) {
	testing.expect_value(t, basename("/usr/bin/smash (deleted)"), "smash")
	testing.expect_value(t, basename("/"), "?")
	testing.expect_value(t, thread_name("[kworker]", "kworker"), "[kworker]")
	testing.expect_value(t, thread_name("longer-than-comm", "longer-than-com"), "longer-than-comm")
	testing.expect_value(t, thread_name("app", "pool"), "app:pool")
}

@(test)
taskstats_mean_uses_cpu_time :: proc(t: ^testing.T) {
	prev := Accounting{1, 2000, 20}
	testing.expect_value(t, mean_rss(prev, {1, 3005, 30}).?, 100*1024*1024 + 512*1024)
	testing.expect(t, mean_rss(prev, {1, 3005, 20}) == nil)
	testing.expect(t, mean_rss(prev, {1, 1000, 30}) == nil)
	testing.expect(t, mean_rss(prev, {2, 3005, 30}) == nil)
}

@(test)
netlink_lengths_and_padding :: proc(t: ^testing.T) {
	buf: [36]u8
	first := Header{length = 17, kind = 42, seq = 7}
	last := Header{length = 16, kind = NL_ERROR, seq = 8}
	copy(buf[:], mem.ptr_to_bytes(&first))
	copy(buf[20:], mem.ptr_to_bytes(&last))
	data := buf[:]
	h, body, ok := next_message(&data)
	testing.expect(t, ok && h.seq == 7 && len(body) == 1)
	h, _, ok = next_message(&data)
	testing.expect(t, ok && h.seq == 8 && h.kind == NL_ERROR)
	data = buf[:16]
	_, _, ok = next_message(&data)
	testing.expect(t, !ok)
	testing.expect_value(t, len(attribute(buf[:3], 1)), 0)
}

@(test)
nested_taskstats_reply :: proc(t: ^testing.T) {
	// Generic header, nested AGGR_PID, PID, then STATS at an unaligned offset.
	attrs := [?]u16{0, 0, 280, 0x8004, 8, 1, 7, 0, 268, 3}
	body: [284]u8
	copy(body[:], mem.slice_to_bytes(attrs[:]))
	stats := Task_Stats{pid = 7, hiwater_rss = 456, read_bytes = 999}
	copy(body[20:], mem.ptr_to_bytes(&stats))
	got, ok := decode_stats(body[:])
	testing.expect(t, ok)
	testing.expect_value(t, got, stats)
	_, ok = decode_stats(body[:283])
	testing.expect(t, !ok)
}

@(test)
connector_ignores_thread_forks :: proc(t: ^testing.T) {
	words := [?]u32{1, 1, 0, 0, 32, 1, 0, 0, 0, 1, 1, 9, 9}
	event, pid, ok := decode_event(mem.slice_to_bytes(words[:]))
	testing.expect(t, ok && event == .Fork && pid == 9)
	words[11] = 10
	_, _, ok = decode_event(mem.slice_to_bytes(words[:]))
	testing.expect(t, !ok)
	_, _, ok = decode_event(mem.slice_to_bytes(words[:10]))
	testing.expect(t, !ok)
}

@(test)
batch_read_and_fallback :: proc(t: ^testing.T) {
	fd, err := linux.open("/proc/self/stat", {.CLOEXEC})
	if !testing.expect(t, err == nil) { return }
	defer linux.close(fd)
	reader: Reader
	init_reader(&reader)
	defer if reader.enabled { uring.destroy(&reader.ring) }
	for i in 0 ..< 2 {
		if i == 1 { reader.native = false }
		buf: [1024]u8
		bad: [32]u8
		targets := [?]Target{{fd = fd, buf = buf[:]}, {fd = INVALID, buf = bad[:]}}
		read_batch(&reader, targets[:])
		_, _, ok := parse_stat(targets[0].text)
		testing.expect(t, ok && targets[0].err == nil)
		testing.expect(t, targets[1].err == .EBADF)
	}
}

@(test)
taskstats_uses_peak_and_tracks_mean :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := Collector{netlink = true, current = new(Frame), previous = new(Frame)}
	p := Process{}
	append(&p.name, 'x')
	c.processes[11] = p
	c.previous.accounting[11] = {1, 2000, 20}
	record_stats(&c, {pid = 11, btime = 1, utime = 30, coremem = 3005, hiwater_rss = 456, read_bytes = 999})
	g := c.current.snapshot.groups["x"]
	if !testing.expect(t, g != nil) { return }
	testing.expect_value(t, g.totals.bytes[.Peak].?, 456*1024)
	testing.expect_value(t, g.totals.bytes[.Read].?, 999)
	testing.expect_value(t, g.totals.bytes[.Mean], mean_rss({1, 2000, 20}, {1, 3005, 30}))
	testing.expect(t, g.totals.bytes[.PSS] == nil && g.totals.cpu_ticks == nil)
	testing.expect(t, c.accounting_seen)
}
