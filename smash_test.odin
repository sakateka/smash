#+test
package main

import "sampler"
import "ui"

import "core:strings"
import "core:sys/linux"
import "core:testing"

@(test)
cli_defaults_and_limits :: proc(t: ^testing.T) {
	opts, _, err := parse_args(nil)
	testing.expect(t, err == nil)
	testing.expect_value(t, opts, Options{interval_ms = 2000})

	opts, _, err = parse_args({"--backend", "procfs", "--once", "-t", "--scan", "--io-uring", "-i", ".01", "-n", "5"})
	testing.expect(t, err == nil)
	testing.expect_value(t, opts, Options{
		action = .Once, interval_ms = 100, top = 5, threads = true,
		sampling = {backend = .Procfs, scan = true, io_uring = true},
	})
}

@(test)
cli_errors :: proc(t: ^testing.T) {
	cases := [?]struct {args: []string, error: Arg_Error}{
		{{"--what"}, .Unknown},
		{{"--interval"}, .Missing_Value},
		{{"-i", "0"}, .Interval},
		{{"-i", "NaN"}, .Interval},
		{{"-i", "-1"}, .Interval},
		{{"-i", "3601"}, .Interval},
		{{"--backend", "rss"}, .Backend},
		{{"-n", "-2"}, .Top},
		{{"-n", "4294967296"}, .Top},
	}
	for item in cases {
		_, arg, err := parse_args(item.args)
		testing.expect_value(t, err, item.error)
		testing.expect_value(t, arg, item.args[0])
		testing.expect(t, arg_message(err, arg) != "")
	}
}

// Exercise the public package boundaries against a live process, including
// reuse of both arenas and the transition between program and thread mode.
@(test)
live_procfs :: proc(t: ^testing.T) {
	c: sampler.Collector
	if !testing.expect(t, sampler.init(&c, {backend = .Procfs, scan = true}) == nil) { return }
	defer sampler.destroy(&c)
	pid := int(linux.getpid())
	for i in 0 ..< 5 {
		threads := i >= 2 && i < 4
		s, err := sampler.sample(&c, threads)
		if !testing.expect(t, err == nil) { return }
		testing.expect(t, pid in s.processes)
		testing.expect(t, s.processes[pid][.PSS].? > 0)
		testing.expect(t, i == 0 || s.capacity > 0)
		testing.expect_value(t, s.threads, threads)
		output := ui.plain(s, 1)
		testing.expect(t, strings.contains(output, "scan"))
		testing.expect(t, strings.contains(output, "THR" if threads else "CNT"))
	}
}
