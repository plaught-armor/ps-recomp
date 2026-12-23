package launcher

import "core:strings"

// What the picture says and what can be pressed on it, for a host whose own
// controls a screen reader or a keyboard's focus needs.

Word_Kind :: enum {
	Heading,
	Text,
	Button,
	Game,
	Row,
	Disc, // the blank disc
}

Word_Flag :: enum {
	Chosen,
	Off,
	On, // a Yes_No row's value is its second, "On"
	Bad,
}

Word :: struct {
	kind:  Word_Kind,
	id:    int, // for press; 0 for what cannot be
	label: string,
	r:     Rect, // none for a game scrolled away
	flags: bit_set[Word_Flag],
}

@(private = "file")
WORD_FOOT :: 100
@(private = "file")
WORD_ROW :: 200
@(private = "file")
WORD_SETTING :: 500
@(private = "file")
WORD_INSERT :: 900
@(private = "file")
WORD_RESUME :: 901
@(private = "file")
WORD_ROOM :: 910
@(private = "file")
WORD_GAME :: 1000

// Everything that can be read and pressed now, in reading order, in temp
// memory: an open panel's alone.
words :: proc(l: ^State) -> []Word {
	out := make([dynamic]Word, context.temp_allocator)
	lo := l.layout
	line :: proc(out: ^[dynamic]Word, kind: Word_Kind, label: string, r: Rect, bad := false) {
		if label != "" {
			append(out, Word{kind, 0, label, r, {.Bad} if bad else {}})
		}
	}
	if l.room.on {
		line(&out, .Heading, l.room.step, {0, l.room.at, lo.w, pt(lo, 28)})
		for t in ([?]string{l.room.title, l.room.detail, l.room.note}) {
			line(&out, .Text, t, {0, l.room.at, lo.w, pt(lo, 28)})
		}
		buf: [2]Rect
		for r, i in room_buttons(l, buf[:]) {
			append(&out, Word{.Button, WORD_ROOM + i, l.room.buttons[i].label, r, {.Chosen} if i == l.room.chosen else {}})
		}
		return out[:]
	}
	if l.toast != "" {
		line(&out, .Text, l.toast, toast_rect(l), l.toast_bad)
	}
	if l.popup != .None {
		b, p := popup_box(l), popup_panel(l)
		line(&out, .Heading, p.heading, {b.r.x, b.r.y, b.r.w, b.view_y - b.r.y})
		line(&out, .Text, p.of, {b.r.x, b.r.y, b.r.w, b.view_y - b.r.y})
		for t in p.lines {
			spaced, _ := strings.replace_all(t, "\t", ": ", context.temp_allocator)
			line(&out, .Text, spaced, {b.r.x, b.view_y, b.r.w, min(b.text, b.view)})
		}
		for row, i in p.rows {
			w := Word{.Row, WORD_ROW + i, row.label, {b.r.x, b.item_y + i * b.item_h, b.r.w, b.item_h}, {}}
			if row.value != "" {
				w.label = text(row.label, ": ", row.value)
			}
			if i == l.popup_row {
				w.flags += {.Chosen}
			}
			if .Off in row.flags {
				w.flags += {.Off}
			}
			if .Yes_No in row.flags && row.value == "On" {
				w.flags += {.On}
			}
			if .Bad in row.flags {
				w.flags += {.Bad}
			}
			append(&out, w)
		}
		return out[:]
	}
	if l.screen == .Settings {
		line(&out, .Heading, "Settings", {lo.set.x, lo.set.y, lo.set.w, lo.set_y - lo.set.y})
		line(&out, .Text, "All discs" if l.scope == .Global else l.games[l.game].title, {lo.set.x, lo.set.y, lo.set.w, lo.set_y - lo.set.y})
		for row, i in l.rows {
			w := Word{.Row, WORD_SETTING + i, text(row.label, ": ", row.value, ", " if row.from != "" else "", row.from), {}, {}}
			if i >= l.row_top && i < l.row_top + lo.rows {
				w.r = {lo.set.x, lo.set_y + (i - l.row_top) * lo.row_h, lo.set.w, lo.row_h}
			}
			if i == l.row {
				w.flags += {.Chosen}
			}
			if row.locked {
				w.flags += {.Off}
			}
			append(&out, w)
		}
	} else {
		half := lo.w / 2
		line(&out, .Heading, l.name if l.name != "" else "Your games", {0, lo.top, half, lo.line})
		line(&out, .Text, count_text(l), {0, lo.top + lo.line, half, lo.line})
		h := header_words(l)
		line(&out, .Heading, strings.trim_space(text(h.title[0], " ", h.title[1])), {half, lo.top, lo.w - half, int(lo.title * 2)})
		line(&out, .Text, strings.trim_space(text(h.details[0], "  ", h.details[1])), {half, lo.top + int(lo.title * 2), lo.w - half, lo.line}, h.color == .Bad)
		cell :: proc(l: ^State, i: int) -> Rect {
			lo := l.layout
			if i / lo.cols < l.top || i / lo.cols >= l.top + lo.grid_rows {
				return {}
			}
			x, y := grid_cell(l, i)
			return {x, y, lo.block, lo.block}
		}
		for g, i in l.games {
			d := l.about[g.discs[g.disc]]
			w := Word{.Game, WORD_GAME + i, text(strings.trim_space(g.title), ", ", "PS2 disc" if g.system == "ps2" else "PS1 disc", ", missing" if d.missing else ""), cell(l, i), {}}
			if chosen(l, i) {
				w.flags += {.Chosen}
			}
			if d.missing {
				w.flags += {.Bad}
			}
			append(&out, w)
		}
		append(&out, Word{.Disc, WORD_INSERT, "Insert a disc", cell(l, len(l.games)), {.Chosen} if inserting(l) else {}})
		if l.resume.title != "" {
			append(&out, Word{.Button, WORD_RESUME, text("Continue ", l.resume.title, ", ", l.resume.when_), lo.resume, {.Chosen} if l.on_resume else {}})
		}
	}
	if str, x, y, size := version_at(l); l.screen == .List {
		line(&out, .Text, l.version, {int(x), y - int(size), int(letters_width(str, size)), int(size * 1.4)})
	}
	buf: [8]Foot_Button
	buttons, _ := foot_buttons(l, foot_device(l), buf[:])
	for b in buttons {
		append(&out, Word{.Button, WORD_FOOT + int(b.hint.action), b.hint.label, b.r, {}})
	}
	return out[:]
}

// Do what a tap on word id does; a game already chosen plays, and a setting
// changes.
press :: proc(l: ^State, id: int) -> Command {
	switch {
	case l.room.on:
		if i := id - WORD_ROOM; i >= 0 && i < len(l.room.buttons) && l.room.buttons[i].label != "" {
			l.picked, l.turn = l.room.buttons[i].id, 0
			return .Row
		}
	case l.popup != .None:
		rows := popup_panel(l).rows
		if i := id - WORD_ROW; i >= 0 && i < len(rows) && .Off not_in rows[i].flags {
			l.popup_row = i
			return step(l, .Ok)
		}
	case id >= WORD_GAME:
		if i := id - WORD_GAME; l.screen == .List && i < len(l.games) {
			if chosen(l, i) {
				return step(l, .Ok)
			}
			return select_row(l, i)
		}
	case id == WORD_INSERT && l.screen == .List:
		l.insert, l.on_resume = true, false
		return step(l, .Ok)
	case id == WORD_RESUME && l.screen == .List && l.resume.title != "":
		l.on_resume = true
		return step(l, .Ok)
	case id >= WORD_SETTING:
		if i := id - WORD_SETTING; l.screen == .Settings && i < len(l.rows) {
			l.row = i
			return step(l, .Ok)
		}
	case id >= WORD_FOOT && id <= WORD_FOOT + int(max(Action)):
		return step(l, Action(id - WORD_FOOT))
	}
	return .None
}
