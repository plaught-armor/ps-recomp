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

import "core:unicode/utf8"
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

// A footer button: the box its label is drawn in, and the wider rectangle
// that takes a point, every one from the line above the footer to the
// picture's bottom and meeting its neighbours, so a finger finds it.
Button :: struct {
	action:       Action,
	label:        string,
	box_x, box_y: int,
	box_w, box_h: int,
	hit_x, hit_y: int,
	hit_w, hit_h: int,
}

// When a hint shows.
Hint_When :: enum u8 {
	Always,
	Set, // the selected game has more than one disc
	Present, // the selected disc's image is there
	Missing, // it is missing
	Disc_Scope, // the settings are the disc's
	Global_Scope, // they are every disc's
}

// A footer button's action, its label with the keys that do it, its label
// when the footer is too narrow for every long one, and when it shows.
Hint :: struct {
	action:      Action,
	long, short: string,
	when_:       Hint_When,
}

// The list screen's buttons and the settings screen's, left to right. Too
// narrow a footer shortens them from the left.
@(rodata)
LIST_HINTS := [?]Hint {
	{.Page_Up, "PgUp/L2 page", "PgUp", .Always},
	{.Page_Down, "PgDn/R2 page", "PgDn", .Always},
	{.Prev_Disc, "[/L1 disc", "[ disc", .Set},
	{.Next_Disc, "]/R1 disc", "disc ]", .Set},
	{.Ok, "Enter/A play", "play", .Always},
	{.Menu, "Tab/X settings", "settings", .Present},
	{.Export, "X/Y export", "export", .Present},
	{.Remove, "Del/Y remove", "remove", .Missing},
}

@(rodata)
SETTINGS_HINTS := [?]Hint {
	{.Page_Up, "PgUp/L2 page", "PgUp", .Always},
	{.Page_Down, "PgDn/R2 page", "PgDn", .Always},
	{.Remove, "Del/Y clear", "clear", .Always},
	{.Menu, "Tab/X all discs", "all discs", .Disc_Scope},
	{.Menu, "Tab/X this disc", "this disc", .Global_Scope},
	{.Launch, "Start play", "play", .Always},
	{.Back, "Esc/B back", "back", .Always},
}

MAX_BUTTONS :: max(len(LIST_HINTS), len(SETTINGS_HINTS))

// The footer's buttons on l's screen, right-aligned at the right margin,
// one character apart; none with an empty library.
launcher_buttons :: proc(l: ^Launcher) -> (b: [MAX_BUTTONS]Button, n: int) {
	if len(l.discs) == 0 {
		return
	}
	lo := l.layout
	s, step := lo.scale, core.FONT_GLYPH * lo.scale
	pad := 2 * s
	hints := LIST_HINTS[:] if l.screen == .List else SETTINGS_HINTS[:]
	shown: [MAX_BUTTONS]Hint
	k := 0
	for h in hints {
		if hint_shows(l, h.when_) {
			shown[k], k = h, k + 1
		}
	}
	labels: [MAX_BUTTONS]string
	for i in 0 ..< k {
		labels[i] = shown[i].long
	}
	// Shorten from the left until every button fits the width.
	for i in 0 ..= k {
		width := (k - 1) * step
		for j in 0 ..< k {
			width += utf8.rune_count_in_string(labels[j]) * step + s + 2 * pad
		}
		if width <= lo.wide_w || i == k {
			break
		}
		labels[i] = shown[i].short
	}
	x := lo.w - lo.margin
	for i := k - 1; i >= 0; i -= 1 {
		w := utf8.rune_count_in_string(labels[i]) * step + s + 2 * pad
		x -= w
		b[i] = Button {
			action = shown[i].action,
			label  = labels[i],
			box_x  = x,
			box_y  = lo.footer_y - pad,
			box_w  = w,
			box_h  = step + s + 2 * pad,
			hit_x  = x - step / 2,
			hit_y  = lo.footer_y - lo.line,
			hit_w  = w + step,
			hit_h  = lo.h - (lo.footer_y - lo.line),
		}
		x -= step
	}
	return b, k
}

@(private = "file")
hint_shows :: proc(l: ^Launcher, w: Hint_When) -> bool {
	missing := l.discs[l.sel].missing
	switch w {
	case .Always:
		return true
	case .Set:
		return len(l.games[l.game].discs) > 1
	case .Present:
		return !missing
	case .Missing:
		return missing
	case .Disc_Scope:
		return l.scope == .Disc
	case .Global_Scope:
		return l.scope == .Global
	}
	return false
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
				pitch := max(l.layout.row_pitch, 1)
				l.top, l.scroll = (l.top * pitch + l.scroll + pitch / 2) / pitch, 0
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
	pitch, cols := max(lo.row_pitch, 1), max(lo.cols, 1)
	most := max((len(l.games) + cols - 1) / cols - lo.grid_rows, 0) * pitch
	at := clamp(t.top0 * pitch - dy, 0, most)
	l.top, l.scroll = at / pitch, at % pitch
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
