package launcher

import "core:strings"

// What is open over the screen: nothing, the action list (Options, or a long
// press), a question, what is on the memory cards, or the host's own panel.
// While one is open, every action but Quit goes to it (popup_step): Up and Down
// move, Ok picks, Back closes.
Popup :: enum {
	None,
	Actions,
	Confirm, // before Remove
	Restart, // before Start over
	Saves,
	Host, // State.panel
}

// A popup's row; each but the host's picks an action step already does.
Popup_Item :: enum {
	Host, // one of the host's rows
	Start_Over, // list: Restart first
	Settings, // list: Menu
	All_Settings, // list: Menu, then Menu again for the all discs scope
	Export, // list: Export
	Remove, // list: Confirm first, when Remove would remove
	Clear, // settings: Remove
	Scope, // settings: Menu
	Library, // settings: Back
	Keep, // a question: close
	Remove_Yes, // Confirm: Remove
	Restart_Yes,
	Insert, // Add
	Close,
}

POPUP_SETTINGS := [?]Popup_Item{.Clear, .Scope, .Library}
// Keep first: the row a key's Ok picks at once changes nothing.
POPUP_CONFIRM := [?]Popup_Item{.Keep, .Remove_Yes}
POPUP_RESTART := [?]Popup_Item{.Keep, .Restart_Yes}

Row_Flag :: enum {
	Bad, // it removes or stops something
	Off, // it cannot be chosen
	Yes_No, // its value is one of two
	Sides, // left and right change it
	First, // chosen when the panel opens
}

// A row of a panel: item, or the host's own by id.
Row :: struct {
	item:         Popup_Item,
	id:           int,
	label, value: string,
	flags:        bit_set[Row_Flag],
}

// A panel's words: a heading, the game or what else it is for, and paragraphs
// (one with a tab has what follows it at the right).
Panel :: struct {
	heading, of: string,
	lines:       []string,
	rows:        []Row,
}

@(private = "file")
popup_label :: proc(l: ^State, item: Popup_Item) -> string {
	switch item {
	case .Host:
	case .Start_Over, .Restart_Yes:
		return "Start over"
	case .Settings:
		return "Settings"
	case .All_Settings:
		return "Settings for all discs"
	case .Export:
		return "Export"
	case .Remove:
		return "Remove this disc"
	case .Clear:
		return "Clear this setting"
	case .Scope:
		return "Settings for all discs" if l.scope == .Disc else "Settings for this disc"
	case .Library:
		return "Back to the library"
	case .Keep:
		return "Keep" if l.popup == .Confirm else "Back"
	case .Remove_Yes:
		return "Remove"
	case .Insert:
		return "Insert a disc"
	case .Close:
		return "Back"
	}
	return ""
}

// The open popup's rows, none when no popup is open, in temp memory.
popup_items :: proc(l: ^State) -> []Popup_Item {
	out := make([dynamic]Popup_Item, 0, 12, context.temp_allocator)
	switch l.popup {
	case .None:
		return nil
	case .Confirm:
		return POPUP_CONFIRM[:]
	case .Restart:
		return POPUP_RESTART[:]
	case .Saves, .Host:
		append(&out, Popup_Item.Close)
		return out[:]
	case .Actions:
		if l.screen == .Settings {
			return POPUP_SETTINGS[:]
		}
	}
	// The chosen disc's: a missing one can only go.
	if len(l.about) > 0 {
		d := l.about[l.sel]
		if !d.missing {
			if d.resumes {
				append(&out, Popup_Item.Start_Over)
			}
			if .Settings in l.can {
				append(&out, Popup_Item.Settings)
			}
			if .All_Settings in l.can {
				append(&out, Popup_Item.All_Settings)
			}
			if .Export in l.can {
				append(&out, Popup_Item.Export)
			}
		}
		if d.removable {
			append(&out, Popup_Item.Remove)
		}
	}
	if .Pick in l.can {
		append(&out, Popup_Item.Insert)
	}
	for _ in l.extra {
		append(&out, Popup_Item.Host)
	}
	append(&out, Popup_Item.Close)
	return out[:]
}

// The open popup's words and rows, in temp memory.
popup_panel :: proc(l: ^State) -> (p: Panel) {
	if l.popup == .Host {
		p = l.panel
		if len(p.rows) == 0 {
			p.rows = make([]Row, 1, context.temp_allocator)
			p.rows[0] = {item = .Close, label = popup_label(l, .Close)}
		}
		return
	}
	items := popup_items(l)
	p.rows = make([]Row, len(items), context.temp_allocator)
	extra := 0
	for item, i in items {
		if item == .Host {
			p.rows[i] = l.extra[extra]
			extra += 1
			continue
		}
		p.rows[i] = {item = item, label = popup_label(l, item)}
		if item == .Remove || item == .Remove_Yes {
			p.rows[i].flags = {.Bad}
		}
	}
	if len(l.games) > 0 {
		p.of = l.games[l.game].title
	}
	one :: proc(line: string) -> []string {
		lines := make([]string, 1, context.temp_allocator)
		lines[0] = line
		return lines
	}
	switch l.popup {
	case .None, .Host:
	case .Actions:
		p.heading = "Options"
		if l.screen == .Settings && l.row < len(l.rows) {
			p.heading, p.of = l.rows[l.row].label, "All discs" if l.scope == .Global else p.of
		}
	case .Confirm:
		p.heading = "Remove this disc?"
		p.lines = one("The copy of the disc kept here is deleted. The saves are kept." if l.about[l.sel].copied else "Its saves are kept." if l.about[l.sel].missing else "The disc image and the saves are kept.")
	case .Restart:
		p.heading = "Start over?"
		p.lines = one("The place you left is let go. The saves are kept.")
	case .Saves:
		p.heading = "Saves"
		p.lines = l.card_lines
	}
	return
}

@(private)
popup_open :: proc(l: ^State, p: Popup) {
	l.popup, l.popup_row, l.popup_y = p, 0, 0
}

// Open the host's own panel p, whose strings stay the host's, over whatever
// shows; given again while it is open, the chosen row stays, by its id. nil
// closes it.
panel_show :: proc(l: ^State, p: ^Panel) {
	if p == nil {
		if l.popup == .Host {
			l.popup, l.panel = .None, {}
		}
		return
	}
	was, again := 0, l.popup == .Host && l.popup_row < len(l.panel.rows)
	if again {
		was = l.panel.rows[l.popup_row].id
	} else {
		popup_open(l, .Host)
	}
	l.panel = p^
	at := -1
	for r, i in p.rows {
		if .Off not_in r.flags && (r.id == was if again else .First in r.flags) {
			at = i
			break
		}
	}
	if at < 0 {
		at = popup_next(p.rows, clamp(l.popup_row, 0, max(len(p.rows) - 1, 0)) - 1, 1, true)
	}
	l.popup_row = max(at, 0)
	if again {
		popup_visible(l)
	}
}

// Choose the row of the open popup whose id the host gave as id.
panel_choose :: proc(l: ^State, id: int) {
	for r, i in popup_panel(l).rows {
		if r.item == .Host && r.id == id && .Off not_in r.flags {
			l.popup_row = i
			popup_visible(l)
			return
		}
	}
}

// The row after i by d (-1 or 1) that can be chosen, round when `round`; -1 for
// none.
@(private = "file")
popup_next :: proc(rows: []Row, i, d: int, round: bool) -> int {
	n := len(rows)
	for k in 1 ..= n {
		j := i + d * k
		if round {
			j = (j % n + n) % n
		}
		if j < 0 || j >= n {
			return -1
		}
		if .Off not_in rows[j].flags {
			return j
		}
	}
	return -1
}

// Apply action a to the open popup.
@(private)
popup_step :: proc(l: ^State, a: Action) -> Command {
	rows := popup_panel(l).rows
	#partial switch a {
	case .Up, .Down, .Page_Up, .Page_Down:
		d := -1 if a == .Up || a == .Page_Up else 1
		b := popup_box(l)
		if b.full <= b.view {
			if a == .Up || a == .Down {
				l.popup_row = max(popup_next(rows, l.popup_row, d, true), 0)
			}
			break
		}
		// More than fits: first what is between is read, then the next row.
		page := b.view / 2
		if !popup_shows(l) {
			popup_scroll(l, d * page)
			break
		}
		to := popup_next(rows, l.popup_row, d, false)
		top := b.text + to * b.item_h - l.popup_y
		if to >= 0 && (a == .Up || a == .Down) && (top + b.item_h <= b.view + page if d > 0 else top >= -page) {
			l.popup_row = to
			popup_visible(l)
		} else {
			popup_scroll(l, d * page)
		}
	case .Left, .Right, .Ok:
		if !popup_shows(l) {
			popup_visible(l)
			break
		}
		row := rows[clamp(l.popup_row, 0, len(rows) - 1)]
		if row.item == .Host {
			if .Off in row.flags || a != .Ok && .Sides not_in row.flags {
				break
			}
			l.picked, l.turn = row.id, 0 if a == .Ok else -1 if a == .Left else 1
			if l.popup != .Host {
				l.popup = .None
			}
			return .Row
		}
		if a == .Ok {
			was := l.popup
			l.popup = .None
			if was == .Host {
				return .Closed
			}
			return popup_pick(l, row.item)
		}
	case .Back:
		was := l.popup
		l.popup = .None
		return .Closed if was == .Host else .None
	}
	return .None
}

// Scroll a popup that does not fit by dy pixels.
@(private)
popup_scroll :: proc(l: ^State, dy: int) {
	b := popup_box(l)
	l.popup_y = clamp(l.popup_y + dy, 0, max(b.full - b.view, 0))
}

// Whether its chosen row does.
@(private = "file")
popup_shows :: proc(l: ^State) -> bool {
	b := popup_box(l)
	y := b.item_y + l.popup_row * b.item_h
	return b.full <= b.view || y >= b.view_y && y + b.item_h <= b.view_y + b.view
}

// Scroll it so that its chosen row shows.
@(private = "file")
popup_visible :: proc(l: ^State) {
	b := popup_box(l)
	top := b.text + l.popup_row * b.item_h
	if l.popup_row == 0 && top + b.item_h <= b.view {
		top = 0 // the words over the first row too
	}
	l.popup_y = clamp(l.popup_y, max(b.text + (l.popup_row + 1) * b.item_h - b.view, 0), max(top, 0)) if b.full > b.view else 0
}

// Do what row item picks, the popup closed: the action step does for its keys,
// but Remove, which asks first when it would remove.
@(private = "file")
popup_pick :: proc(l: ^State, item: Popup_Item) -> Command {
	switch item {
	case .Start_Over:
		popup_open(l, .Restart)
	case .Restart_Yes:
		return .Restart
	case .Settings, .Scope:
		return step(l, .Menu)
	case .All_Settings:
		// A missing disc's Menu says so and stays on the list.
		cmd := step(l, .Menu)
		if l.screen == .Settings {
			cmd = step(l, .Menu)
		}
		return cmd
	case .Export:
		return step(l, .Export)
	case .Remove:
		if len(l.about) > 0 && l.about[l.sel].removable {
			popup_open(l, .Confirm)
			return .None
		}
		return step(l, .Remove) // it says why not
	case .Remove_Yes:
		return .Remove
	case .Clear:
		return step(l, .Remove)
	case .Library:
		return step(l, .Back)
	case .Insert:
		return .Add
	case .Host, .Keep, .Close:
	}
	return .None
}

// The popup's panel, centred: a heading, what it is for, then paragraphs and a
// row for each choice, which scroll together when they are too high.
Popup_Box :: struct {
	r:              Rect,
	view_y, view:   int, // where what scrolls shows
	full:           int, // how high all of it is
	text:           int, // the paragraphs' part of it
	item_y, item_h: int, // the first row's top on the picture, as scrolled
}

popup_box :: proc(l: ^State) -> (b: Popup_Box) {
	lo := l.layout
	p := popup_panel(l)
	pad := pt(lo, 18)
	b.r.w = min(pt(lo, 480), lo.w - 2 * pt(lo, 22))
	lines := 0
	for line in p.lines {
		lines += len(popup_wrap(lo, line, f32(b.r.w - 2 * pad)))
	}
	head := pad + int(lo.heading * 1.25 + lo.small * 1.6)
	b.text = lines * int(lo.body * 1.45)
	for _, i in p.lines {
		b.text += popup_gap(lo, p.lines, i)
	}
	if lines > 0 {
		b.text += pt(lo, 6)
	}
	n := max(len(p.rows), 1)
	room := lo.h - l.inset[0] - l.inset[2]
	most := room - 2 * pt(lo, 8) - head - pad / 2
	b.item_h = clamp((most - b.text) / n, 1, pt(lo, 48))
	if b.item_h < pt(lo, 36) {
		// Rows too low for a finger: whole ones, and scroll.
		b.item_h = pt(lo, 48)
	}
	b.full = b.text + n * b.item_h
	b.view = min(b.full, max(most, 1))
	b.r.h = head + b.view + pad / 2
	b.r.x, b.r.y = (lo.w - b.r.w) / 2, l.inset[0] + max((room - b.r.h) / 2, 0)
	b.view_y = b.r.y + head
	b.item_y = b.view_y + b.text - (l.popup_y if b.full > b.view else 0)
	return
}

// line on as many lines as it needs, w wide; one with a tab on one.
@(private = "file")
popup_wrap :: proc(lo: Layout, line: string, w: f32) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	if strings.index_byte(line, '\t') >= 0 {
		append(&out, line)
		return out[:]
	}
	first, rest := title_line(line, lo.body, w)
	append(&out, first)
	for rest != "" {
		first, rest = title_line(rest, lo.body, w)
		append(&out, first)
	}
	return out[:]
}

// The room after line i: some between paragraphs, none between lines with a tab.
@(private = "file")
popup_gap :: proc(lo: Layout, lines: []string, i: int) -> int {
	if i + 1 >= len(lines) || strings.index_byte(lines[i], '\t') >= 0 && strings.index_byte(lines[i + 1], '\t') >= 0 {
		return 0
	}
	return int(lo.body * 0.5)
}

// The open popup's row at picture point (x, y), or -1: no popup, or a
// point off its rows.
popup_at :: proc(l: ^State, x, y: int) -> int {
	if l.popup == .None {
		return -1
	}
	b := popup_box(l)
	if x < b.r.x || x >= b.r.x + b.r.w || y < b.item_y || y < b.view_y || b.full > b.view && y >= b.view_y + b.view {
		return -1
	}
	i := (y - b.item_y) / b.item_h
	return i if i < len(popup_panel(l).rows) else -1
}

// The key a popup's row has of its own.
@(private = "file")
popup_key :: proc(item: Popup_Item) -> Prompt {
	#partial switch item {
	case .Settings, .Scope:
		return .Tab
	case .Export:
		return .Key_X
	case .Remove, .Clear:
		return .Del
	case .Close, .Keep:
		return .Esc
	}
	return .None
}

@(private)
draw_popup :: proc(l: ^State, cv: Canvas) {
	lo := l.layout
	b := popup_box(l)
	p := popup_panel(l)
	paint_fill(cv, {0, 0, lo.w, lo.h}, .Black, 0.65)
	draw_panel(lo, cv, b.r)
	pad := f32(pt(lo, 18))
	x, w := f32(b.r.x) + pad, f32(b.r.w) - 2 * pad
	y := f32(b.r.y) + pad + lo.heading * 0.85
	paint_text(cv, letters_fit(p.heading, lo.heading, w), x, int(y), lo.heading, .Title)
	y += lo.small * 1.5
	paint_text(cv, letters_fit(p.of, lo.small, w), x, int(y), lo.small, .Soft)
	y += lo.body * 1.7
	// What scrolls: on a canvas that ends where it does.
	cv, item_y := cv, b.item_y
	if b.full > b.view {
		cv.px, cv.h = cv.px[b.view_y * cv.w:], b.view
		y -= f32(b.view_y + l.popup_y)
		item_y -= b.view_y
	}
	for whole, i in p.lines {
		for line in popup_wrap(lo, whole, w) {
			// A tab: what follows it is at the right.
			if tab := strings.index_byte(line, '\t'); tab >= 0 {
				right := line[tab + 1:]
				paint_text(cv, line[:tab], x, int(y), lo.body, .Text)
				paint_text(cv, right, x + w - letters_width(right, lo.body), int(y), lo.body, .Soft)
			} else {
				paint_text(cv, line, x, int(y), lo.body, .Text)
			}
			y += lo.body * 1.45
		}
		y += f32(popup_gap(lo, p.lines, i))
	}
	for item, i in p.rows {
		row := Rect{b.r.x + pt(lo, 1), item_y + i * b.item_h, b.r.w - 2 * pt(lo, 1), b.item_h}
		if row.y >= cv.h || row.y + row.h <= 0 {
			continue
		}
		if i == l.popup_row {
			draw_chosen(lo, cv, row)
		} else if i > 0 && i != l.popup_row + 1 {
			paint_fill(cv, {b.r.x + int(pad), row.y, b.r.w - 2 * int(pad), max(int(lo.u), 1)}, .White, 0.1)
		}
		base := row.y + int(f32(row.h) / 2 + lo.body * 0.36)
		// The key that does the same without the list, for a keyboard.
		if key := popup_key(item.item); key != .None && foot_device(l) == .Keyboard {
			kw := prompt_width(key, .Keyboard, lo.u, lo.small)
			draw_prompt(cv, lo, key, .Keyboard, x + w - kw / 2, f32(row.y) + f32(row.h) / 2, kw)
		}
		off := .Off in item.flags
		c := Color.Bad if .Bad in item.flags else .Soft if off else .Text
		alpha: f32 = 0.75 if off else 1
		vw: f32
		if item.value != "" {
			value := letters_fit(item.value, lo.body, w * 0.6)
			vw = letters_width(value, lo.body) + 14 * lo.u
			paint_text(cv, value, x + w - vw + 14 * lo.u, base, lo.body, .Soft, alpha = alpha)
		}
		paint_text(cv, letters_fit(item.label, lo.body, w - vw), x, base, lo.body, c, alpha = alpha)
	}
	if b.full > b.view {
		// Where what shows is among all.
		bar := Rect{b.r.x + b.r.w - pt(lo, 7), 0, max(pt(lo, 3), 2), cv.h}
		paint_box(cv, bar, f32(bar.w) / 2, .Black, .Black, 0.35)
		bar.y, bar.h = cv.h * l.popup_y / b.full, cv.h * b.view / b.full
		paint_box(cv, bar, f32(bar.w) / 2, .White, .White, 0.75)
	}
}
