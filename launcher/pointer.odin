package launcher

// A press on a game or a setting held this long, in ms, and moved less than
// a text line, opens its action list (Action.Actions): a touch screen's
// route to what keys do.
LONG_PRESS :: 500

// Nothing pressed for this long, in ms, and the selected item stops turning,
// the next time it faces front, and the icons with it: an open launcher then
// draws nothing.
REST_AFTER :: 60_000

// A finger or the mouse on the picture.
Press :: struct {
	down:     bool, // a press not yet long (LONG_PRESS)
	at:       u64, // its start, ms
	x, y:     int, // its point in the picture
	drag_y:   int, // where the last row a finger dragged the grid by began
	dragging: bool, // the press moves the grid now
}

// The time is ms, on any clock that only goes forward: set what stands and what
// turns by it. Each frame, before draw.
clock :: proc(l: ^State, ms: u64) {
	l.vblank = ms / PAL_VBLANK_MS
	if ms - min(l.input_at, ms) > REST_AFTER {
		if !l.rest && icon_spin(l.vblank - min(l.turn_from, l.vblank)) % (SPIN_STEPS / 2) == 0 {
			l.rest = true
		}
	} else if l.rest {
		l.rest, l.turn_from = false, l.vblank
	}
}

// The left button or a finger down at picture point (x, y), clicks 2 for the
// second of a double click. The action to apply next (step), and before it what
// the host must do.
pointer_down :: proc(l: ^State, x, y, clicks: int, ms: u64) -> (a: Action, cmd: Command) {
	l.press = {}
	if l.popup != .None {
		// A tap picks a row; off the rows it closes the popup.
		i := popup_at(l, x, y)
		if i < 0 {
			return .Back, .None
		}
		l.popup_row = i
		return .Ok, .None
	}
	r := row_at(l, x, y) if l.screen == .Settings else block_at(l, x, y)
	if r < 0 {
		if a = foot_at(l, x, y); a != .None {
			return
		}
		// The blank disc answers when the finger is lifted, and anywhere
		// else a drag moves the grid all the same.
		l.press = {l.screen == .List, ms, x, y, y, false}
		return
	}
	again := r == (l.row if l.screen == .Settings else l.game)
	if l.screen == .Settings {
		l.row = r
	} else {
		cmd = select_row(l, r)
	}
	if again && clicks >= 2 {
		return .Ok, cmd
	}
	l.press = {true, ms, x, y, y, false}
	return
}

pointer_up :: proc(l: ^State) -> Action {
	p := l.press
	l.press = {}
	if p.down && !p.dragging && l.popup == .None && insert_at(l, p.x, p.y) {
		l.insert = true
		return .Ok
	}
	return .None
}

// The pointer moved to (x, y) while down.
pointer_move :: proc(l: ^State, x, y: int) -> Action {
	p := &l.press
	if p.down && max(abs(x - p.x), abs(y - p.y)) >= l.layout.line {
		p.down, p.dragging = false, l.screen == .List && l.popup == .None
	}
	if p.dragging {
		// A row for each half a row dragged: the grid follows the finger.
		half := max(l.layout.row_pitch / 2, 1)
		if y - p.drag_y >= half {
			p.drag_y += half
			return .Scroll_Up
		}
		if p.drag_y - y >= half {
			p.drag_y -= half
			return .Scroll_Down
		}
	}
	return .None
}

// How long until a press still down is a long one, ms; -1 for none.
press_wait :: proc(l: ^State, ms: u64) -> int {
	if !l.press.down {
		return -1
	}
	return max(LONG_PRESS - int(ms - min(l.press.at, ms)), 0)
}

// A press held LONG_PRESS (press_wait gives 0): the action list of the game or
// setting it is still on, which the press selected; None when the screen has
// changed.
press_long :: proc(l: ^State) -> Action {
	p := l.press
	l.press.down = false
	r := row_at(l, p.x, p.y) if l.screen == .Settings else block_at(l, p.x, p.y)
	if l.popup != .None || p.dragging || r < 0 || r != (l.row if l.screen == .Settings else l.game) {
		return .None
	}
	return .Actions
}
