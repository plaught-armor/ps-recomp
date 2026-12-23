#+build !wasi
// The footer's button prompts: each hint names an action with the button
// that does it on the device in use (core.input_device), drawn in code at
// the launcher's glyph scale. The keyboard and mouse get keycaps; a
// PlayStation pad its four face shapes and L1/R1/L2/R2; an Xbox pad lettered
// circles and LB/RB/LT/RT; a Nintendo pad grey letters and L/R/ZL/ZR. A pad
// prompt names SDL's button (launcher_window.odin window_wait), which on a
// Nintendo pad is the button labelled so (core Pad_Control), so the letter
// drawn is the letter on the button pressed. Generic shapes and letters
// only, no maker's artwork. The picture is drawn again on every event, so a
// connect, an unplug or the first press on another device redraws the
// footer at once.
package play

import "ps:core"

// A button a hint shows: a keyboard key, or a controller control by SDL's
// name (A south on Xbox-style pads).
Prompt :: enum u8 {
	None,
	Enter,
	Tab,
	Del,
	Esc,
	Key_X,
	Key_Left,
	Key_Right,
	Key_Bracket_L,
	Key_Bracket_R,
	Key_Page_Up,
	Key_Page_Down,
	Pad_A,
	Pad_B,
	Pad_X,
	Pad_Y,
	Pad_L1,
	Pad_R1,
	Pad_L2,
	Pad_R2,
	Pad_Left_Right, // the d-pad's left and right
}

// One footer hint: up to two buttons each for the keyboard and a pad, and
// the action. A hint with no button for the device in use is not shown on
// it; one with no button at all is text alone (the touch hints).
Hint :: struct {
	key, pad: [2]Prompt,
	label:    string,
}

// A keycap's label; arrows are drawn as shapes.
@(private = "file")
KEY_TEXT := [Prompt]string {
	.None           = "",
	.Enter          = "Enter",
	.Tab            = "Tab",
	.Del            = "Del",
	.Esc            = "Esc",
	.Key_X          = "X",
	.Key_Left       = " ",
	.Key_Right      = " ",
	.Key_Bracket_L  = "[",
	.Key_Bracket_R  = "]",
	.Key_Page_Up    = "PgUp",
	.Key_Page_Down  = "PgDn",
	.Pad_A          = "",
	.Pad_B          = "",
	.Pad_X          = "",
	.Pad_Y          = "",
	.Pad_L1         = "",
	.Pad_R1         = "",
	.Pad_L2         = "",
	.Pad_R2         = "",
	.Pad_Left_Right = "",
}

// The shoulder and trigger labels of each pad family, L1 R1 L2 R2.
@(private = "file")
SHOULDER_TEXT := [core.Input_Device][4]string {
	.Keyboard    = {"L1", "R1", "L2", "R2"},
	.PlayStation = {"L1", "R1", "L2", "R2"},
	.Xbox        = {"LB", "RB", "LT", "RT"},
	.Nintendo    = {"L", "R", "ZL", "ZR"},
}

// The list's hints for disc d of a game with `discs` discs, from what each
// press does there (launcher_step, launcher_y): a missing disc only goes;
// Delete removes only a removable disc; the pad's Y exports a present disc
// and removes a missing one.
list_hints :: proc(d: Library_Disc, discs: int, buf: []Hint) -> []Hint {
	n := 0
	add :: proc(buf: []Hint, n: ^int, h: Hint) {
		if n^ < len(buf) {
			buf[n^] = h
			n^ += 1
		}
	}
	if !d.missing {
		add(buf, &n, {{.Enter, .None}, {.Pad_A, .None}, "play"})
	}
	if discs > 1 {
		add(buf, &n, {{.Key_Bracket_L, .Key_Bracket_R}, {.Pad_L1, .Pad_R1}, "disc"})
	}
	if !d.missing {
		add(buf, &n, {{.Tab, .None}, {.Pad_X, .None}, "settings"})
		add(buf, &n, {{.Key_X, .None}, {.Pad_Y, .None}, "export"})
	}
	if launcher_removable(d) {
		add(buf, &n, {{.Del, .None}, {Prompt.Pad_Y if d.missing else Prompt.None, .None}, "remove"})
	}
	add(buf, &n, {{.Key_Page_Up, .Key_Page_Down}, {.Pad_L2, .Pad_R2}, "page"})
	return buf[:n]
}

// The settings screen's hints; `other` names the scope Tab and X switch to.
settings_hints :: proc(other: string, buf: []Hint) -> []Hint {
	all := [?]Hint {
		{{.Key_Left, .Key_Right}, {.Pad_Left_Right, .None}, "set"},
		{{.Del, .None}, {.Pad_Y, .None}, "clear"},
		{{.Tab, .None}, {.Pad_X, .None}, other},
		{{.Esc, .None}, {.Pad_B, .None}, "back"},
	}
	n := min(len(all), len(buf))
	copy(buf, all[:n])
	return buf[:n]
}

// The hints of `all` that device dev shows, in order, in out.
hints_for :: proc(all: []Hint, dev: core.Input_Device, out: []Hint) -> []Hint {
	n := 0
	for h in all {
		b := h.key if dev == .Keyboard else h.pad
		if (b[0] != .None || (h.key[0] == .None && h.pad[0] == .None)) && n < len(out) {
			out[n] = h
			n += 1
		}
	}
	return out[:n]
}

// The width of button p in glyph cells.
prompt_cells :: proc(p: Prompt) -> int {
	#partial switch p {
	case .None:
		return 0
	case .Pad_A, .Pad_B, .Pad_X, .Pad_Y, .Pad_Left_Right, .Key_Left, .Key_Right:
		return 2
	case .Pad_L1, .Pad_R1, .Pad_L2, .Pad_R2:
		return 3
	}
	return len(KEY_TEXT[p]) + 1
}

// The width of hint h in glyph cells on device dev: its buttons, a space,
// its action.
hint_cells :: proc(h: Hint, dev: core.Input_Device) -> int {
	b := h.key if dev == .Keyboard else h.pad
	icons := prompt_cells(b[0]) + prompt_cells(b[1])
	return icons + (1 if icons > 0 else 0) + len(h.label)
}

// How many leading hints fit in `most` glyph cells, two cells apart, and
// their width: a narrow window drops whole hints rather than cutting one,
// and keeps the first even when it does not fit.
hints_fit :: proc(hints: []Hint, dev: core.Input_Device, most: int) -> (n, cells: int) {
	for h, i in hints {
		w := hint_cells(h, dev) + (2 if i > 0 else 0)
		if i > 0 && cells + w > most {
			break
		}
		n, cells = i + 1, cells + w
	}
	return
}

// Shapes a prompt is drawn from, in units of the glyph scale from the
// button's centre (u right, v down).
@(private = "file")
Shape :: enum u8 {
	Disc, // a face button
	Cross,
	Ring,
	Square,
	Triangle,
	Arrow_Left,
	Arrow_Right,
	Dpad_Up_Down, // the d-pad's arms not meant
	Dpad_Left_Right, // the ones meant
}

// Whether (u, v) is inside shape sh of a box half hw units wide.
@(private = "file")
inside :: proc(sh: Shape, u, v: f32) -> bool {
	au, av := abs(u), abs(v)
	switch sh {
	case .Disc:
		return u * u + v * v <= 4.75 * 4.75
	case .Cross:
		return au <= 2.6 && av <= 2.6 && (abs(u - v) <= 0.95 || abs(u + v) <= 0.95)
	case .Ring:
		r := u * u + v * v
		return r >= 1.8 * 1.8 && r <= 2.9 * 2.9
	case .Square:
		m := max(au, av)
		return m >= 1.55 && m <= 2.6
	case .Triangle:
		// Upward, apex at v = -2.9, base at v = 2.1; the hole's edges sit
		// about a unit in.
		out := v <= 2.1 && au <= (v + 2.9) * 0.62
		hole := v <= 1.1 && au <= (v + 1.25) * 0.62
		return out && !hole
	case .Arrow_Left:
		return u >= -2 && u <= 1.5 && av <= (u + 2) * 0.72
	case .Arrow_Right:
		return u <= 2 && u >= -1.5 && av <= (2 - u) * 0.72
	case .Dpad_Up_Down:
		return au <= 1.4 && av <= 4.6
	case .Dpad_Left_Right:
		return av <= 1.4 && au <= 4.6 && au > 1.4
	}
	return false
}

// Paint shape sh in colour c over the w x h box at (x, y), centred on it.
@(private = "file")
paint :: proc(px: []u32, lo: Layout, sh: Shape, c: Color, x, y, w, h: int) {
	s := f32(lo.scale)
	cx, cy := f32(x) + f32(w) / 2, f32(y) + f32(h) / 2
	rows := len(px) / lo.w
	for py in max(y, 0) ..< min(y + h, rows) {
		for qx in max(x, 0) ..< min(x + w, lo.w) {
			if inside(sh, (f32(qx) + 0.5 - cx) / s, (f32(py) + 0.5 - cy) / s) {
				px[py * lo.w + qx] = u32(c)
			}
		}
	}
}

// A rounded box filling (x, y, w, h) less a unit's margin, edged in `edge`
// a unit wide (none when edge == fill), corners of radius 2 units.
@(private = "file")
cap_box :: proc(px: []u32, lo: Layout, x, y, w, h: int, fill_c, edge: Color) {
	s := lo.scale
	rows := len(px) / lo.w
	r := 2 * s
	x0, y0, x1, y1 := x + s, y, x + w - s, y + h // [x0, x1) x [y0, y1)
	for py in max(y0, 0) ..< min(y1, rows) {
		for qx in max(x0, 0) ..< min(x1, lo.w) {
			// Distance past the corner circle's centre, in pixels.
			dx := max(x0 + r - qx - 1, qx - (x1 - r), 0)
			dy := max(y0 + r - py - 1, py - (y1 - r), 0)
			if dx * dx + dy * dy > r * r {
				continue
			}
			ex := min(qx - x0, x1 - 1 - qx)
			ey := min(py - y0, y1 - 1 - py)
			near := min(ex, ey) < s || (dx * dx + dy * dy > (r - s) * (r - s) && dx > 0 && dy > 0)
			px[py * lo.w + qx] = u32(edge if near else fill_c)
		}
	}
}

// Draw str centred in the box (x, y, w, h) in colour c.
@(private = "file")
centred :: proc(px: []u32, lo: Layout, str: string, c: Color, x, y, w, h: int) {
	step := core.FONT_GLYPH * lo.scale
	tx := x + (w - len(str) * step) / 2
	ty := y + (h - step) / 2
	for ch, i in transmute([]u8)str {
		core.font_glyph(px, lo.w, ch, tx + i * step, ty, u32(c), lo.scale)
	}
}

// Draw button p for device dev in the box (x, y, w, line).
draw_prompt :: proc(px: []u32, lo: Layout, p: Prompt, dev: core.Input_Device, x, y, w: int) {
	h := lo.line
	#partial switch p {
	case .Pad_A, .Pad_B, .Pad_X, .Pad_Y:
		k := int(p) - int(Prompt.Pad_A)
		if dev == .PlayStation {
			// Cross south, circle east, square west, triangle north.
			SHAPES := [4]Shape{.Cross, .Ring, .Square, .Triangle}
			COLOURS := [4]Color{.PS_Cross, .PS_Circle, .PS_Square, .PS_Triangle}
			paint(px, lo, .Disc, .Pad_Face, x, y, w, h)
			paint(px, lo, SHAPES[k], COLOURS[k], x, y, w, h)
			return
		}
		LETTERS := [4]string{"A", "B", "X", "Y"}
		XBOX := [4]Color{.Xbox_A, .Xbox_B, .Xbox_X, .Xbox_Y}
		paint(px, lo, .Disc, XBOX[k] if dev == .Xbox else .Nintendo_Face, x, y, w, h)
		centred(px, lo, LETTERS[k], .Shadow, x + lo.scale / 2, y + lo.scale / 2, w, h)
	case .Pad_L1, .Pad_R1, .Pad_L2, .Pad_R2:
		cap_box(px, lo, x, y, w, h, .Pad_Face, .Pad_Face)
		centred(px, lo, SHOULDER_TEXT[dev][int(p) - int(Prompt.Pad_L1)], .White, x, y, w, h)
	case .Pad_Left_Right:
		paint(px, lo, .Dpad_Up_Down, .Dim, x, y, w, h)
		paint(px, lo, .Dpad_Left_Right, .White, x, y, w, h)
	case:
		cap_box(px, lo, x, y, w, h, .Key_Face, .Dim)
		if p == .Key_Left || p == .Key_Right {
			paint(px, lo, .Arrow_Left if p == .Key_Left else .Arrow_Right, .White, x, y, w, h)
		} else {
			centred(px, lo, KEY_TEXT[p], .White, x, y, w, h)
		}
	}
}
