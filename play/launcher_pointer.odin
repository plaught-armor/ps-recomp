#+build !wasi
// The mouse and touch on the launcher, at picture points: the window
// (launcher_window.odin) makes each SDL event a Pointer_Event, and
// launcher_pointer turns it into an Action as a key would. Every hit test
// asks the one layout: launcher_block_at and launcher_row_at for the grid and
// the settings rows, launcher_arrows for the selected row's < and >, and
// launcher_buttons for the footer, whose hints are buttons.
//
// A click, or a tap, acts on its release over what it pressed: on a block
// or a row it selects it, and on the selected one plays the disc or takes
// the setting's next choice; on < or > it changes the setting; on a footer
// button it does the button's action. A right click is Back, the wheel moves
// a row. A finger dragged past a tap's slop scrolls the grid, its rows
// following the finger and snapping to a row when it lifts, and selects
// nothing.
package play

import "ps:core"

// What a point is over.
Target_Kind :: enum u8 {
	None,
	Block, // a grid block: index, its game
	Row, // a settings row: index
	Less, // the selected settings row's <: the previous choice
	More, // its >: the next choice
	Button, // a footer button: action
}

Target :: struct {
	kind:   Target_Kind,
	index:  int,
	action: Action,
}

Pointer_Kind :: enum u8 {
	Move, // the mouse or a finger moved
	Press, // the left button or a finger went down
	Release, // and came up
	Back, // the right button went down
	Wheel, // wheel rows: up when more than 0
	Leave, // the mouse left the window
}

// One mouse or finger event at picture point (x, y).
Pointer_Event :: struct {
	kind:   Pointer_Kind,
	x, y:   int,
	touch:  bool, // a finger's, not the mouse's
	finger: i64, // which finger
	wheel:  int,
}

// The finger on the window, from its Press to its Release; a second one is
// ignored.
Touch :: struct {
	finger:   i64,
	x0, y0:   int, // where it went down
	top0:     int, // l.top then
	dragging: bool, // past the slop: it scrolls, and selects nothing
}

// Where the selected settings row draws its < and > (the left of each), the
// value between them: the < a character past the label column, the > at the
// row's right end.
launcher_arrows :: proc(l: ^Launcher) -> (less, more: int) {
	lo := l.layout
	step := core.FONT_GLYPH * lo.scale
	cols := lo.wide_w / step
	return lo.margin + lo.scale + LABEL_W * step, lo.margin + lo.scale + (cols - 2) * step
}

// What picture point (x, y) is over: a footer button, else on the settings
// screen the selected row's < or > (two characters each side of it) or a
// row, else a grid block.
launcher_target_at :: proc(l: ^Launcher, x, y: int) -> Target {
	b, n := launcher_buttons(l)
	for i in 0 ..< n {
		if x >= b[i].hit_x && x < b[i].hit_x + b[i].hit_w && y >= b[i].hit_y && y < b[i].hit_y + b[i].hit_h {
			return {kind = .Button, action = b[i].action}
		}
	}
	if l.screen == .Settings {
		r := launcher_row_at(l, x, y)
		if r < 0 {
			return {}
		}
		if r == l.row {
			step := core.FONT_GLYPH * l.layout.scale
			less, more := launcher_arrows(l)
			if x >= less - step && x < less + 2 * step {
				return {kind = .Less, index = r}
			}
			if x >= more - step {
				return {kind = .More, index = r}
			}
		}
		return {kind = .Row, index = r}
	}
	if i := launcher_block_at(l, x, y); i >= 0 {
		return {kind = .Block, index = i}
	}
	return {}
}

// What the mouse is over, None with no mouse on the window: the hover look.
launcher_hover :: proc(l: ^Launcher) -> Target {
	p, ok := l.mouse.?
	return launcher_target_at(l, p.x, p.y) if ok else {}
}

// Apply pointer event e; the action it makes, for launcher_step.
launcher_pointer :: proc(l: ^Launcher, e: Pointer_Event) -> Action {
	switch e.kind {
	case .Leave:
		l.mouse = nil
	case .Back:
		return .Back
	case .Wheel:
		if e.wheel > 0 {
			return .Up
		}
		if e.wheel < 0 {
			return .Down
		}
	case .Move:
		if !e.touch {
			l.mouse = [2]int{e.x, e.y}
		} else {
			touch_move(l, e)
		}
	case .Press:
		if e.touch {
			if _, down := l.touch.?; down {
				return .None
			}
			// A finger has no hover; a mouse left on the window would show one.
			l.touch, l.mouse = Touch{finger = e.finger, x0 = e.x, y0 = e.y, top0 = l.top}, nil
		} else {
			l.mouse = [2]int{e.x, e.y}
		}
		l.press = launcher_target_at(l, e.x, e.y)
	case .Release:
		t, down := l.touch.?
		if e.touch && (!down || t.finger != e.finger) {
			// A second finger's.
			return .None
		}
		was := l.press
		l.press = {}
		if e.touch {
			l.touch = nil
			if t.dragging {
				// Snap to the nearer row.
				if l.top + 1 < len(l.grid) && 2 * l.scroll >= row_y(l, l.top + 1) - row_y(l, l.top) {
					l.top += 1
				}
				l.scroll = 0
				grid_clamp(l)
				return .None
			}
		}
		if was.kind != .None && launcher_target_at(l, e.x, e.y) == was {
			return target_act(l, was)
		}
	}
	return .None
}

// A finger moved: past the slop (a line) it drags, and on the list the grid
// follows it, within its rows.
@(private = "file")
touch_move :: proc(l: ^Launcher, e: Pointer_Event) {
	t, down := &l.touch.?
	if !down || t.finger != e.finger {
		return
	}
	lo := l.layout
	dy := e.y - t.y0
	if !t.dragging {
		if max(abs(e.x - t.x0), abs(dy)) < lo.line {
			return
		}
		t.dragging = true
		l.press = {}
	}
	if l.screen != .List {
		return
	}
	if len(l.grid) == 0 {
		return
	}
	at := clamp(row_y(l, clamp(t.top0, 0, len(l.grid) - 1)) - dy, 0, grid_most(l))
	l.top, l.scroll = row_at_y(l, at)
}

// A click or tap released on what it pressed.
@(private = "file")
target_act :: proc(l: ^Launcher, t: Target) -> Action {
	switch t.kind {
	case .None:
	case .Block:
		if t.index == l.game {
			return .Ok
		}
		launcher_select_row(l, t.index)
	case .Row:
		if t.index == l.row {
			return .Ok
		}
		l.row = t.index
	case .Less:
		return .Left
	case .More:
		return .Right
	case .Button:
		return t.action
	}
	return .None
}
