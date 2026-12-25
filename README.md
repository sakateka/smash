# smash

**SMA**ps + **SH**ell. A Linux terminal memory monitor written in Odin, ported
from [sakateka/psm](https://github.com/sakateka/psm). Each row sums the
proportional set size (PSS) of processes with the same executable name.

## Build and run

Use Linux with a readable `/proc/self/smaps_rollup`, [Odin](https://odin-lang.org/docs/install/)
and Clang. Tested with the Odin dev-2026-12a distribution. The project uses
the Odin standard library and libc.

```sh
odin build . -o:speed -out:smash
./smash                   # Live table, refreshed every two seconds
./smash --once -n 10      # Ten largest programs, plain text
./smash -t -i 0.5         # Group by thread name, twice a second
./smash --caps            # Probe this kernel and current permissions
./smash --help
odin test . -all-packages
```

With redirected input or output, `smash` automatically uses `--once`. It takes
two samples for the CPU and rate columns. The wait is capped at 300 ms for
procfs. The taskstats backend waits the full interval.

## Source layout

The root package parses the command line and schedules samples. Both output
modes consume the same snapshot.

| Package | Responsibility |
| --- | --- |
| [model](model/) | Group tasks, count unique processes and compute totals, history and rates |
| [sampler](sampler/) | Discover Linux processes, read counters and build a snapshot |
| [ui](ui/) | Sort rows, format plain text and handle the interactive terminal |

`sampler` and `ui` each import `model`. They can be tested independently with
`odin test sampler` and `odin test ui`. The latter uses in-memory samples and
needs no live terminal. Run `odin test .` for the CLI and live integration tests.

The sampler owns the snapshot. Finish reading it before sampling again.
Formatted output and filtered views use the temporary allocator, which the
main loop resets after drawing each frame.

## Controls

| Key | Action |
| --- | --- |
| ↑ ↓ or `k` `j` | Select a row |
| PgUp PgDn or Ctrl-U Ctrl-D | Move by a page |
| `g` `G` | Jump to the first or last row |
| `s` `r` | Cycle the sort column or reverse the order |
| `/` | Filter names as you type. Enter keeps the filter and Esc clears it |
| Enter | Show memory details, history and PIDs |
| `t` | Switch between programs and thread names |
| Space | Pause or resume sampling |
| `+` `-` | Double or halve the interval |
| `q` or Ctrl-C | Quit |

Click a heading to sort, click a row to select it, or use the wheel to scroll.
A filter changes the total. Scrolling and `--top N` only limit the rows shown.

## Reading the numbers

* **PSS** divides the cost of shared pages among the processes mapping them.
  ANON, FILE and SHMEM show its anonymous, file-backed and shared-memory parts.
  The detail panel also shows RSS, swap, dirty PSS and proportional swap.
* **%CPU** is the change in user and system ticks divided by elapsed time and
  the CPU capacity in the monitor's affinity mask. One busy core out of four
  reads 25%. This calculation ignores cgroup quotas.
* **RATE** measures the change in the main memory column per second.
  **TREND** shows the last 16 samples relative to the largest one in that window.
  The detail panel retains up to 48 samples. A dot or `n/a` marks unavailable data.
* **THR** counts threads with the same `program:comm` name. A matching `comm`
  keeps the program name alone. Each row includes a process's full memory once,
  even when several threads in that process share a name. Rows can overlap.
  TOTAL counts each matching process once and sums CPU time per thread.
* A bracketed name comes from `comm` when the executable link is inaccessible.
  Dimmed names may be truncated. Warnings indicate unreadable processes, an
  exhausted file limit, or missing thread lists.

## Linux data sources

`--backend auto` prefers `procfs`. It reads `smaps_rollup` and `stat` through
cached file descriptors. `--io-uring` requests batched reads, with a fallback
to `pread`. The header reports the selected path. Process discovery uses
`cn_proc` when available, with a full scan every 30 samples and after event
loss. Use `--scan` to scan `/proc` on every sample.

If procfs cannot provide PSS, auto tries `--backend netlink`. This backend
queries taskstats by PID and requires kernel support and `CAP_NET_ADMIN`.
**PEAK** sums the peak resident sizes of the individual processes. Their peaks
can occur at different times. **RSS~** uses the change in the RSS integral
over CPU time and is unavailable for tasks that slept through the interval.
READ and WRITE are cumulative byte counters. These counters and the integral
describe group leaders. The CPU column is omitted in this mode.

## License

[MIT](LICENSE). Original psm by sakateka.
