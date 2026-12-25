#+private
package sampler

import "../model"

import "core:strconv"
import "core:strings"

parse_rollup :: proc(text: string) -> (v: model.Bytes) {
	// Ignore a trailing fragment, even if it ends in a plausible number.
	lines := text[:strings.last_index_byte(text, '\n') + 1]
	for line in strings.split_lines_iterator(&lines) {
		colon := strings.index_byte(line, ':')
		if colon < 0 {
			continue
		}
		field: model.Metric
		switch line[:colon] {
		case "Pss":       field = .PSS
		case "Pss_Anon":  field = .Anon
		case "Pss_File":  field = .File
		case "Pss_Shmem": field = .Shmem
		case "Pss_Dirty": field = .Dirty
		case "Rss":       field = .RSS
		case "Swap":      field = .Swap
		case "SwapPss":   field = .Swap_PSS
		case: continue
		}
		value := strings.trim_space(strings.trim_suffix(line[colon+1:], "kB"))
		kb, ok := strconv.parse_u64_of_base(value, 10)
		if ok && kb <= u64(max(i64)) / 1024 {
			v[field] = i64(kb) * 1024
		}
	}
	return v
}

// comm can contain spaces, newlines and parentheses. The last ')' ends field 2.
parse_stat :: proc(text: string) -> (name: string, counter: Counter, ok: bool) {
	open := strings.index_byte(text, '(')
	close := strings.last_index_byte(text, ')')
	if open < 0 || close <= open {
		return
	}
	name = text[open+1:close]
	fields := strings.trim_space(text[close+1:])
	n := 3
	for token in strings.split_by_byte_iterator(&fields, ' ') {
		if token == "" {
			continue
		}
		if n == 14 || n == 15 || n == 22 {
			value, valid := strconv.parse_u64_of_base(token, 10)
			if !valid {
				return
			}
			if n == 22 {
				counter.start = value
				return name, counter, true
			}
			if value > u64(max(i64) - counter.ticks) {
				return
			}
			counter.ticks += i64(value)
		}
		n += 1
	}
	return
}

basename :: proc(link: string) -> string {
	path := strings.trim_suffix(link, " (deleted)")
	name := path[strings.last_index_byte(path, '/')+1:]
	return name if name != "" else "?"
}

thread_name :: proc(program, comm: string) -> string {
	bare := program
	if len(bare) >= 2 && bare[0] == '[' && bare[len(bare)-1] == ']' {
		bare = bare[1:len(bare)-1]
	}
	if comm == "" || comm == bare || (len(comm) == 15 && strings.has_prefix(bare, comm)) {
		return program
	}
	return strings.concatenate({program, ":", comm}, context.temp_allocator)
}
