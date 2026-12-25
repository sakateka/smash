package sampler

import "../model"

import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/linux/uring"

Capabilities :: struct {
	kernel:                 string,
	euid:                   linux.Uid,
	file_limit:             uint,
	rollup, breakdown:      bool,
	io_uring, native_read:  bool,
	taskstats, connector:   bool,
	bpf_iter:               bool,
}

@private
probe_rollup :: proc() -> model.Bytes {
	buf: [4096]u8
	text, _ := read_relative(linux.AT_FDCWD, "/proc/self/smaps_rollup", buf[:])
	return parse_rollup(text)
}

// bpf_iter is informational. Version and BTF availability are a hint only.
@(private="file")
likely_bpf_iter :: proc(release: string) -> bool {
	rest := release
	major, _ := strings.split_by_byte_iterator(&rest, '.')
	minor, _ := strings.split_by_byte_iterator(&rest, '.')
	a, _ := strconv.parse_int(major, 10)
	b, _ := strconv.parse_int(minor, 10)
	if a < 5 || (a == 5 && b < 8) {
		return false
	}
	fd, err := linux.open("/sys/kernel/btf/vmlinux", {.CLOEXEC})
	if err != nil {
		return false
	}
	linux.close(fd)
	return true
}

// The kernel release string uses the temporary allocator.
probe :: proc() -> (caps: Capabilities) {
	uts: linux.UTS_Name
	limit: linux.RLimit
	linux.uname(&uts)
	linux.getrlimit(.NOFILE, &limit)
	caps.kernel = strings.clone_from_cstring(cstring(&uts.release[0]), context.temp_allocator)
	caps.euid = linux.geteuid()
	caps.file_limit = limit.cur

	v := probe_rollup()
	caps.rollup = v[.PSS] != nil
	caps.breakdown = v[.Anon] != nil
	r: Reader
	init_reader(&r)
	caps.io_uring, caps.native_read = r.enabled, r.native
	if r.enabled {
		uring.destroy(&r.ring)
	}
	client: Client
	caps.taskstats = open_client(&client)
	if caps.taskstats {
		linux.close(client.fd)
	}
	fd := open_connector()
	caps.connector = fd != INVALID
	if caps.connector {
		close_connector(fd)
	}
	caps.bpf_iter = likely_bpf_iter(caps.kernel)
	return
}
