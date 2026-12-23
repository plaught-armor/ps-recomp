#+build !wasi
// The launcher's picture (docs/look.md): the grey of a memory card's browser
// with the games' cases and save icons on it, and panels over it.
//
// The processor draws it. What stands still is drawn once, and then only the
// items that move, each over a copy of what is behind it (View.behind), so a
// frame costs one small case, whatever the window's size; View.damage says which parts of the picture changed. With nothing
// moving, launcher_next_frame asks for no frame at all.
package play

import "core:fmt"
import "core:hash"
import "core:math"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import "ps:core"

// Characters Inter lacks: a Japanese title's.
@(private = "file", rodata)
JAPANESE := #load("../core/fonts/MPLUS1p-Regular.ttf")
@(private = "file")
japanese: sync.Once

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
	Panel        = 0x1c1c1f,
	Panel_Low    = 0x121214,
	Pill         = 0x1c1c1e,
	// Cases.
	Band_PS2     = 0x101c50,
	Side_PS2     = 0x3558d0,
	Side_PS2_Low = 0x1e3c9c,
	Strip_PS1    = 0x26272b,
	Hinge        = 0x3a3b40,
	Side_PS1     = 0xcfd2da,
	Card         = 0x34363e,
	Card_Low     = 0x1c1d22,
	// Buttons.
	Knob         = 0x4a4b50,
	Knob_Low     = 0x17181b,
	Cross        = 0x86a8f2,
	Circle       = 0xf0626a,
	Square       = 0xe58fc4,
	Triangle     = 0x4fc9a4,
	Xbox_A       = 0x8fd67c,
	Xbox_B       = 0xf58a7d,
	Xbox_X       = 0x8fb4f5,
	Xbox_Y       = 0xf0d048,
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
launcher_draw :: proc(l: ^Launcher, px: []u32) {
	lo := l.layout
	v := &l.view
	if lo.w <= 0 || lo.h <= 0 || len(px) < lo.w * lo.h {
		return
	}
	sync.once_do(&japanese, proc() {
		if !core.letters_add(JAPANESE) {
			fmt.eprintln("launcher: the Japanese font does not read")
		}
	})
	if v.w != lo.w || v.h != lo.h {
		view_size(v, lo.w, lo.h)
	}
	cv := Canvas{px, lo.w, lo.h}
	v.damages, v.everything = 0, true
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
		if !launcher_moves(l, i) {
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

// Everything but the moving items' place in their motion, as one number.
@(private = "file")
still_key :: proc(l: ^Launcher) -> u64 {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprint(&b, l.view.age, l.game, l.insert, l.sel, l.top, l.rest, int(foot_device()), l.toast, l.toast_bad, len(l.games), "")
	lo := l.layout
	fmt.sbprint(&b, lo.w, lo.h, lo.u, lo.block, lo.cols, lo.grid_rows, "")
	if len(l.games) > 0 {
		fmt.sbprint(&b, l.games[l.game].title, l.discs[l.sel].missing, l.discs[l.sel].compat, "")
	}
	first := l.top * lo.cols
	for i in first ..< min(first + lo.cols * lo.grid_rows, len(l.games)) {
		g := l.games[i]
		fmt.sbprint(&b, g.title, l.discs[g.discs[g.disc]].missing, len(g.discs), "")
		if i < len(l.icons) {
			fmt.sbprint(&b, l.icons[i].kind, l.icons[i].cover, l.icons[i].frames, uintptr(l.icons[i].model), "")
		}
	}
	return hash.fnv64a(b.buf[:]) | 1
}

// The whole picture, the items that move left out when `still`.
@(private = "file")
draw_all :: proc(l: ^Launcher, cv: Canvas, still: bool) {
	lo := l.layout
	if l.screen == .List {
		b := strings.builder_make(context.temp_allocator)
		discs := len(l.games[l.game].discs) if len(l.games) > 0 else 0
		fmt.sbprint(&b, l.view.age, int(foot_device()), int(core.input_device()), launcher_inserting(l), len(l.discs) > 0 && l.discs[l.sel].missing, min(discs, 2), grid_lines(l) > lo.grid_rows, lo.u)
		if key := hash.fnv64a(b.buf[:]) | 1; key != l.view.base_key {
			base := Canvas{l.view.base, lo.w, lo.h}
			copy(base.px, l.view.back)
			draw_count(l, base)
			draw_foot(l, base)
			l.view.base_key = key
		}
		copy(cv.px, l.view.base)
		draw_header(l, cv)
		draw_grid(l, cv, still)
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
@(private = "file")
Header :: struct {
	title, details: [2]string,
	size:           f32, // the title's letters
	titles, rows:   int,
	color:          Color, // the details'
	room:           f32, // the width they have
}

@(private = "file")
header_words :: proc(l: ^Launcher) -> (h: Header) {
	lo := l.layout
	h.room = f32(lo.wide_w) - max(core.letters_width("Your games", lo.body), core.letters_width(count_text(l), lo.small)) - 16 * lo.u
	h.color = .Soft
	title: string
	parts: [4]string // the most: the disc, its place in the set, compat, missing
	n := 1
	if launcher_inserting(l) {
		title, parts[0] = "Insert a disc", "a .cue, .iso or .bin file"
	} else {
		g, d := l.games[l.game], l.discs[l.sel]
		title = strings.trim_space(g.title)
		parts[0] = fmt.tprintf("%s disc", strings.to_upper(g.system, context.temp_allocator))
		if serial := d.info[.Serial]; serial != "" {
			parts[0] = fmt.tprintf("%s  %s", parts[0], serial)
		}
		if len(g.discs) > 1 {
			parts[n], n = fmt.tprintf("disc %d of %d", g.disc + 1, len(g.discs)), n + 1
		}
		parts[n], n = compat_text(d.compat), n + 1
		if d.missing {
			parts[n], n, h.color = "missing", n + 1, .Bad
		}
	}
	// A title too long for 2 lines is written smaller, and then cut.
	h.size = lo.title
	line, rest := title_line(title, h.size, h.room)
	if core.letters_width(rest, h.size) > h.room {
		h.size *= 0.78
		line, rest = title_line(title, h.size, h.room)
	}
	h.title[0], h.titles = line, 1
	if rest != "" {
		h.title[1], h.titles = core.letters_fit(rest, h.size, h.room), 2
	}
	// As many details on a line as fit, on a narrow picture 2 lines.
	at := 0
	for at < n && h.rows < (2 if lo.narrow else 1) {
		took := 1
		row := parts[at]
		for at + took < n {
			more := strings.join(parts[at:at + took + 1], "  ", context.temp_allocator)
			if core.letters_width(more, lo.small) > h.room {
				break
			}
			row, took = more, took + 1
		}
		h.details[h.rows] = core.letters_fit(row, lo.small, h.room)
		h.rows, at = h.rows + 1, at + took
	}
	return
}

// The header's left: how many discs.
@(private = "file")
draw_count :: proc(l: ^Launcher, cv: Canvas) {
	lo := l.layout
	x, y := f32(lo.margin), lo.top + int(lo.body)
	paint_text(cv, "Your games", x, y, lo.body, .Text, .Drop)
	paint_text(cv, count_text(l), x, y + int(lo.small * 1.35), lo.small, .Soft, .Drop)
}

// The header's right: the selected game's title in yellow, its disc and what is
// known of it.
@(private = "file")
draw_header :: proc(l: ^Launcher, cv: Canvas) {
	lo := l.layout
	h := header_words(l)
	right := f32(lo.w - lo.margin)
	ty := f32(lo.top) + h.size * 0.95
	for line in h.title[:h.titles] {
		paint_text(cv, line, right - core.letters_width(line, h.size), int(ty), h.size, .Title, .Drop)
		ty += h.size * 1.15
	}
	ty += lo.small * 1.45 - h.size * 1.15
	for line, i in h.details[:h.rows] {
		paint_text(cv, line, right - core.letters_width(line, lo.small), int(ty) + i * lo.line, lo.small, h.color, .Drop)
	}
}

// How many discs there are: "7 PS2 discs", or by system when there are both,
// "4 PS2, 3 PS1". A set is one.
@(private = "file")
count_text :: proc(l: ^Launcher) -> string {
	ps2 := 0
	for g in l.games {
		ps2 += 1 if g.system == "ps2" else 0
	}
	n := len(l.games)
	many := "" if n == 1 else "s"
	if n > 0 && (ps2 == n || ps2 == 0) {
		return fmt.tprintf("%d %s disc%s", n, "PS2" if ps2 == n else "PS1", many)
	}
	if n == 0 {
		return "0 discs"
	}
	return fmt.tprintf("%d PS2, %d PS1", ps2, n - ps2)
}

// The start of title that fits in width at size, cut at its last space that
// does (at a character without one), and what is left.
title_line :: proc(title: string, size, width: f32, bold := false) -> (line, rest: string) {
	t := strings.trim_space(title)
	if core.letters_width(t, size, bold) <= width {
		return t, ""
	}
	space, last := 0, 0
	for r, at in t {
		if at > 0 && core.letters_width(t[:at], size, bold) > width {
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

// How far a check of the game got (docs/compat.md).
@(private = "file")
compat_text :: proc(r: Row) -> string {
	if r[.Result] == "" {
		return "compat: not run"
	}
	if r[.Frames] == "" {
		return fmt.tprintf("compat: %s", r[.Result])
	}
	return fmt.tprintf("compat: %s at frame %s", r[.Result], r[.Frames])
}

@(private = "file")
draw_grid :: proc(l: ^Launcher, cv: Canvas, still: bool) {
	lo := l.layout
	first := l.top * lo.cols
	last := min(first + lo.cols * lo.grid_rows, len(l.games) + 1)
	// The glow first: the items over it, a neighbour's too.
	if at := len(l.games) if launcher_inserting(l) else l.game; at >= first && at < last {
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
		if !still || !launcher_moves(l, i) {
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
draw_shadow :: proc(l: ^Launcher, cv: Canvas, i: int) {
	lo := l.layout
	x, y := grid_cell(l, i)
	k := f32(lo.block) / CASE_BLOCK
	paint_light(cv, f32(x) + f32(lo.block) / 2, f32(y) + f32(lo.block) - 1 * k, 48 * k, 8 * k, .Black, 0.6, 0.32, 0.5)
}

// Game i's model (save_icon.odin): its save icon, a PS1 one at its frame for
// l.vblank, else its case; the selected one turning and the others front on. A
// missing disc's is dark. With no model (no data directory) nothing.
@(private = "file")
draw_item :: proc(l: ^Launcher, cv: Canvas, i: int, over: Rect) {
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
	if i == l.game && !l.insert && !l.rest {
		step = icon_spin(l.vblank - min(l.turn_from, l.vblank))
	}
	icon_draw(icon, lo.block, step, icon_frame(icon^, l.vblank), virtual.arena_allocator(&l.icon_arena), smooth = true)
	x, y := grid_cell(l, i)
	g := l.games[i]
	paint_picture(cv, icon.px, lo.block, x, y, 0.4 if l.discs[g.discs[g.disc]].missing else 1, over)
}

// What is written by an item: that its disc is missing, or how many discs its
// set has.
@(private = "file")
draw_item_words :: proc(l: ^Launcher, cv: Canvas, i: int) {
	lo := l.layout
	x, y := grid_cell(l, i)
	g := l.games[i]
	missing := l.discs[g.discs[g.disc]].missing
	if missing || len(g.discs) > 1 {
		// Under the item, where a turning case does not reach.
		draw_pill(lo, cv, "Missing" if missing else fmt.tprintf("%d discs", len(g.discs)), x + lo.block / 2, y + lo.block + pt(lo, 1), lo.small * 0.93, .Bad if missing else .Text)
	}
}

// A caption on its dark pill, its middle at cx and its top at y.
@(private = "file")
draw_pill :: proc(lo: Layout, cv: Canvas, str: string, cx, y: int, size: f32, c: Color) {
	w := core.letters_width(str, size)
	pad := size * 0.55
	r := Rect{cx - int(w / 2 + pad), y, int(w + 2 * pad), int(size * 1.45)}
	paint_box(cv, r, 3 * lo.u, .Pill, .Pill, 0.88)
	paint_text(cv, str, f32(cx) - w / 2, r.y + int(size * 1.08), size, c)
}

// The blank disc, Insert a disc under it.
@(private = "file")
draw_blank_disc :: proc(l: ^Launcher, cv: Canvas) {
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
		paint_fill(cv, {left, 0, max(int(k), 1), cv.h}, .White, 0.16)
	}
	size, pad := 11 * k, 5 * k
	w := f32(cv.w - left) - 2 * pad
	most := max(int((f32(cv.h - top) - 2 * pad) / (size * 1.2)), 1)
	lines := make([dynamic]string, 0, most, context.temp_allocator)
	for rest := title; rest != "" && len(lines) < most; {
		line: string
		line, rest = title_line(rest, size, w, true)
		if len(lines) == most - 1 && rest != "" {
			line, rest = core.letters_fit(strings.concatenate({line, " ", rest}, context.temp_allocator), size, w, true), ""
		}
		append(&lines, line)
	}
	y := f32(top) + (f32(cv.h - top) - f32(len(lines)) * size * 1.2) / 2 + size * 0.95
	for line in lines {
		paint_text(cv, line, f32(left) + pad + (w - core.letters_width(line, size, true)) / 2, int(y), size, .White, .Drop, bold = true)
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
	paint_box(cv, r, 3 * lo.u, .Panel, .Panel_Low, 0.95, 0 if bad else 0.25, max(lo.u, 1))
	if bad {
		// A bar down its left.
		paint_fill(cv, {r.x, r.y, max(pt(lo, 3), 2), r.h}, .Bad)
	}
}

// The chosen row's mark: lighter, with a yellow bar at its left.
@(private = "file")
draw_chosen :: proc(lo: Layout, cv: Canvas, r: Rect) {
	paint_fill(cv, r, .White, 0.12)
	paint_fill(cv, {r.x, r.y, max(pt(lo, 3), 2), r.h}, .Title)
}

@(private = "file")
draw_settings :: proc(l: ^Launcher, cv: Canvas) {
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
		of = fmt.tprintf("%s, disc %d", g.title, g.disc + 1)
	}
	paint_text(cv, core.letters_fit(of, lo.small, w), x, y + int(lo.small * 1.5), lo.small, .Soft)
	choices := launcher_choices(l)
	for i in l.row_top ..< min(l.row_top + lo.rows, len(choices)) {
		row := Rect{r.x + pt(lo, 1), lo.set_y + (i - l.row_top) * lo.row_h, r.w - 2 * pt(lo, 1), lo.row_h}
		if i == l.row {
			draw_chosen(lo, cv, row)
		} else if i > l.row_top && i != l.row + 1 {
			paint_fill(cv, {r.x + int(pad), row.y, r.w - 2 * int(pad), max(int(lo.u), 1)}, .White, 0.1)
		}
		value, from, locked := launcher_setting_value(l, choices[i])
		mid := f32(row.y) + f32(row.h) / 2 + lo.body * 0.36
		label := choices[i].label
		lw := core.letters_width(label, lo.body)
		paint_text(cv, label, x, int(mid), lo.body, .Text)
		// Where the value comes from: left of it, or under it with no room.
		size := lo.small * 0.93
		vy := mid
		if from != "" {
			vw, fw := core.letters_width(value, lo.body), core.letters_width(from, size)
			if lw + fw + vw + 40 * lo.u <= w {
				paint_text(cv, from, x + w - vw - 14 * lo.u - fw, int(mid), size, .Soft)
			} else {
				vy -= lo.body * 0.5
				from = core.letters_fit(from, size, w - lw - 14 * lo.u)
				paint_text(cv, from, x + w - core.letters_width(from, size), int(mid + size * 0.72), size, .Soft)
			}
		}
		value = core.letters_fit(value, lo.body, w - lw - 14 * lo.u)
		paint_text(cv, value, x + w - core.letters_width(value, lo.body), int(vy), lo.body, .Soft if locked else .Text)
	}
}

// Where a notice goes, just above the foot.
@(private = "file")
toast_lines :: proc(l: ^Launcher) -> (lines: [2]string, w: f32) {
	lo := l.layout
	most := min(f32(lo.wide_w), 620 * lo.u) - 2 * 14 * lo.u
	rest: string
	lines[0], rest = title_line(l.toast, lo.small, most)
	if rest != "" {
		lines[1] = core.letters_fit(rest, lo.small, most)
	}
	return lines, max(core.letters_width(lines[0], lo.small), core.letters_width(lines[1], lo.small))
}

@(private = "file")
toast_rect :: proc(l: ^Launcher) -> Rect {
	lo := l.layout
	lines, w := toast_lines(l)
	h := pt(lo, 18) + lo.line * (2 if lines[1] != "" else 1)
	box := int(w) + 2 * pt(lo, 14)
	return {(lo.w - box) / 2, lo.footer_y - pt(lo, 8) - h, box, h}
}

@(private = "file")
draw_toast :: proc(l: ^Launcher, cv: Canvas) {
	lo := l.layout
	lines, _ := toast_lines(l)
	r := toast_rect(l)
	draw_panel(lo, cv, r, l.toast_bad)
	for line, i in lines {
		paint_text(cv, line, f32(r.x) + 14 * lo.u, r.y + pt(lo, 9) + int(lo.small) + i * lo.line, lo.small, .Text)
	}
}

// The popup's panel, centred: a heading, what it is for, lines of text, then a
// row per item.
Popup_Box :: struct {
	r:              Rect,
	item_y, item_h: int,
	lines:          int, // lines the text over the rows takes
}

popup_box :: proc(l: ^Launcher) -> (b: Popup_Box) {
	lo := l.layout
	items := launcher_popup_items(l)
	_, _, lines := popup_words(l)
	pad := pt(lo, 18)
	b.r.w = min(pt(lo, 480), lo.w - 2 * pt(lo, 22))
	for line in lines {
		// A line too long for the panel takes 2.
		b.lines += 1 if core.letters_width(line, lo.body) <= f32(b.r.w - 2 * pad) else 2
	}
	head := pad + int(lo.heading * 1.25 + lo.small * 1.6) + b.lines * int(lo.body * 1.45)
	if b.lines > 0 {
		head += pt(lo, 6)
	}
	b.item_h = clamp((lo.h - 2 * pt(lo, 8) - head - pad / 2) / max(len(items), 1), 1, pt(lo, 48))
	b.r.h = head + len(items) * b.item_h + pad / 2
	b.r.x, b.r.y = (lo.w - b.r.w) / 2, max((lo.h - b.r.h) / 2, 0)
	b.item_y = b.r.y + head
	return
}

// The open popup's row at picture point (x, y), or -1: no popup, or a
// point off its rows.
launcher_popup_at :: proc(l: ^Launcher, x, y: int) -> int {
	items := launcher_popup_items(l)
	b := popup_box(l)
	if len(items) == 0 || x < b.r.x || x >= b.r.x + b.r.w || y < b.item_y {
		return -1
	}
	i := (y - b.item_y) / b.item_h
	return i if i < len(items) else -1
}

// The key a popup's row has of its own.
@(private = "file")
popup_key :: proc(l: ^Launcher, item: Popup_Item) -> Prompt {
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

@(private = "file")
draw_popup :: proc(l: ^Launcher, cv: Canvas) {
	lo := l.layout
	b := popup_box(l)
	heading, of, lines := popup_words(l)
	paint_fill(cv, {0, 0, lo.w, lo.h}, .Black, 0.65)
	draw_panel(lo, cv, b.r)
	pad := f32(pt(lo, 18))
	x, w := f32(b.r.x) + pad, f32(b.r.w) - 2 * pad
	y := f32(b.r.y) + pad + lo.heading * 0.85
	paint_text(cv, core.letters_fit(heading, lo.heading, w), x, int(y), lo.heading, .Title)
	y += lo.small * 1.5
	paint_text(cv, core.letters_fit(of, lo.small, w), x, int(y), lo.small, .Soft)
	y += lo.body * 1.7
	for line in lines {
		// A tab: what follows it is at the right.
		if tab := strings.index_byte(line, '\t'); tab >= 0 {
			right := line[tab + 1:]
			paint_text(cv, line[:tab], x, int(y), lo.body, .Text)
			paint_text(cv, right, x + w - core.letters_width(right, lo.body), int(y), lo.body, .Soft)
			y += lo.body * 1.45
			continue
		}
		first, rest := title_line(line, lo.body, w)
		paint_text(cv, first, x, int(y), lo.body, .Text)
		if rest != "" {
			y += lo.body * 1.45
			paint_text(cv, core.letters_fit(rest, lo.body, w), x, int(y), lo.body, .Text)
		}
		y += lo.body * 1.45
	}
	for item, i in launcher_popup_items(l) {
		row := Rect{b.r.x + pt(lo, 1), b.item_y + i * b.item_h, b.r.w - 2 * pt(lo, 1), b.item_h}
		if i == l.popup_row {
			draw_chosen(lo, cv, row)
		} else if i > 0 && i != l.popup_row + 1 {
			paint_fill(cv, {b.r.x + int(pad), row.y, b.r.w - 2 * int(pad), max(int(lo.u), 1)}, .White, 0.1)
		}
		// The key that does the same without the list, for a keyboard.
		if key := popup_key(l, item); key != .None && foot_device() == .Keyboard {
			kw := prompt_width(key, .Keyboard, lo.u, lo.small)
			draw_prompt(cv, lo, key, .Keyboard, x + w - kw / 2, f32(row.y) + f32(row.h) / 2, kw)
		}
		c := Color.Bad if item == .Remove_Yes || item == .Remove else .Text
		paint_text(cv, core.letters_fit(popup_label(l, item), lo.body, w), x, row.y + int(f32(row.h) / 2 + lo.body * 0.36), lo.body, c)
	}
}
