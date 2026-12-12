#+build !wasi
// The launcher's footer: a button per action the screen offers, labelled for
// the input device that last sent input (launcher_window.odin sets it). The
// keyboard's buttons show each action's key cap and word, a controller's its
// own face button or shoulder (PlayStation, Xbox or Nintendo) and word, the
// mouse's and touch's the word alone. The labels change, never what a
// button or key does. Every button is a click and tap target too
// (launcher_pointer.odin); its glyphs are drawn here, no pictures.
package play

import "core:math"

// The device that last sent the launcher input.
Input_Device :: enum u8 {
	Keys,
	Pad,
	Mouse, // the mouse or a finger
}

// Whose face buttons a controller has: its labels.
Pad_Kind :: enum u8 {
	Xbox, // and any other
	PlayStation,
	Nintendo,
}

// A controller button as SDL names it: A the bottom face button (Nintendo's
// labelled A under SDL's button labels), B the right, X the left, Y the top.
Pad_Button :: enum u8 {
	A,
	B,
	X,
	Y,
	L1,
	R1,
	L2,
	R2,
	Start,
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

// A footer button's action, its word, its keyboard key ("" for none: the
// word alone), its controller button, and when it shows.
Hint :: struct {
	action: Action,
	word:   string,
	key:    string,
	pad:    Pad_Button,
	when_:  Hint_When,
}

// The list screen's buttons and the settings screen's, left to right, as
// launcher_window.odin maps keys and buttons to actions.
@(rodata)
LIST_HINTS := [?]Hint {
	{.Page_Up, "Page up", "PgUp", .L2, .Always},
	{.Page_Down, "Page down", "PgDn", .R2, .Always},
	{.Prev_Disc, "Prev disc", "[", .L1, .Set},
	{.Next_Disc, "Next disc", "]", .R1, .Set},
	{.Ok, "Play", "Enter", .A, .Always},
	{.Menu, "Settings", "Tab", .X, .Present},
	{.Export, "Export", "X", .Y, .Present},
	{.Remove, "Remove", "Del", .Y, .Missing},
}

@(rodata)
SETTINGS_HINTS := [?]Hint {
	{.Page_Up, "Page up", "PgUp", .L2, .Always},
	{.Page_Down, "Page down", "PgDn", .R2, .Always},
	{.Remove, "Clear", "Del", .Y, .Always},
	{.Menu, "All discs", "Tab", .X, .Disc_Scope},
	{.Menu, "This disc", "Tab", .X, .Global_Scope},
	{.Launch, "Play", "", .Start, .Always},
	{.Back, "Back", "Esc", .B, .Always},
}

MAX_BUTTONS :: max(len(LIST_HINTS), len(SETTINGS_HINTS))

// A footer button: its label (mark, the key cap or controller button drawn
// mark_w wide, then word; "" when the footer is too narrow for every
// word), the box it is drawn in, and the wider rectangle that takes a
// point, every one from a little above the footer to the picture's bottom
// and meeting its neighbours, so a finger finds it.
Button :: struct {
	action:       Action,
	word:         string,
	mark:         string,
	pad:          Pad_Button,
	mark_w:       int,
	box_x, box_y: int,
	box_w, box_h: int,
	hit_x, hit_y: int,
	hit_w, hit_h: int,
}

// The label of controller button b on a kind controller, for a button drawn
// as text: its shoulders and Start, and Xbox and Nintendo face buttons'
// letters. PlayStation face buttons are shapes (pad_glyph).
pad_name :: proc(kind: Pad_Kind, b: Pad_Button) -> string {
	@(static, rodata)
	NAMES := [Pad_Kind][Pad_Button]string {
		.Xbox        = {.A = "A", .B = "B", .X = "X", .Y = "Y", .L1 = "LB", .R1 = "RB", .L2 = "LT", .R2 = "RT", .Start = "Menu"},
		.PlayStation = {.A = "", .B = "", .X = "", .Y = "", .L1 = "L1", .R1 = "R1", .L2 = "L2", .R2 = "R2", .Start = "Options"},
		.Nintendo    = {.A = "A", .B = "B", .X = "X", .Y = "Y", .L1 = "L", .R1 = "R", .L2 = "ZL", .R2 = "ZR", .Start = "+"},
	}
	return NAMES[kind][b]
}

// A face button is round; a shoulder or Start a pill.
@(private = "file")
pad_face :: proc(b: Pad_Button) -> bool {
	return b <= .Y
}

// The text a mark's cap or pill holds: em pixels an em.
@(private = "file")
mark_em :: proc(lo: Layout) -> int {
	return max(lo.em_small * 3 / 4, 1)
}

// The footer's buttons on l's screen, labelled for l.device, right-aligned
// at the right margin; none with an empty library.
launcher_buttons :: proc(l: ^Launcher) -> (b: [MAX_BUTTONS]Button, n: int) {
	if len(l.discs) == 0 {
		return
	}
	lo := l.layout
	s := lo.scale
	d := lo.line_small // a mark's height
	pad, space, gap := 3 * s, 3 * s, 6 * s
	hints := LIST_HINTS[:] if l.screen == .List else SETTINGS_HINTS[:]
	for h in hints {
		if !hint_shows(l, h.when_) {
			continue
		}
		bt := Button {
			action = h.action,
			word   = h.word,
			pad    = h.pad,
		}
		switch l.device {
		case .Keys:
			bt.mark = h.key
		case .Pad:
			bt.mark = pad_name(l.pad, h.pad)
		case .Mouse:
		}
		if l.device == .Pad && pad_face(h.pad) {
			bt.mark_w = d
		} else if bt.mark != "" {
			bt.mark_w = max(sans_width(bt.mark, mark_em(lo)) + d * 2 / 3, d)
		}
		b[n], n = bt, n + 1
	}
	width :: proc(bt: Button, lo: Layout, pad, space: int) -> int {
		w := 2 * pad + bt.mark_w + sans_width(bt.word, lo.em_small)
		return w + space if bt.mark_w > 0 && bt.word != "" else w
	}
	// Too narrow a footer drops words from the left, where a mark stands
	// for its button.
	for i in 0 ..= n {
		total := (n - 1) * gap
		for j in 0 ..< n {
			total += width(b[j], lo, pad, space)
		}
		if total <= lo.wide_w || i == n {
			break
		}
		if b[i].mark_w > 0 {
			b[i].word = ""
		}
	}
	x := lo.w - lo.margin
	for i := n - 1; i >= 0; i -= 1 {
		w := width(b[i], lo, pad, space)
		x -= w
		top := lo.footer_y - 2 * s
		b[i].box_x, b[i].box_y, b[i].box_w, b[i].box_h = x, lo.footer_y, w, lo.footer_h
		b[i].hit_x, b[i].hit_y, b[i].hit_w, b[i].hit_h = x - gap / 2, top, w + gap, lo.h - top
		x -= gap
	}
	return b, n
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

// The footer's colours: a key cap light with dark text, a controller
// button dark with its colour; a PlayStation symbol's and an Xbox letter's
// colours by button.
@(private = "file")
CAP :: 0xd8dade
@(private = "file")
CAP_TEXT :: 0x202228
@(private = "file")
PAD_DARK :: 0x2a2c34
@(private = "file")
PS_COLORS := [4]u32{0x7ca6e8, 0xe86868, 0xe090d0, 0x48c8a8} // cross, circle, square, triangle
@(private = "file")
XBOX_COLORS := [4]u32{0x60c040, 0xe04040, 0x4080e0, 0xe8c020} // A, B, X, Y

// The footer's buttons (launcher_buttons): a mouse's on boxes, the others
// bare as the PS2 browser's, each a lighter box under the mouse and lighter
// again pressed.
draw_buttons :: proc(l: ^Launcher, px: []u32) {
	lo := l.layout
	hover := launcher_hover(l)
	b, n := launcher_buttons(l)
	s, d := lo.scale, lo.line_small
	for i in 0 ..< n {
		bt := b[i]
		at := Target{kind = .Button, action = bt.action}
		if l.press == at {
			fill(px, lo.w, bt.box_x, bt.box_y, bt.box_w, bt.box_h, .Press)
		} else if hover == at {
			fill(px, lo.w, bt.box_x, bt.box_y, bt.box_w, bt.box_h, .Select)
		} else if l.device == .Mouse {
			fill(px, lo.w, bt.box_x, bt.box_y, bt.box_w, bt.box_h, .Button)
		}
		x := bt.box_x + 3 * s
		my := bt.box_y + (bt.box_h - d) / 2
		if bt.mark_w > 0 {
			draw_mark(px, lo, l.device, l.pad, bt, x, my)
			x += bt.mark_w + 3 * s
		}
		if bt.word != "" {
			shadow_text(px, lo, x, my, bt.word, lo.em_small, u32(Color.White))
		}
	}
}

// Button bt's mark at (x, y), lo.line_small high: a key cap, a controller's
// face button, or its shoulder or Start as a pill.
@(private = "file")
draw_mark :: proc(px: []u32, lo: Layout, device: Input_Device, kind: Pad_Kind, bt: Button, x, y: int) {
	d := lo.line_small
	em := mark_em(lo)
	if device == .Pad && pad_face(bt.pad) {
		r := f32(d) / 2
		cx, cy := f32(x) + r, f32(y) + r
		shape(px, lo, .Disc, cx, cy, r, PAD_DARK)
		if kind == .PlayStation {
			k := int(bt.pad)
			// PS order by SDL button: A cross, B circle, X square, Y triangle.
			shape(px, lo, Shape(int(Shape.Cross) + k), cx, cy, r * 0.55, PS_COLORS[k])
			return
		}
		color := XBOX_COLORS[int(bt.pad)] if kind == .Xbox else u32(Color.White)
		centred_text(px, lo, cx, cy, bt.mark, max(d * 2 / 3, 1), color)
		return
	}
	cx, cy := f32(x) + f32(bt.mark_w) / 2, f32(y) + f32(d) / 2
	if device == .Keys {
		pill(px, lo, x, y, bt.mark_w, d, f32(d) / 4, CAP)
		centred_text(px, lo, cx, cy, bt.mark, em, CAP_TEXT)
	} else {
		pill(px, lo, x, y, bt.mark_w, d, f32(d) / 2, PAD_DARK)
		centred_text(px, lo, cx, cy, bt.mark, em, u32(Color.White))
	}
}

// str em pixels an em, its middle at (cx, cy): its capitals' middle.
@(private = "file")
centred_text :: proc(px: []u32, lo: Layout, cx, cy: f32, str: string, em: int, color: u32) {
	ascent, _ := sans_line(em)
	cap := f32(em) * SANS_CAP
	x := int(math.round(cx - f32(sans_width(str, em)) / 2))
	y := int(math.round(cy + cap / 2)) - ascent
	_ = sans_draw(px, lo.w, x, y, str, em, color)
}

// A capital's height, of an em (Fira Sans's 689 units of 1000).
@(private = "file")
SANS_CAP :: 0.689

// str em pixels an em at (x, y) in color over a Shadow a pixel down and
// right, a pixel at each scale.
shadow_text :: proc(px: []u32, lo: Layout, x, y: int, str: string, em: int, color: u32) -> int {
	_ = sans_draw(px, lo.w, x + lo.scale, y + lo.scale, str, em, u32(Color.Shadow))
	return sans_draw(px, lo.w, x, y, str, em, color)
}

// The glyph shapes drawn by their distance from each pixel's middle, so
// their edges are antialiased at any scale. Cross to Triangle are the
// PlayStation symbols in SDL button order.
@(private = "file")
Shape :: enum u8 {
	Disc,
	Cross,
	Ring,
	Square,
	Triangle,
}

// Shape sh of radius r centred at (cx, cy) in color, over what is there.
@(private = "file")
shape :: proc(px: []u32, lo: Layout, sh: Shape, cx, cy, r: f32, color: u32) {
	t := max(r * 0.28, 1) // a symbol's stroke
	for y in max(int(cy - r - 1), 0) ..< min(int(cy + r + 2), lo.h) {
		for x in max(int(cx - r - 1), 0) ..< min(int(cx + r + 2), lo.w) {
			p := [2]f32{f32(x) + 0.5 - cx, f32(y) + 0.5 - cy}
			dist: f32
			switch sh {
			case .Disc:
				dist = math.sqrt(p.x * p.x + p.y * p.y) - r
			case .Ring:
				dist = abs(math.sqrt(p.x * p.x + p.y * p.y) - r * 0.85) - t / 2
			case .Square:
				a := r * 0.75
				dist = abs(max(abs(p.x), abs(p.y)) - a) - t / 2
			case .Cross:
				a := r * 0.8
				dist = min(segment(p, {-a, -a}, {a, a}), segment(p, {-a, a}, {a, -a})) - t / 2
			case .Triangle:
				a, b, c := [2]f32{0, -r * 0.85}, [2]f32{r * 0.85, r * 0.6}, [2]f32{-r * 0.85, r * 0.6}
				dist = min(segment(p, a, b), segment(p, b, c), segment(p, c, a)) - t / 2
			}
			if cover := clamp(0.5 - dist, 0, 1); cover > 0 {
				px[y * lo.w + x] = blend(px[y * lo.w + x], color, cover)
			}
		}
	}
}

// A rounded rectangle w by h at (x, y), its corners radius rr, in color.
@(private = "file")
pill :: proc(px: []u32, lo: Layout, x, y, w, h: int, rr: f32, color: u32) {
	hw, hh := f32(w) / 2, f32(h) / 2
	cx, cy := f32(x) + hw, f32(y) + hh
	for py in max(y, 0) ..< min(y + h, lo.h) {
		for qx in max(x, 0) ..< min(x + w, lo.w) {
			qa := abs(f32(qx) + 0.5 - cx) - (hw - rr)
			qb := abs(f32(py) + 0.5 - cy) - (hh - rr)
			out := math.sqrt(max(qa, 0) * max(qa, 0) + max(qb, 0) * max(qb, 0))
			dist := out + min(max(qa, qb), 0) - rr
			if cover := clamp(0.5 - dist, 0, 1); cover > 0 {
				px[py * lo.w + qx] = blend(px[py * lo.w + qx], color, cover)
			}
		}
	}
}

// How far p is from the segment a to b.
@(private = "file")
segment :: proc(p, a, b: [2]f32) -> f32 {
	ab, ap := b - a, p - a
	t := clamp((ap.x * ab.x + ap.y * ab.y) / max(ab.x * ab.x + ab.y * ab.y, 1e-6), 0, 1)
	q := ap - ab * t
	return math.sqrt(q.x * q.x + q.y * q.y)
}
