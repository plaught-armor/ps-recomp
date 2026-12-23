// The foot: the round buttons and what each does (docs/look.md). Each hint
// names an action with the button that does it on the device in use
// (State.device), drawn in code: a keyboard gets keycaps; a PlayStation
// pad, and a finger, the four face shapes and L1/R1; an Xbox pad letters in its
// colours and LB/RB; a Nintendo pad grey letters and L/R. A pad prompt names
// SDL's button (play/launcher_window.odin window_event), which on a Nintendo pad is
// the button labelled so (core Pad_Control), so the letter drawn is the letter
// on the button pressed. Generic shapes and letters only, no maker's artwork.
// The picture is drawn again on every event, so a connect, an unplug or the
// first press on another device changes the foot at once. Each hint is a button
// too, for a finger or the mouse (foot_at).
package launcher

import "core:math"

// A button a hint shows: a keyboard key, or a controller control by SDL's
// name (A south on Xbox-style pads).
Prompt :: enum u8 {
	None,
	Enter,
	Key_S,
	Key_A,
	Key_X,
	Page_Up,
	Page_Down,
	Tab,
	Del,
	Esc,
	Key_Bracket_L,
	Key_Bracket_R,
	Pad_A,
	Pad_B,
	Pad_X,
	Pad_Y,
	Pad_L1,
	Pad_R1,
	Pad_L2,
	Pad_R2,
}

// One hint of the foot: up to two buttons each for the keyboard and a pad, what
// is written after them, and what a press of it does.
Hint :: struct {
	key, pad: [2]Prompt,
	label:    string,
	action:   Action,
}

// A keycap's label.
@(private = "file")
KEY_TEXT := [Prompt]string {
	.None          = "",
	.Enter         = "Enter",
	.Key_S         = "S",
	.Key_A         = "A",
	.Key_X         = "X",
	.Page_Up       = "PgUp",
	.Page_Down     = "PgDn",
	.Tab           = "Tab",
	.Del           = "Del",
	.Esc           = "Esc",
	.Key_Bracket_L = "[",
	.Key_Bracket_R = "]",
	.Pad_A         = "",
	.Pad_B         = "",
	.Pad_X         = "",
	.Pad_Y         = "",
	.Pad_L1        = "",
	.Pad_R1        = "",
	.Pad_L2        = "",
	.Pad_R2        = "",
}

// The shoulder labels of each pad family, L1 R1 L2 R2.
@(private = "file")
SHOULDER_TEXT := [Device][4]string {
	.Keyboard    = {"L1", "R1", "L2", "R2"},
	.PlayStation = {"L1", "R1", "L2", "R2"},
	.Xbox        = {"LB", "RB", "LT", "RT"},
	.Nintendo    = {"L", "R", "ZL", "ZR"},
	.Touch       = {"L1", "R1", "L2", "R2"},
}

// The device whose buttons are drawn: a finger's are a PlayStation pad's.
foot_device :: proc(l: ^State) -> Device {
	return .PlayStation if l.device == .Touch else l.device
}

// The list's hints for a game with `discs` discs, whose chosen one is there or
// `missing` and cannot play, or for the blank disc, and with more rows than
// show, `paged`, what moves a page.
list_hints :: proc(inserting, missing: bool, discs: int, paged: bool, buf: []Hint) -> []Hint {
	page := Hint{{.Page_Up, .Page_Down}, {.Pad_L2, .Pad_R2}, "Page", .Page_Down}
	if inserting {
		buf[0] = {{.Enter, .None}, {.Pad_A, .None}, "Insert a disc", .Ok}
		buf[1] = page
		return buf[:2 if paged else 1]
	}
	n := 0
	if !missing {
		buf[n], n = {{.Enter, .None}, {.Pad_A, .None}, "Play", .Ok}, n + 1
	}
	buf[n], n = {{.Key_S, .None}, {.Pad_Y, .None}, "Options", .Actions}, n + 1
	buf[n], n = {{.Key_A, .None}, {.Pad_X, .None}, "Saves", .Saves}, n + 1
	if discs > 1 {
		buf[n], n = {{.Key_Bracket_L, .Key_Bracket_R}, {.Pad_L1, .Pad_R1}, "Disc", .Next_Disc}, n + 1
	}
	if paged {
		buf[n], n = page, n + 1
	}
	return buf[:n]
}

// The settings screen's hints; `other` names the scope Tab and X switch to.
settings_hints :: proc(other: string, buf: []Hint) -> []Hint {
	buf[0] = {{.Enter, .None}, {.Pad_A, .None}, "Change", .Ok}
	buf[1] = {{.Tab, .None}, {.Pad_X, .None}, other, .Menu}
	buf[2] = {{.Del, .None}, {.Pad_Y, .None}, "Clear", .Remove}
	buf[3] = {{.Esc, .None}, {.Pad_B, .None}, "Back", .Back}
	return buf[:4]
}

// The width of button p on device dev, u pixels a point, letters `size` high.
prompt_width :: proc(p: Prompt, dev: Device, u, size: f32) -> f32 {
	#partial switch p {
	case .None:
		return 0
	case .Pad_A, .Pad_B, .Pad_X, .Pad_Y:
		return 30 * u
	case .Pad_L1, .Pad_R1, .Pad_L2, .Pad_R2:
		return 40 * u
	}
	return max(letters_width(KEY_TEXT[p], size) + 16 * u, 30 * u)
}

// The shape on a PlayStation pad's face button.
Face :: enum u8 {
	Cross,
	Circle,
	Square,
	Triangle,
}

// A hint as it is laid out: where it answers, and the size of its words.
Foot_Button :: struct {
	r:    Rect,
	hint: Hint,
}

// Where the foot's buttons are, in buf, and their words' size. The words shrink
// until all fit; what still does not is left out from the end, whole, Back the
// last to go.
foot_buttons :: proc(l: ^State, dev: Device, buf: []Foot_Button) -> (out: []Foot_Button, size: f32) {
	lo := l.layout
	hb: [8]Hint
	hints: []Hint
	if l.screen == .Settings {
		hints = settings_hints("This disc" if l.scope == .Global else "All discs", hb[:])
	} else {
		// A finger drags the grid, and needs no button to page.
		paged := grid_lines(l) > lo.grid_rows && l.device != .Touch
		if l.on_resume {
			hb[0] = {{.Enter, .None}, {.Pad_A, .None}, "Continue", .Ok}
			hints = hb[:1]
		} else {
			hints = list_hints(inserting(l), len(l.about) > 0 && l.about[l.sel].missing, len(l.games[l.game].discs) if len(l.games) > 0 else 0, paged, hb[:])
		}
	}
	pad := 6 * lo.u // round each, for a finger
	gap := 42 * lo.u - 2 * pad if lo.large else 10 * lo.u
	if lo.w > 0 && !lo.narrow && !lo.large {
		gap = 24 * lo.u - 2 * pad
	}
	size = lo.foot
	n := len(hints)
	widths: [8]f32
	total: f32
	for {
		total = -gap
		for h, i in hints[:n] {
			b := h.key if dev == .Keyboard else h.pad
			// The caps' letters are the small size's, whatever the words are.
			widths[i] = 2 * pad + prompt_width(b[0], dev, lo.u, lo.small) + prompt_width(b[1], dev, lo.u, lo.small) + 9 * lo.u + letters_width(h.label, size)
			total += widths[i] + gap
		}
		if total <= f32(lo.w) - 2 * 8 * lo.u || n <= 1 {
			break
		}
		// The page is what a small picture does without first.
		if hints[n - 1].action == .Page_Down {
			n -= 1
		} else if size > lo.foot * 0.72 {
			size *= 0.94
		} else {
			// The way out stays.
			if hints[n - 1].action == .Back {
				hints[n - 2] = hints[n - 1]
			}
			n -= 1
		}
	}
	x := f32(lo.margin) - pad
	if lo.narrow {
		// Across the width.
		room := f32(lo.wide_w) + 2 * pad
		if n > 1 {
			gap += max(room - total, 0) / f32(n - 1)
			x = min(x, (f32(lo.w) - total) / 2) if total > room else x
		} else {
			x = (f32(lo.w) - total) / 2
		}
	}
	for h, i in hints[:n] {
		buf[i] = {{int(x), lo.footer_y, int(widths[i]), lo.foot_h}, h}
		x += widths[i] + gap
	}
	return buf[:n], size
}

// What a press at picture point (x, y) of the foot does, None off its buttons.
foot_at :: proc(l: ^State, x, y: int) -> (Action, Rect) {
	buf: [8]Foot_Button
	buttons, _ := foot_buttons(l, foot_device(l), buf[:])
	for b in buttons {
		if rect_has(b.r, x, y) {
			return b.hint.action, b.r
		}
	}
	return .None, {}
}

draw_foot :: proc(l: ^State, cv: Canvas) {
	lo := l.layout
	dev := foot_device(l)
	buf: [8]Foot_Button
	buttons, size := foot_buttons(l, dev, buf[:])
	for b in buttons {
		x := f32(b.r.x) + 6 * lo.u
		cy := f32(b.r.y) + f32(b.r.h) / 2
		for p in (b.hint.key if dev == .Keyboard else b.hint.pad) {
			if p != .None {
				w := prompt_width(p, dev, lo.u, lo.small)
				draw_prompt(cv, lo, p, dev, x + w / 2, cy, w, b.r == l.pushed)
				x += w
			}
		}
		paint_text(cv, b.hint.label, x + 9 * lo.u, int(cy + size * 0.36), size, .Text, .Drop)
	}
}

// str in the middle of (cx, cy).
@(private)
centred :: proc(cv: Canvas, str: string, cx, cy, size: f32, c: Color, bold := false) {
	paint_text(cv, str, cx - letters_width(str, size, bold) / 2 + LETTER_SPACE * size / 2, int(math.floor(cy + size * LETTER_CAP / 2 + 0.5)), size, c, bold = bold)
}

// Draw button p for device dev, its middle at (cx, cy), w wide.
draw_prompt :: proc(cv: Canvas, lo: Layout, p: Prompt, dev: Device, cx, cy, w: f32, pushed := false) {
	u := lo.u
	#partial switch p {
	case .Pad_A, .Pad_B, .Pad_X, .Pad_Y:
		k := int(p) - int(Prompt.Pad_A)
		// A round one, 15 points across half, in a picture with room for its
		// shadow.
		n := int(44 * u) + 1
		x, y := int(cx - f32(n) / 2 + 0.5), int(cy - f32(n) / 2 + 0.5)
		t := target_make(n, n)
		s := 15 * u / 24
		high: f32 = 16.8 * LOW_SIN * s
		d: f32 = 7 if pushed else 0
		round_draw(&t, {far = 3200, sn = LOW_SIN, cs = LOW_COS, k = s, mid = {cx - f32(x), cy - f32(y) + high / 2}}, d, 20, KEY_BLACK)
		paint_picture(cv, t.px, n, x, y)
		top := cy - high / 2 + d * LOW_SIN * s
		if dev == .PlayStation {
			// Cross south, circle east, square west, triangle north.
			SHAPES := [4]Face{.Cross, .Circle, .Square, .Triangle}
			draw_symbol(cv, SHAPES[k], cx, top, 7.4 * u, 1.9 * u)
			return
		}
		LETTERS := [4]string{"A", "B", "X", "Y"}
		XBOX := [4]Color{.Xbox_A, .Xbox_B, .Xbox_X, .Xbox_Y}
		centred(cv, LETTERS[k], cx, top, 17 * u, XBOX[k] if dev == .Xbox else .Text)
	case:
		h := 28 * u
		up := paint_button(cv, {int(cx - w / 2 + u), int(cy - h / 2), int(w - 2 * u), int(h)}, u, 4 if pushed else 0)
		text := KEY_TEXT[p]
		if p >= .Pad_L1 {
			text = SHOULDER_TEXT[dev][int(p) - int(Prompt.Pad_L1)]
		}
		centred(cv, text, cx, cy - up, 14 * u, .Text)
	}
}

// A face button's shape in its colour, `half` from its middle to its edge; in
// black for what goes under it.
draw_symbol :: proc(cv: Canvas, b: Face, cx, cy, half, thick: f32, under := false) {
	#partial switch b {
	case .Cross:
		d := 0.82 * half
		paint_lines(cv, {{{cx - d, cy - d}, {cx + d, cy + d}}, {{cx - d, cy + d}, {cx + d, cy - d}}}, thick, .Black if under else .Cross)
	case .Circle:
		paint_ring(cv, cx, cy, 0.95 * half, thick, .Black if under else .Circle)
	case .Square:
		d := 0.8 * half
		a, b, c, e := [2]f32{cx - d, cy - d}, [2]f32{cx + d, cy - d}, [2]f32{cx + d, cy + d}, [2]f32{cx - d, cy + d}
		paint_lines(cv, {{a, b}, {b, c}, {c, e}, {e, a}}, thick, .Black if under else .Square)
	case .Triangle:
		// Its middle a little low, or it looks high.
		a, b, c := [2]f32{cx, cy - 0.98 * half}, [2]f32{cx + half, cy + 0.72 * half}, [2]f32{cx - half, cy + 0.72 * half}
		paint_lines(cv, {{a, b}, {b, c}, {c, a}}, thick, .Black if under else .Triangle)
	}
}
