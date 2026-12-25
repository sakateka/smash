#+private
package sampler

import "../model"

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

INVALID :: linux.Fd(-1)

Process :: struct {
	dir, rollup, stat, task: linux.Fd,
	name:                    [dynamic]u8,
	approx:                  bool,
	seen:                    int,
	err:                     linux.Errno,
}

@(private="file")
Id_Iterator :: struct {
	buf:    [8192]u8,
	fd:     linux.Fd,
	n, pos: int,
	err:    linux.Errno,
}

@(private="file")
ids :: proc(fd: linux.Fd) -> (it: Id_Iterator) {
	it.fd = fd
	_, it.err = linux.lseek(fd, 0, .SET)
	return
}

@(private="file")
next_id :: proc(it: ^Id_Iterator) -> (int, bool) {
	for it.err == nil {
		if it.pos >= it.n {
			it.n, it.err = linux.getdents(it.fd, it.buf[:])
			it.pos = 0
			if it.err == .EINTR {
				it.err = nil
				continue
			}
			if it.n == 0 || it.err != nil {
				break
			}
		}
		entry, ok := linux.dirent_iterate_buf(it.buf[:it.n], &it.pos)
		if !ok {
			break
		}
		name := linux.dirent_name(entry)
		if len(name) > 0 && name[0] >= '1' && name[0] <= '9' {
			if id, valid := strconv.parse_int(name, 10); valid {
				return id, true
			}
		}
	}
	return 0, false
}

read_at_zero :: proc(fd: linux.Fd, buf: []u8) -> (string, linux.Errno) {
	for {
		n, err := linux.pread(fd, buf, 0)
		if err != .EINTR {
			return string(buf[:n]), err
		}
	}
}

read_relative :: proc(dir: linux.Fd, file: cstring, buf: []u8) -> (text: string, err: linux.Errno) {
	fd := linux.openat(dir, file, {.CLOEXEC}) or_return
	defer linux.close(fd)
	return read_at_zero(fd, buf)
}

@(private="file")
refresh_name :: proc(p: ^Process) {
	buf: [4096]u8
	n, err := linux.readlinkat(p.dir, "exe", buf[:])
	name := "?"
	p.approx = err != nil
	if err == nil {
		name = basename(string(buf[:n]))
	} else if comm, e := read_relative(p.dir, "comm", buf[:]); e == nil {
		name = fmt.tprintf("[%s]", strings.trim_suffix(comm, "\n"))
	}
	if name != string(p.name[:]) {
		clear(&p.name)
		append(&p.name, ..transmute([]u8)name)
	}
}

close_files :: proc(p: ^Process) {
	fds := [?]linux.Fd{p.task, p.stat, p.rollup, p.dir}
	for fd in fds {
		if fd != INVALID {
			linux.close(fd)
		}
	}
	p.dir, p.rollup, p.stat, p.task = INVALID, INVALID, INVALID, INVALID
	delete(p.name)
	p.name = nil
}

@(private="file")
open_files :: proc(c: ^Collector, p: ^Process, pid: int) -> linux.Errno {
	// All later lookups are relative to this directory, even if the PID gets reused.
	buf: [32]u8
	fmt.bprintf(buf[:], "%d", pid)
	p.dir = linux.openat(c.root, cstring(&buf[0]), {.CLOEXEC, .DIRECTORY}) or_return
	if !c.netlink {
		p.rollup = linux.openat(p.dir, "smaps_rollup", {.CLOEXEC}) or_return
		p.stat = linux.openat(p.dir, "stat", {.CLOEXEC}) or_return
	}
	refresh_name(p)
	return nil
}

untrack :: proc(c: ^Collector, pid: int) {
	if p, ok := &c.processes[pid]; ok {
		close_files(p)
		delete_key(&c.processes, pid)
	}
}

track :: proc(c: ^Collector, pid: int) {
	if p, ok := &c.processes[pid]; ok && p.err == nil {
		p.seen = c.tick
		refresh_name(p)
		return
	}
	p := Process{dir = INVALID, rollup = INVALID, stat = INVALID, task = INVALID, seen = c.tick}
	p.err = open_files(c, &p, pid)
	if p.err != nil {
		close_files(&p)
		if p.err == .ENOENT || p.err == .ESRCH {
			return
		}
	}
	c.processes[pid] = p
}

discover :: proc(c: ^Collector) -> linux.Errno {
	s := &c.current.snapshot
	rescan := c.connector == INVALID || c.tick == 1 || c.tick % 30 == 0
	if c.connector != INVALID && !drain_events(c) {
		rescan = true
	}
	if rescan {
		it := ids(c.root)
		for pid in next_id(&it) {
			track(c, pid)
		}
		if it.err != nil {
			return it.err
		}
		stale := make([dynamic]int, context.temp_allocator)
		for pid, p in c.processes {
			if p.seen != c.tick {
				append(&stale, pid)
			}
		}
		for pid in stale {
			untrack(c, pid)
		}
	}

	for _, &p in c.processes {
		if p.err != nil {
			if p.err == .EMFILE || p.err == .ENFILE {
				s.status.skipped_fd_limit += 1
			} else {
				s.status.unreadable += 1
			}
			continue
		}
		if s.threads && p.task == INVALID {
			fd, err := linux.openat(p.dir, "task", {.CLOEXEC, .DIRECTORY})
			if err == nil {
				p.task = fd
			}
		} else if !s.threads && p.task != INVALID {
			linux.close(p.task)
			p.task = INVALID
		}
	}
	return nil
}

emit_process :: proc(c: ^Collector, pid: int, p: ^Process, bytes: model.Bytes, stat := "") {
	s := &c.current.snapshot
	program := string(p.name[:])
	leader := model.Task{name = program, approx = p.approx}
	if !s.threads {
		if _, counter, ok := parse_stat(stat); ok {
			leader.cpu_ticks = cpu_delta(c, pid, counter)
		}
		model.add_process(s, pid, bytes, {leader})
		return
	}

	tasks := make([dynamic]model.Task, context.temp_allocator)
	if p.task != INVALID {
		it := ids(p.task)
		for tid in next_id(&it) {
			path: [32]u8
			fmt.bprintf(path[:], "%d/stat", tid)
			buf: [1024]u8
			text, err := read_relative(p.task, cstring(&path[0]), buf[:])
			if err != nil {
				continue
			}
			comm, counter, ok := parse_stat(text)
			if !ok {
				continue
			}
			task := model.Task{
				name   = thread_name(program, comm),
				approx = p.approx || len(comm) >= 15,
			}
			if !c.netlink {
				task.cpu_ticks = cpu_delta(c, tid, counter)
			}
			append(&tasks, task)
		}
	}
	if len(tasks) == 0 {
		// Keep the process in the total if its task directory became unreadable.
		append(&tasks, leader)
		s.status.thread_fallbacks += 1
	}
	model.add_process(s, pid, bytes, tasks[:])
}
