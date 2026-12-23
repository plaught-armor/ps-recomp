// The launcher's picture (docs/look.md): the grey of a memory card's browser
// with the games' cases and save icons on it, and panels over it.
//
// The processor draws it. What stands still is drawn once, and then only the
// items that move, each over a copy of what is behind it (View.behind), so a
// frame costs one small case, whatever the window's size; View.damage says which parts of the picture changed. With nothing
// moving, next_frame asks for no frame at all.
package launcher

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

// The colours of docs/look.md.
Color :: enum u32 {
	Black        = 0x000000,
	White        = 0xffffff,
	Text         = 0xe8e8e8,
	Soft         = 0xdcdcd6,
	Title        = 0xf0d048,
	Bad          = 0xffc4c4,
	Shadow       = 0x18181a,
	// The grey: from the upper left to the lower right. Its lightest is what
	// the words on it can stand (4.5 to 1).
	Grey_0       = 0x575752,
	Grey_1       = 0x4c4c49,
	Grey_2       = 0x3a3a3a,
	Grey_3       = 0x282828,
	// A panel, top to bottom, and a caption's pill.
	Panel        = 0x19191b,
	Panel_Low    = 0x151517,
	Pill         = 0x1c1c1e,
	// Cases.
	Band_PS2     = 0x101c50,
	Side_PS2     = 0x3558d0,
	Side_PS2_Low = 0x1e3c9c,
	Strip_PS1    = 0x26272b,
	Hinge        = 0x3a3b40,
	Side_PS1     = 0xcfd2da,
	Card         = 0x2b2c32,
	Card_Low     = 0x222328,
	// Buttons.
	Button       = 0x26272a,
	Cross        = 0x86a8f2,
	Circle       = 0xf0626a,
	Square       = 0xe58fc4,
	Triangle     = 0x4fc9a4,
	Xbox_A       = 0x8fd67c,
	Xbox_B       = 0xf58a7d,
	Xbox_X       = 0x8fb4f5,
	Xbox_Y       = 0xf0d048,
	// The touch controls (pad.odin), for a PS2 disc and for a PS1 one.
	Pad_0        = 0x2a2b2f,
	Pad_1        = 0x17181b,
	Pad_2        = 0x0e0f11,
	Pad_0_PS1    = 0xd2d1cd,
	Pad_1_PS1    = 0xbdbcb8,
	Pad_2_PS1    = 0xa3a29e,
	Key          = 0x303135,
	Key_Low      = 0x2a2b2e,
	Key_Held     = 0x141416,
	Key_PS1      = 0x4b4b4f,
	Key_Low_PS1  = 0x444448,
	Key_Held_PS1 = 0x232326,
	Key_Grey     = 0xcac9c5, // a PS1 disc's over the picture
	Key_Low_Grey = 0xc0bfbb,
	Key_Held_Grey = 0x4a4a47,
	Stick        = 0x2b2c2f,
	Stick_Dish   = 0x35363a,
	Red          = 0xe23b34,
	Pad_Mark     = 0xd2d3d9, // on a button
	Pad_Word     = 0xc6c8cf, // on the body
	Pad_Word_PS1 = 0x34343a,
	// The loading room.
	Glow         = 0x4f88e8,
	Room_0       = 0x2a5fd0,
	Room_1       = 0x12307c,
	Room_2       = 0x060f33,
	Room_3       = 0x01030d,
	Room_Text    = 0xdcebff,
	Room_Title   = 0x9fc0f2,
}

// The picture between frames.
View :: struct {
	back:      []u32, // the grey, for a picture w by h
	base:      []u32, // the grey with the words that stay when another item is chosen
	base_key:  u64, // what base was drawn from
	behind:    [dynamic]u32, // what is behind each item that moves, one after another
	disc:      []u32, // the blank disc, disc_side a side
	disc_side: int,
	w, h:      int,
	key:       u64, // what the last frame was drawn from
	age:       u64, // counts libraries loaded, whose strings may lie where old ones did
	onto:      [^]u32, // the picture the last frame was drawn into
	everything: bool, // the whole picture changed
	damage:    [GRID_COLS * 3 + 8]Rect, // else these parts
	damages:   int,
}

view_destroy :: proc(v: ^View) {
	delete(v.back)
	delete(v.base)
	delete(v.behind)
	delete(v.disc)
	v^ = {}
}

// v points of layout lo, in pixels.
@(private)
pt :: proc(lo: Layout, v: f32) -> int {
	return int(v * lo.u + 0.5)
}

// Draw the launcher into px, an XRGB picture l.layout.w by l.layout.h that holds
// the last frame when it is the same as the last time.
draw :: proc(l: ^State, px: []u32) {
	lo := l.layout
	v := &l.view
	if lo.w <= 0 || lo.h <= 0 || len(px) < lo.w * lo.h {
		return
	}
	if v.w != lo.w || v.h != lo.h {
		view_size(v, lo.w, lo.h)
	}
	cv := Canvas{px, lo.w, lo.h}
	v.damages, v.everything = 0, true
	if l.room.on {
		draw_room(l, px)
		return
	}
	if l.screen != .List || l.popup != .None {
		draw_all(l, cv, false)
		v.onto = nil
		return
	}
	fresh := v.onto != raw_data(px) || still_key(l) != v.key
	v.everything = fresh
	if fresh {
		draw_all(l, cv, true)
		// The key is read after: drawing makes the cases, which are in it.
		v.key, v.onto = still_key(l), raw_data(px)
		clear(&v.behind)
	}
	// A notice lies over the last row, and stays over it.
	over := toast_rect(l) if l.toast != "" else Rect{}
	first, at := l.top * lo.cols, 0
	for i in first ..< min(first + lo.cols * lo.grid_rows, len(l.games)) {
		if !moves(l, i) {
			continue
		}
		x, y := grid_cell(l, i)
		r := rect_clip(cv, {x, y, lo.block, lo.block})
		for ry in r.y ..< r.y + r.h {
			row := px[ry * lo.w + r.x:][:r.w]
			if fresh {
				append(&v.behind, ..row)
			} else {
				copy(row, v.behind[at:][:r.w])
			}
			at += r.w
		}
		if v.damages < len(v.damage) {
			v.damage[v.damages] = r
			v.damages += 1
		} else {
			v.everything = true
		}
		draw_item(l, cv, i, over)
	}
}

// The parts as one string, in temp memory.
@(private)
text :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

@(private)
number :: proc(n: int) -> string {
	buf := make([]u8, 24, context.temp_allocator)
	return strconv.write_int(buf, i64(n), 10)
}

// Draw the open popup alone over a game's own picture: into black what shows of
// it with its opacity (pad_art's order), with white to work in.
draw_over :: proc(l: ^State, black, white: []u32) {
	lo := l.layout
	n := lo.w * lo.h
	if n <= 0 || len(black) < n || len(white) < n {
		return
	}
	for i in 0 ..< n {
		black[i], white[i] = 0, 0xffffff
	}
	if l.popup != .None {
		draw_popup(l, {black, lo.w, lo.h})
		draw_popup(l, {white, lo.w, lo.h})
	}
	if l.toast != "" {
		draw_toast(l, {black, lo.w, lo.h})
		draw_toast(l, {white, lo.w, lo.h})
	}
	clear_picture(black, white, n)
}

// Set the picture's size, and draw the grey for it.
@(private = "file")
view_size :: proc(v: ^View, w, h: int) {
	delete(v.back)
	delete(v.base)
	v.back, v.base = make([]u32, w * h), make([]u32, w * h)
	v.w, v.h, v.onto, v.key, v.base_key = w, h, nil, 0, 0
	cv := Canvas{v.back, w, h}
	// 170 degrees: a little right of straight down.
	sx, sy := f32(0.17365), f32(0.98481)
	long := f32(w) * sx + f32(h) * sy
	STOPS := [4]f32{0, 0.34, 0.72, 1}
	GREYS := [4]Color{.Grey_0, .Grey_1, .Grey_2, .Grey_3}
	grey :: proc(c: Color) -> f32 {return f32(u32(c) & 255)}
	for y in 0 ..< h {
		for x in 0 ..< w {
			t := clamp(((f32(x) - f32(w) / 2) * sx + (f32(y) - f32(h) / 2) * sy) / long + 0.5, 0, 1)
			k := 0
			for k < 2 && t > STOPS[k + 1] {
				k += 1
			}
			a := (t - STOPS[k]) / (STOPS[k + 1] - STOPS[k])
			// The blue is a little less than the rest at the light end.
			c := grey(GREYS[k]) * (1 - a) + grey(GREYS[k + 1]) * a
			less := 5 - 2 * a if k == 0 else 3 * (1 - a) if k == 1 else 0
			d := dither(x, y)
			b := u32(c + d)
			rg := min(u32(c + less + d), 255)
			v.back[y * w + x] = rg << 16 | rg << 8 | b
		}
	}
	fw, fh := f32(w), f32(h)
	// A soft light in the middle of the games, clear of the words above.
	paint_light(cv, 0.34 * fw, 0.52 * fh, 0.75 * fw, 0.32 * fh, .White, 0.05)
}

// What a picture was drawn from, as one number (FNV-1a).
@(private = "file")
Key :: struct {
	h: u64,
}

@(private = "file")
key_add :: proc(k: ^Key, values: ..int) {
	for v in values {
		k.h = (k.h ~ u64(v)) * 0x100000001b3
		k.h ~= k.h >> 32
	}
}

@(private = "file")
key_text :: proc(k: ^Key, texts: ..string) {
	for t in texts {
		for c in transmute([]u8)t {
			k.h = (k.h ~ u64(c)) * 0x100000001b3
		}
		key_add(k, len(t))
	}
}

// Everything but the moving items' place in their motion.
@(private = "file")
still_key :: proc(l: ^State) -> u64 {
	k := Key{0xcbf29ce484222325}
	lo := l.layout
	key_add(&k, int(l.view.age), l.game, int(l.insert), int(l.on_resume), l.sel, l.top, int(l.rest), int(l.device), int(l.toast_bad), len(l.games))
	key_add(&k, lo.w, lo.h, int(lo.u * 4096), lo.block, lo.cols, lo.grid_rows)
	key_text(&k, l.toast)
	if len(l.games) > 0 {
		key_add(&k, int(l.about[l.sel].missing))
		key_text(&k, l.games[l.game].title, l.about[l.sel].serial, l.about[l.sel].note, l.about[l.sel].check)
	}
	first := l.top * lo.cols
	for i in first ..< min(first + lo.cols * lo.grid_rows, len(l.games)) {
		g := l.games[i]
		key_add(&k, int(l.about[g.discs[g.disc]].missing), len(g.discs))
		key_text(&k, g.title)
		if i < len(l.icons) {
			key_add(&k, int(l.icons[i].kind), int(l.icons[i].cover), l.icons[i].frames, int(uintptr(l.icons[i].model)))
		}
	}
	return k.h | 1
}

// The whole picture, the items that move left out when `still`.
@(private = "file")
draw_all :: proc(l: ^State, cv: Canvas, still: bool) {
	lo := l.layout
	if l.screen == .List {
		discs := len(l.games[l.game].discs) if len(l.games) > 0 else 0
		k := Key{0xcbf29ce484222325}
		key_add(&k, int(l.view.age), int(l.device), int(inserting(l)), int(l.on_resume), int(len(l.about) > 0 && l.about[l.sel].missing), min(discs, 2), int(grid_lines(l) > lo.grid_rows), int(lo.u * 4096))
		if k.h |= 1; k.h != l.view.base_key {
			base := Canvas{l.view.base, lo.w, lo.h}
			copy(base.px, l.view.back)
			draw_count(l, base)
			draw_version(l, base)
			draw_foot(l, base)
			l.view.base_key = k.h
		}
		copy(cv.px, l.view.base)
		draw_header(l, cv)
		draw_grid(l, cv, still)
		draw_resume(l, cv)
	} else {
		copy(cv.px, l.view.back)
		paint_fill(cv, {0, 0, lo.w, lo.h}, .Black, 0.45)
		draw_settings(l, cv)
		draw_foot(l, cv)
	}
	if l.toast != "" {
		draw_toast(l, cv)
	}
	if l.popup != .None {
		draw_popup(l, cv)
	}
}

// The header's words on the right: a title on at most 2 lines and the details
// under it.
@(private)
Header :: struct {
	title, details: [2]string,
	size:           f32, // the title's letters
	titles, rows:   int,
	color:          Color, // the details'
	room:           f32, // the width they have
}

@(private)
header_words :: proc(l: ^State) -> (h: Header) {
	lo := l.layout
	h.room = f32(lo.wide_w) - max(letters_width(l.name if l.name != "" else "Your games", lo.body), letters_width(count_text(l), lo.small)) - 16 * lo.u
	h.color = .Soft
	title: string
	parts: [5]string // the most: the disc, its place in the set, compat, missing
	n := 1
	if l.on_resume {
		title, parts[0] = strings.trim_space(l.resume.title), l.resume.when_
	} else if inserting(l) {
		title, parts[0] = "Insert a disc", "a .cue, .iso or .bin file"
	} else {
		g, d := l.games[l.game], l.about[l.sel]
		title = strings.trim_space(g.title)
		parts[0] = text("PS2" if g.system == "ps2" else "PS1", " disc", "  " if d.serial != "" else "", d.serial)
		if d.note != "" {
			parts[n], n = d.note, n + 1
		}
		if len(g.discs) > 1 {
			parts[n], n = text("disc ", number(g.disc + 1), " of ", number(len(g.discs))), n + 1
		}
		if d.check != "" {
			parts[n], n = text("compat: ", d.check), n + 1
		}
		if d.missing {
			parts[n], n, h.color = "missing", n + 1, .Bad
		}
	}
	// A title too long for 2 lines is written smaller, and then cut.
	h.size = lo.title
	line, rest := title_line(title, h.size, h.room)
	if letters_width(rest, h.size) > h.room {
		h.size *= 0.78
		line, rest = title_line(title, h.size, h.room)
	}
	h.title[0], h.titles = line, 1
	if rest != "" {
		h.title[1], h.titles = letters_fit(rest, h.size, h.room), 2
	}
	// As many details on a line as fit, on a narrow picture 2 lines.
	at := 0
	for at < n && h.rows < (2 if lo.narrow else 1) {
		took := 1
		row := parts[at]
		for at + took < n {
			more := strings.join(parts[at:at + took + 1], "  ", context.temp_allocator)
			if letters_width(more, lo.small) > h.room {
				break
			}
			row, took = more, took + 1
		}
		h.details[h.rows] = letters_fit(row, lo.small, h.room)
		h.rows, at = h.rows + 1, at + took
	}
	return
}

// The header's left: how many discs.
@(private = "file")
draw_count :: proc(l: ^State, cv: Canvas) {
	lo := l.layout
	x, y := f32(lo.margin), lo.top + int(lo.body)
	paint_text(cv, l.name if l.name != "" else "Your games", x, y, lo.body, .Text, .Drop)
	paint_text(cv, count_text(l), x, y + int(lo.small * 1.35), lo.small, .Soft, .Drop)
}

// The header's right: the selected game's title in yellow, its disc and what is
// known of it.
@(private = "file")
draw_header :: proc(l: ^State, cv: Canvas) {
	lo := l.layout
	h := header_words(l)
	right := f32(lo.w - lo.margin)
	ty := f32(lo.top) + h.size * 0.95
	for line in h.title[:h.titles] {
		paint_text(cv, line, right - letters_width(line, h.size), int(ty), h.size, .Title, .Drop)
		ty += h.size * 1.15
	}
	ty += lo.small * 1.45 - h.size * 1.15
	for line, i in h.details[:h.rows] {
		paint_text(cv, line, right - letters_width(line, lo.small), int(ty) + i * lo.line, lo.small, h.color, .Drop)
	}
}

// The host's steady line: over the foot on a narrow picture, at the foot's right
// where a wide one has room.
@(private)
version_at :: proc(l: ^State) -> (line: string, x: f32, y: int, size: f32) {
	lo := l.layout
	size = lo.small * 0.93
	if l.version == "" {
		return
	}
	if lo.narrow {
		size *= clamp(f32(lo.wide_w) / letters_width(l.version, size), 0.82, 1)
		line = letters_fit(l.version, size, f32(lo.wide_w))
		return line, (f32(lo.w) - letters_width(line, size)) / 2, lo.version_y, size
	}
	buf: [8]Foot_Button
	buttons, _ := foot_buttons(l, foot_device(l), buf[:])
	from := lo.margin
	if n := len(buttons); n > 0 {
		from = buttons[n - 1].r.x + buttons[n - 1].r.w + pt(lo, 24)
	}
	room := f32(lo.w - lo.margin - from)
	if room < 80 * lo.u {
		return
	}
	line = letters_fit(l.version, size, room)
	return line, f32(lo.w - lo.margin) - letters_width(line, size), lo.footer_y + lo.foot_h / 2 + int(size * 0.36), size
}

@(private = "file")
draw_version :: proc(l: ^State, cv: Canvas) {
	line, x, y, size := version_at(l)
	paint_text(cv, line, x, y, size, .Soft, .Drop)
}

// The place a game was left, under the grid: its last picture, Continue, and
// when that was.
@(private = "file")
draw_resume :: proc(l: ^State, cv: Canvas) {
	lo := l.layout
	r := lo.resume
	if l.resume.title == "" || r.w <= 0 {
		return
	}
	draw_panel(lo, cv, r)
	if l.on_resume {
		draw_chosen(lo, cv, {r.x + pt(lo, 1), r.y + pt(lo, 1), r.w - 2 * pt(lo, 1), r.h - 2 * pt(lo, 1)})
	}
	pad := pt(lo, 8)
	h := r.h - 2 * pad
	x := r.x + 2 * pad
	if p := l.resume; p.w > 0 && p.h > 0 && h > 0 {
		w := clamp(h * p.w / p.h, 1, 2 * h)
		pic := cover_fit(p.rgb, p.w, p.h, w, h, context.temp_allocator)
		to := rect_clip(cv, {x, r.y + pad, w, h})
		for y in to.y ..< to.y + to.h {
			for px in to.x ..< to.x + to.w {
				cv.px[y * cv.w + px] = pic[(y - r.y - pad) * w + px - x] & 0xffffff
			}
		}
		x += w + 2 * pad
	}
	room := f32(r.x + r.w - pad - x)
	mid := r.y + r.h / 2
	paint_text(cv, "Continue", f32(x), mid - int(lo.small * 0.3), lo.body, .Title)
	paint_text(cv, letters_fit(text(strings.trim_space(l.resume.title), "  ", l.resume.when_), lo.small, room), f32(x), mid + int(lo.small * 1.15), lo.small, .Soft)
}

// How many discs there are: "7 PS2 discs", or by system when there are both,
// "4 PS2, 3 PS1". A set is one.
@(private)
count_text :: proc(l: ^State) -> string {
	ps2 := 0
	for g in l.games {
		ps2 += 1 if g.system == "ps2" else 0
	}
	n := len(l.games)
	many := "" if n == 1 else "s"
	if n > 0 && (ps2 == n || ps2 == 0) {
		return text(number(n), " PS2" if ps2 == n else " PS1", " disc", many)
	}
	if n == 0 {
		return "0 discs"
	}
	return text(number(ps2), " PS2, ", number(n - ps2), " PS1")
}

// The start of title that fits in width at size, cut at its last space that
// does (at a character without one), and what is left.
title_line :: proc(title: string, size, width: f32, bold := false) -> (line, rest: string) {
	t := strings.trim_space(title)
	if letters_width(t, size, bold) <= width {
		return t, ""
	}
	space, last := 0, 0
	for r, at in t {
		if at > 0 && letters_width(t[:at], size, bold) > width {
			break
		}
		if r == ' ' {
			space = at
		}
		last = at
	}
	cut := space if space > 0 else max(last, len(t) if last == 0 else last)
	return t[:cut], strings.trim_left(t[cut:], " ")
}

@(private = "file")
draw_grid :: proc(l: ^State, cv: Canvas, still: bool) {
	lo := l.layout
	first := l.top * lo.cols
	last := min(first + lo.cols * lo.grid_rows, len(l.games) + 1)
	// The glow first: the items over it, a neighbour's too.
	if at := len(l.games) if inserting(l) else l.game; !l.on_resume && at >= first && at < last {
		x, y := grid_cell(l, at)
		b := f32(lo.block)
		paint_light(cv, f32(x) + b / 2, f32(y) + b / 2, f32(lo.pitch) / 2 + f32(pt(lo, 14)), b * 0.7, .White, 0.74, 0.32, 0.5)
	}
	for i in first ..< last {
		if i == len(l.games) {
			draw_blank_disc(l, cv)
			continue
		}
		draw_shadow(l, cv, i)
		if !still || !moves(l, i) {
			draw_item(l, cv, i, {})
		}
		draw_item_words(l, cv, i)
	}
	// Where the rows shown are among all.
	if all := grid_lines(l); all > lo.grid_rows {
		h := lo.footer_y - pt(lo, 14) - lo.list_y
		w := max(pt(lo, 4), 2)
		r := Rect{lo.w - pt(lo, 9), lo.list_y, w, h}
		paint_box(cv, r, f32(w) / 2, .Black, .Black, 0.35)
		r.y += h * l.top / all
		r.h = h * lo.grid_rows / all
		paint_box(cv, r, f32(w) / 2, .White, .White, 0.75)
	}
}

@(private = "file")
draw_shadow :: proc(l: ^State, cv: Canvas, i: int) {
	lo := l.layout
	x, y := grid_cell(l, i)
	k := f32(lo.block) / CASE_BLOCK
	paint_light(cv, f32(x) + f32(lo.block) / 2, f32(y) + f32(lo.block) - 1 * k, 48 * k, 8 * k, .Black, 0.6, 0.32, 0.5)
}

// Game i's model (save_icon.odin): its save icon, a PS1 one at its frame for
// l.vblank, else its case; the selected one turning and the others front on. A
// missing disc's is dark. With no model (no data directory) nothing.
@(private = "file")
draw_item :: proc(l: ^State, cv: Canvas, i: int, over: Rect) {
	lo := l.layout
	if i >= len(l.icons) {
		return
	}
	icon := &l.icons[i]
	if icon.kind == .Case && icon.model == nil {
		case_make(l, i)
	}
	if icon.model == nil {
		return
	}
	step := 0
	if chosen(l, i) && !l.rest {
		step = icon_spin(l.vblank - min(l.turn_from, l.vblank))
	}
	icon_draw(icon, lo.block, step, icon_frame(icon^, l.vblank), runtime.arena_allocator(&l.icon_arena), smooth = true)
	x, y := grid_cell(l, i)
	g := l.games[i]
	paint_picture(cv, icon.px, lo.block, x, y, 0.4 if l.about[g.discs[g.disc]].missing else 1, over)
}

// What is written by an item: that its disc is missing, or how many discs its
// set has.
@(private = "file")
draw_item_words :: proc(l: ^State, cv: Canvas, i: int) {
	lo := l.layout
	x, y := grid_cell(l, i)
	g := l.games[i]
	missing := l.about[g.discs[g.disc]].missing
	if missing || len(g.discs) > 1 {
		// Under the item, where a turning case does not reach.
		draw_pill(lo, cv, "Missing" if missing else text(number(len(g.discs)), " discs"), x + lo.block / 2, y + lo.block + pt(lo, 1), lo.small * 0.93, .Bad if missing else .Text)
	}
}

// A caption on its dark pill, its middle at cx and its top at y.
@(private = "file")
draw_pill :: proc(lo: Layout, cv: Canvas, str: string, cx, y: int, size: f32, c: Color) {
	w := letters_width(str, size)
	pad := size * 0.55
	r := Rect{cx - int(w / 2 + pad), y, int(w + 2 * pad), int(size * 1.45)}
	paint_box(cv, r, 3 * lo.u, .Pill, .Pill, 0.88)
	paint_text(cv, str, f32(cx) - w / 2, r.y + int(size * 1.08), size, c)
}

// The blank disc, Insert a disc under it.
@(private = "file")
draw_blank_disc :: proc(l: ^State, cv: Canvas) {
	lo := l.layout
	x, y := grid_cell(l, len(l.games))
	k := f32(lo.block) / CASE_BLOCK
	r := 48 * k
	if l.view.disc_side != lo.block {
		delete(l.view.disc)
		l.view.disc, l.view.disc_side = make([]u32, lo.block * lo.block), lo.block
		disc_picture(l.view.disc, lo.block, r, k)
	}
	paint_light(cv, f32(x) + f32(lo.block) / 2, f32(y) + r + 10 * k, 1.25 * r, 1.25 * r, .Black, 0.5, 0.42, 0.7)
	paint_picture(cv, l.view.disc, lo.block, x, y)
	draw_pill(lo, cv, "Insert a disc", x + lo.block / 2, y + lo.block - int(lo.caption * 1.1), lo.caption * min(k / (1.5 if lo.large else 1), 1), .Text)
}

// The blank disc, r across half and k pixels from the top, in a side x side
// picture whose colours are multiplied by their alpha.
@(private = "file")
disc_picture :: proc(px: []u32, side: int, r, k: f32) {
	SECTORS := [9]u32{0xc4d0f4, 0x6d84cf, 0xeef3ff, 0x5a73c4, 0xcfd9f7, 0x7e93d8, 0xf3f6ff, 0x6a81cd, 0xc4d0f4}
	cx, cy := f32(side) / 2, r + 2 * k
	for y in 0 ..< min(int(cy + r) + 2, side) {
		for x in 0 ..< side {
			dx, dy := f32(x) + 0.5 - cx, f32(y) + 0.5 - cy
			d := math.hypot(dx, dy)
			in_ := min(r - d + 0.5, d - 0.13 * r + 0.5, 1)
			if in_ <= 0 {
				continue
			}
			t := (math.atan2(dx, -dy) * 180 / math.PI + 330) / 360
			t = (t - math.floor(t)) * 8
			i := min(int(t), 7)
			c := mix(SECTORS[i], SECTORS[i + 1], u32((t - f32(i)) * 256))
			// The hub, and the light edges round it and round the disc.
			q := d / r
			c = mix(c, 0x8d9cc8, u32(clamp((0.31 - q) * r + 0.5, 0, 1) * 220))
			c = mix(c, 0xc9d2e6, u32(clamp((0.19 - q) * r + 0.5, 0, 1) * 256))
			c = mix(c, 0xffffff, u32(clamp((q - 0.975) * r + 0.5, 0, 1) * 130))
			px[y * side + x] = mix(0, c, u32(in_ * 256)) | u32(in_ * 255) << 24
		}
	}
}

// The front of a case with no cover, k pixels a case point: dark, the title in
// the middle, a PS2 one with its band on top.
draw_card :: proc(cv: Canvas, title: string, ps2_disc: bool, k: f32) {
	for y in 0 ..< cv.h {
		c := ramp(.Card, .Card_Low, f32(y) / f32(max(cv.h - 1, 1)))
		slice.fill(cv.px[y * cv.w:][:cv.w], c)
	}
	left, top := int(12 * k), 0
	if ps2_disc {
		left, top = 0, int(9 * k + 0.5)
		paint_fill(cv, {0, 0, cv.w, top}, .Band_PS2)
	}
	if left > 0 {
		paint_fill(cv, {left, 0, max(int(k), 1), cv.h}, .White, 0.07)
	}
	size, pad := 11 * k, 5 * k
	w := f32(cv.w - left) - 2 * pad
	most := max(int((f32(cv.h - top) - 2 * pad) / (size * 1.2)), 1)
	lines := make([dynamic]string, 0, most, context.temp_allocator)
	for rest := title; rest != "" && len(lines) < most; {
		line: string
		line, rest = title_line(rest, size, w, true)
		if len(lines) == most - 1 && rest != "" {
			line, rest = letters_fit(strings.concatenate({line, " ", rest}, context.temp_allocator), size, w, true), ""
		}
		append(&lines, line)
	}
	y := f32(top) + (f32(cv.h - top) - f32(len(lines)) * size * 1.2) / 2 + size * 0.95
	for line in lines {
		paint_text(cv, line, f32(left) + pad + (w - letters_width(line, size, true)) / 2, int(y), size, .White, .Drop, bold = true)
		y += size * 1.2
	}
}

// A soft shadow inside a front's edges and a thin light line round it.
draw_case_edge :: proc(cv: Canvas, k: f32) {
	r := Rect{0, 0, cv.w, cv.h}
	for y in 0 ..< cv.h {
		for x in 0 ..< cv.w {
			d := -box_out(r, 0, f32(x) + 0.5, f32(y) + 0.5) / (9 * k)
			if d < 1 {
				p := &cv.px[y * cv.w + x]
				p^ = mix(p^, 0, u32((1 - d) * (1 - d) * 0.3 * 256))
				if d * 9 * k < max(k * 0.8, 1) {
					p^ = mix(p^, 0xffffff, 36)
				}
			}
		}
	}
	for &p in cv.px {
		p |= 0xff000000
	}
}

// A panel at r: its shadow, and its body with a thin light border, `bad` a red
// one.
draw_panel :: proc(lo: Layout, cv: Canvas, r: Rect, bad := false) {
	paint_box_shadow(cv, r, 3 * lo.u, 14 * lo.u, 0.5, pt(lo, 4))
	paint_box(cv, r, 3 * lo.u, .Panel, .Panel_Low, 0.95, 0 if bad else 0.18, max(lo.u, 1))
	if bad {
		// A bar down its left.
		paint_fill(cv, {r.x, r.y, max(pt(lo, 3), 2), r.h}, .Bad)
	}
}

// The chosen row's mark: lighter, with a yellow bar at its left.
@(private)
draw_chosen :: proc(lo: Layout, cv: Canvas, r: Rect) {
	paint_fill(cv, r, .White, 0.12)
	paint_fill(cv, {r.x, r.y, max(pt(lo, 3), 2), r.h}, .Title)
}

@(private = "file")
draw_settings :: proc(l: ^State, cv: Canvas) {
	lo := l.layout
	r := lo.set
	pad := f32(pt(lo, 18))
	draw_panel(lo, cv, r)
	x, w := f32(r.x) + pad, f32(r.w) - 2 * pad
	y := r.y + int(pad + lo.heading * 0.85)
	paint_text(cv, "Settings", x, y, lo.heading, .Title)
	g := l.games[l.game]
	of := g.title
	if l.scope == .Global {
		of = "All discs"
	} else if len(g.discs) > 1 {
		of = text(g.title, ", disc ", number(g.disc + 1))
	}
	paint_text(cv, letters_fit(of, lo.small, w), x, y + int(lo.small * 1.5), lo.small, .Soft)
	for i in l.row_top ..< min(l.row_top + lo.rows, len(l.rows)) {
		row := Rect{r.x + pt(lo, 1), lo.set_y + (i - l.row_top) * lo.row_h, r.w - 2 * pt(lo, 1), lo.row_h}
		if i == l.row {
			draw_chosen(lo, cv, row)
		} else if i > l.row_top && i != l.row + 1 {
			paint_fill(cv, {r.x + int(pad), row.y, r.w - 2 * int(pad), max(int(lo.u), 1)}, .White, 0.1)
		}
		of := l.rows[i]
		value, from, label := of.value, of.from, of.label
		mid := f32(row.y) + f32(row.h) / 2 + lo.body * 0.36
		lw := letters_width(label, lo.body)
		paint_text(cv, label, x, int(mid), lo.body, .Text)
		// Where the value comes from: left of it, or under it with no room.
		size := lo.small * 0.93
		vy := mid
		if from != "" {
			vw, fw := letters_width(value, lo.body), letters_width(from, size)
			if lw + fw + vw + 40 * lo.u <= w {
				paint_text(cv, from, x + w - vw - 14 * lo.u - fw, int(mid), size, .Soft)
			} else {
				vy -= lo.body * 0.5
				from = letters_fit(from, size, w - lw - 14 * lo.u)
				paint_text(cv, from, x + w - letters_width(from, size), int(mid + size * 0.72), size, .Soft)
			}
		}
		value = letters_fit(value, lo.body, w - lw - 14 * lo.u)
		paint_text(cv, value, x + w - letters_width(value, lo.body), int(vy), lo.body, .Soft if of.locked else .Text)
	}
}

// Where a notice goes, just above the foot.
@(private)
toast_lines :: proc(l: ^State) -> (lines: [2]string, w: f32) {
	lo := l.layout
	most := min(f32(lo.wide_w), 620 * lo.u) - 2 * 14 * lo.u
	rest: string
	lines[0], rest = title_line(l.toast, lo.small, most)
	if rest != "" {
		lines[1] = letters_fit(rest, lo.small, most)
	}
	return lines, max(letters_width(lines[0], lo.small), letters_width(lines[1], lo.small))
}

@(private)
toast_rect :: proc(l: ^State) -> Rect {
	lo := l.layout
	lines, w := toast_lines(l)
	h := pt(lo, 18) + lo.line * (2 if lines[1] != "" else 1)
	box := int(w) + 2 * pt(lo, 14)
	return {(lo.w - box) / 2, lo.footer_y - pt(lo, 8) - h, box, h}
}

@(private = "file")
draw_toast :: proc(l: ^State, cv: Canvas) {
	lo := l.layout
	lines, _ := toast_lines(l)
	r := toast_rect(l)
	draw_panel(lo, cv, r, l.toast_bad)
	for line, i in lines {
		paint_text(cv, line, f32(r.x) + 14 * lo.u, r.y + pt(lo, 9) + int(lo.small) + i * lo.line, lo.small, .Text)
	}
}
