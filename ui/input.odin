#+private
package ui

import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

@(private="file")
set_sort :: proc(ui: ^State, col: Column) {
	if col == .Trend { return }
	if ui.sort.key == col {
		ui.sort.descending = !ui.sort.descending
	} else {
		ui.sort = {col, col != .Name}
	}
}

@(private="file")
cycle_sort :: proc(ui: ^State) {
	columns := ui.layout[:]
	start := -1
	for slot, i in columns {
		if slot.column == ui.sort.key { start = i }
	}
	for i in 1 ..= len(columns) {
		col := columns[(start+i)%len(columns)].column
		if col != .Trend {
			set_sort(ui, col)
			return
		}
	}
}

@(private="file")
mouse :: proc(ui: ^State, event: string) {
	fields := event
	coords: [3]int
	for &coord in coords {
		token, _ := strings.split_by_byte_iterator(&fields, ';')
		n, ok := strconv.parse_int(token, 10)
		if !ok || n < 0 { return }
		coord = n
	}
	button, x, y := coords[0], coords[1], coords[2]
	switch button {
	case 64: ui.selected -= 3
	case 65: ui.selected += 3
	case 0:
		if y == ui.header {
			for slot in ui.layout {
				if x <= slot.width {
					set_sort(ui, slot.column)
					return
				}
				x -= slot.width+1
			}
		} else if y > ui.header && y <= ui.header+ui.page && y-ui.header+ui.scroll <= ui.count {
			ui.selected = ui.scroll + y-ui.header-1
		}
	}
}

// A read can contain multiple keys, CSI cursor keys or an SGR mouse report.
@(private="file")
next_key :: proc(text: ^string) -> string {
	s := text^
	_, n := utf8.decode_rune(s)
	if len(s) >= 3 && s[0] == 27 && (s[1] == '[' || s[1] == 'O') {
		for i := 2; i < len(s); i += 1 {
			if s[i] >= 0x40 && s[i] <= 0x7e {
				n = i+1
				break
			}
		}
	}
	text^ = s[n:]
	return s[:n]
}

handle_input :: proc(ui: ^State, input: string) -> bool {
	rest := input
	for rest != "" {
		key := next_key(&rest)
		if key == "\x03" { return false }
		if ui.editing {
			switch key {
			case "\x1b":
				clear(&ui.filter)
				ui.editing = false
			case "\r", "\n": ui.editing = false
			case "\x7f", "\b":
				for len(ui.filter) > 0 {
					if pop(&ui.filter) & 0xc0 != 0x80 { break }
				}
			case:
				if key[0] >= 32 && len(ui.filter)+len(key) <= cap(ui.filter) {
					append(&ui.filter, ..transmute([]u8)key)
				}
			}
			ui.selected, ui.scroll = 0, 0
			continue
		}
		switch key {
		case "q": return false
		case "\x1b":
			if ui.detail {
				ui.detail = false
			} else if len(ui.filter) > 0 {
				clear(&ui.filter)
				ui.selected = 0
			} else {
				return false
			}
		case "j", "\x1b[B", "\x1bOB": ui.selected += 1
		case "k", "\x1b[A", "\x1bOA": ui.selected -= 1
		case "\x1b[5~", "\x15": ui.selected -= ui.page
		case "\x1b[6~", "\x04": ui.selected += ui.page
		case "g", "\x1b[H", "\x1bOH": ui.selected = 0
		case "G", "\x1b[F", "\x1bOF": ui.selected = ui.count-1
		case "s": cycle_sort(ui)
		case "r": ui.sort.descending = !ui.sort.descending
		case "t":
			ui.threads = !ui.threads
			ui.selected, ui.scroll = 0, 0
		case " ": ui.paused = !ui.paused
		case "/": ui.editing = true
		case "\r", "\n": ui.detail = !ui.detail
		case "+", "=": ui.interval_ms = min(3_600_000, ui.interval_ms*2)
		case "-": ui.interval_ms = max(100, ui.interval_ms/2)
		case:
			if strings.has_prefix(key, "\x1b[<") && strings.has_suffix(key, "M") {
				mouse(ui, key[3:len(key)-1])
			}
		}
		ui.selected = clamp(ui.selected, 0, max(0, ui.count-1))
	}
	return true
}
