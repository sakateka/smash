#+private
package ui

import "../model"

import "core:fmt"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

human_bytes :: proc(n: i64) -> string {
	if n < 1024 {
		return fmt.tprintf("%d B", n)
	}
	units := [?]string{"B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"}
	value := f64(n)
	i := 0
	for value >= 1024 && i+1 < len(units) {
		value /= 1024
		i += 1
	}
	if value >= 100 {
		return fmt.tprintf("%.0f %s", value, units[i])
	}
	if value >= 10 {
		return fmt.tprintf("%.1f %s", value, units[i])
	}
	return fmt.tprintf("%.2f %s", value, units[i])
}

percent :: proc(ticks: Maybe(i64), capacity: f64) -> string {
	if ticks == nil || capacity <= 0 {
		return "n/a"
	}
	return fmt.tprintf("%.1f", 100 * f64(ticks.?) / capacity)
}

// Process names and comm are arbitrary bytes. Never pass terminal controls through.
safe_text :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in text {
		strings.write_rune(&b, '?' if unicode.is_control(r) else r)
	}
	return strings.to_string(b)
}

fit :: proc(text: string, width: int) -> (string, int) {
	if width <= 0 {
		return "", 0
	}
	_, _, size := utf8.grapheme_count(text)
	if size <= width {
		return text, size
	}
	it := utf8.decode_grapheme_iterator_make(text)
	used, end := 0, 0
	for cluster, g in utf8.decode_grapheme_iterate(&it) {
		if used + g.width >= width {
			break
		}
		used += g.width
		end += len(cluster)
	}
	return fmt.tprintf("%s~", text[:end]), used + 1
}

@(private="file")
pad :: proc(b: ^strings.Builder, n: int) {
	for _ in 0 ..< n {
		strings.write_byte(b, ' ')
	}
}

write_cell :: proc(b: ^strings.Builder, text: string, width: int, left: bool) {
	v, n := fit(text, width)
	if !left { pad(b, width-n) }
	strings.write_string(b, v)
	if left { pad(b, width-n) }
}

trend :: proc(h: ^model.History, width: int) -> string {
	// Two consecutive measurements share one braille cell. The newest is at right.
	dots := [2][5]rune{{0, 0x40, 0x44, 0x46, 0x47}, {0, 0x80, 0xa0, 0xb0, 0xb8}}
	values := h.values[max(0, h.len-2*width):h.len]
	peak: i64
	for v in values {
		peak = max(peak, v)
	}
	b := strings.builder_make(context.temp_allocator)
	for col in 0 ..< width {
		glyph := rune(0x2800)
		for side in 0 ..< 2 {
			i := 2*col + side - (2*width-len(values))
			if i >= 0 {
				level := 1
				if peak > 0 {
					level += int(3*f64(values[i])/f64(peak) + 0.5)
				}
				glyph |= dots[side][level]
			}
		}
		strings.write_rune(&b, glyph)
	}
	return strings.to_string(b)
}

// Add complete fields so resizing never cuts off the unit of a measurement.
add_field :: proc(b: ^strings.Builder, width: int, field: string) -> bool {
	_, _, used := utf8.grapheme_count(strings.to_string(b^))
	_, _, size := utf8.grapheme_count(field)
	gap := 2 if used > 0 else 0
	if used + gap + size > width {
		return false
	}
	pad(b, gap)
	strings.write_string(b, field)
	return true
}
