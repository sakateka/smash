package main

import "sampler"
import "ui"

import "core:fmt"
import "core:strconv"
import "core:sys/linux"

Action :: enum {Live, Once, Caps, Help}

Options :: struct {
	action:      Action,
	sampling:    sampler.Options,
	interval_ms: int,
	top:         int,
	threads:     bool,
}

Arg_Error :: enum {None, Missing_Value, Interval, Top, Backend, Unknown}

USAGE :: `smash — Linux memory by program or thread name

Usage: smash [options]

  -i, --interval SEC   Seconds between samples (default 2, minimum 0.1)
  -n, --top N          Limit rows (0 shows all)
  -t, --threads        Group by program:thread, counting each PID once in TOTAL
      --backend NAME   auto (default), procfs (PSS), netlink (peak RSS and I/O)
      --scan           Scan /proc even when process events are available
      --io-uring       Batch procfs reads using io_uring when available
      --once           Print a plain table after two samples and exit
      --caps           Probe kernel capabilities and exit
  -h, --help           Show this help

Keys: j/k or arrows move, PgUp/PgDn page, g/G jump, s sort, r reverse,
      / filter, Esc back, Enter details, t threads, Space pause, +/- interval, q quit
`

parse_args :: proc(args: []string) -> (opts: Options, bad_arg: string, err: Arg_Error) {
	opts.interval_ms = 2000
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		switch arg {
		case "-h", "--help":
			opts.action = .Help
			return
		case "--caps": opts.action = .Caps
		case "--once": opts.action = .Once
		case "--scan": opts.sampling.scan = true
		case "--io-uring": opts.sampling.io_uring = true
		case "-t", "--threads": opts.threads = true
		case "-i", "--interval", "-n", "--top", "--backend":
			i += 1
			if i == len(args) {
				return opts, arg, .Missing_Value
			}
			value := args[i]
			switch arg {
			case "-i", "--interval":
				sec, ok := strconv.parse_f64(value)
				if !ok || !(sec > 0 && sec <= 3600) {
					return opts, arg, .Interval
				}
				opts.interval_ms = max(100, int(sec * 1000))
			case "-n", "--top":
				n, ok := strconv.parse_u64_of_base(value, 10)
				if !ok || n > u64(max(u32)) {
					return opts, arg, .Top
				}
				opts.top = int(n)
			case "--backend":
				switch value {
				case "auto":    opts.sampling.backend = .Auto
				case "procfs":  opts.sampling.backend = .Procfs
				case "netlink": opts.sampling.backend = .Netlink
				case: return opts, arg, .Backend
				}
			}
		case:
			return opts, arg, .Unknown
		}
	}
	return
}

arg_message :: proc(err: Arg_Error, arg: string) -> string {
	switch err {
	case .Missing_Value: return fmt.tprintf("%s needs a value", arg)
	case .Interval:      return "--interval must be greater than 0 and at most 3600 seconds"
	case .Top:           return "--top must be a non-negative integer"
	case .Backend:       return "--backend must be auto, procfs or netlink"
	case .Unknown:       return fmt.tprintf("unknown option %q", arg)
	case .None:          return ""
	}
	unreachable()
}

run_message :: proc(err: Run_Error) -> string {
	switch e in err {
	case sampler.Error:
		switch failure in e {
		case linux.Errno:
			return fmt.tprintf("cannot access /proc (%v)", failure)
		case sampler.Failure:
			messages := [sampler.Failure]string{
				.Clock_Ticks           = "cannot determine clock ticks per second",
				.Smaps_Unavailable     = "cannot read PSS from /proc/self/smaps_rollup",
				.Taskstats_Unavailable = "taskstats unavailable (check CAP_NET_ADMIN and CONFIG_TASKSTATS)",
				.Request_Failed        = "taskstats request failed",
				.Reply_Timeout         = "taskstats replies missing or timed out",
				.Invalid_Reply         = "invalid taskstats reply",
			}
			return messages[failure]
		}
	case ui.Error:
		messages := [ui.Error]string{
			.None           = "",
			.Signal_Handler = "cannot install terminal signal handler",
			.Read_Settings  = "cannot read terminal settings",
			.Set_Mode       = "cannot switch terminal mode",
			.Poll           = "cannot poll terminal input",
			.Read           = "cannot read terminal input",
		}
		return messages[e]
	}
	unreachable()
}

@(private="file")
cap_line :: proc(name: string, ok: bool, note: string) {
	fmt.printfln("%-18s%-5s%s", name, "yes" if ok else "no", note)
}

report_caps :: proc(c: sampler.Capabilities) {
	fmt.printfln("kernel            %s", c.kernel)
	fmt.printfln("euid              %d", c.euid)
	fmt.printfln("open file limit   %d\n", c.file_limit)
	cap_line("smaps_rollup", c.rollup, "PSS source")
	cap_line("  PSS breakdown", c.breakdown, "Anon/File/Shmem")
	cap_line("io_uring", c.io_uring, "optional batched reads")
	cap_line("  IORING_OP_READ", c.native_read, "native read")
	cap_line("taskstats", c.taskstats, "peak RSS and I/O over netlink (CAP_NET_ADMIN)")
	cap_line("cn_proc", c.connector, "process events")
	cap_line("bpf_iter", c.bpf_iter, "kernel/BTF estimate, unused")
}
