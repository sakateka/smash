package main

import "model"
import "sampler"
import "ui"

import "core:fmt"
import "core:os"
import "core:time"

#assert(ODIN_OS == .Linux, "smash needs Linux procfs")

Run_Error :: union {sampler.Error, ui.Error}

main :: proc() {
	opts, arg, err := parse_args(os.args[1:])
	if err != nil {
		fmt.eprintfln("smash: %s\nTry 'smash --help'.", arg_message(err, arg))
		os.exit(2)
	}
	switch opts.action {
	case .Help: fmt.print(USAGE)
	case .Caps: report_caps(sampler.probe())
	case .Live, .Once:
		if failure := run(opts); failure != nil {
			fmt.eprintfln("smash: %s", run_message(failure))
			os.exit(1)
		}
	}
}

@(private="file")
run :: proc(opts: Options) -> Run_Error {
	c: sampler.Collector
	sampler.init(&c, opts.sampling) or_return
	defer sampler.destroy(&c)

	if opts.action == .Live && os.is_tty(os.stdin) && os.is_tty(os.stdout) {
		return interactive(&c, opts)
	}

	// Establish a baseline for CPU, memory changes and mean RSS.
	first := sampler.sample(&c, opts.threads) or_return
	wait := opts.interval_ms if first.status.method == .Taskstats else min(opts.interval_ms, 300)
	time.sleep(time.Duration(wait) * time.Millisecond)
	s := sampler.sample(&c, opts.threads) or_return
	fmt.print(ui.plain(s, opts.top))
	return nil
}

@(private="file")
interactive :: proc(c: ^sampler.Collector, opts: Options) -> Run_Error {
	term: ui.Terminal
	ui.open(&term) or_return
	defer ui.close(&term)

	state := ui.State{threads = opts.threads, interval_ms = opts.interval_ms, top = opts.top}
	s: ^model.Snapshot
	started: time.Tick
	width, height := 0, 0
	dirty := true
	for {
		interval := time.Duration(state.interval_ms) * time.Millisecond
		if s == nil || state.threads != s.threads || (!state.paused && time.tick_since(started) >= interval) {
			started = time.tick_now()
			s = sampler.sample(c, state.threads) or_return
			dirty = true
		}
		w, h := ui.size()
		if dirty || w != width || h != height {
			width, height = w, h
			fmt.print(ui.render(&state, s, w, h))
			dirty = false
		}
		free_all(context.temp_allocator)

		// Check for a resize at least five times a second, even while paused.
		wait := i32(200)
		if !state.paused {
			left := interval - time.tick_since(started)
			wait = clamp(i32((left+time.Millisecond-1)/time.Millisecond), 0, wait)
		}
		event := ui.poll(&term, &state, wait) or_return
		switch event {
		case .Quit:   return nil
		case .Redraw: dirty = true
		case .Idle:
		}
	}
}
