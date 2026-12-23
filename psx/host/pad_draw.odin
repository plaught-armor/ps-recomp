// The touch controls' picture over the port's: the console's pad
// (core/touch_draw.odin), or the port's own buttons and stick, made here at
// the screen's own pixels from the layout the touches are tested against, so
// what shows is what answers.
//
// The pad lies on the whole screen, over the picture and beside it, so the
// renderer's logical canvas is dropped while it is drawn: the pad does not
// move or resize with the picture or the Detail setting.
package psx_host

import "core:fmt"
import "core:math"
import "ps:core"
import sdl "vendor:sdl2"

// The port's buttons drawn so far, kept by their looks.
@(private)
custom_art: struct {
	sprites: [CUSTOM_SPRITES]Custom_Sprite,
	n:       int,
}

@(private)
CUSTOM_SPRITES :: 96

@(private)
Custom_Look :: struct {
	label:  string,
	icon:   u8,
	glyph:  Touch_Glyph,
	hw, hh: i32,
	held:   bool,
}

@(private)
Custom_Sprite :: struct {
	look: Custom_Look,
	s:    core.Pad_Sprite,
}

@(private)
custom_forget :: proc() {
	for c in custom_art.sprites[:custom_art.n] {
		if c.s.tex != nil {
			sdl.DestroyTexture(c.s.tex)
		}
	}
	custom_art.n = 0
}

// A button of the port's: a circle with a picture over its caption, or a pill
// with a word.
@(private)
custom_sprite :: proc(look: Custom_Look) -> core.Pad_Sprite {
	for c in custom_art.sprites[:custom_art.n] {
		if c.look == look {
			return c.s
		}
	}
	if custom_art.n == CUSTOM_SPRITES {
		custom_forget()
	}
	half := [2]f32{f32(look.hw), f32(look.hh)}
	r := min(half.x, half.y)
	drop := 0.07 * r
	cv, mid := core.canvas_make(2 * (half.x + drop), 2 * (half.y + drop))
	shape := core.Pad_Box{mid, half, r}
	rim := max(2, 0.09 * r)
	core.canvas_paint(&cv, core.Pad_Box{mid + {0, drop}, half, r}, core.BTN_SHADE)
	core.canvas_paint(&cv, shape, look.held ? core.BTN_BODY_HELD : core.BTN_BODY)
	core.canvas_paint(&cv, shape, look.held ? core.BTN_RING_HELD : core.BTN_RING, rim = rim)
	core.canvas_paint(&cv, core.Pad_Box{mid, half - 1.8 * rim, r - 1.8 * rim}, core.BTN_SHADE, stroke = max(1, 0.03 * r))
	if look.hw <= look.hh {
		round_face(&cv, look, mid, r)
	} else if look.label != "" {
		button_text(&cv, look.label, mid, 0.66 * half.y, 1.6 * half.x)
	} else {
		glyph_paint(&cv, look.glyph, mid, 0.5 * half.y)
	}
	s := core.canvas_sprite(cv, mid.x, mid.y)
	custom_art.sprites[custom_art.n] = {look, s}
	custom_art.n += 1
	return s
}

// What a round button of radius `r` shows: its picture or sign with the label
// under it, or the label alone.
@(private)
round_face :: proc(cv: ^core.Pad_Canvas, look: Custom_Look, mid: [2]f32, r: f32) {
	captioned := look.label != ""
	at := captioned ? mid - {0, 0.14 * r} : mid
	drawn := canvas_icon(cv, look.icon, at, (captioned ? 0.98 : 1.15) * r)
	if !drawn && look.glyph != .None {
		glyph_paint(cv, look.glyph, at, (captioned ? 0.34 : 0.45) * r)
		drawn = true
	}
	if !captioned {
		return
	}
	if drawn {
		button_text(cv, look.label, mid + {0, 0.54 * r}, 0.24 * r, 1.35 * r)
	} else {
		button_text(cv, look.label, mid, 0.34 * r, 1.5 * r)
	}
}

@(private)
button_text :: proc(cv: ^core.Pad_Canvas, text: string, at: [2]f32, height, width: f32) {
	core.canvas_text(cv, text, at + {0, max(1, 0.12 * height)}, height, width, core.BTN_DROP)
	core.canvas_text(cv, text, at, height, width, core.BTN_INK)
}

// The port's picture `id` centred on `at`, upscaled in whole steps to at most
// about `side` pixels, over its own shadow. False when there is none.
@(private)
canvas_icon :: proc(cv: ^core.Pad_Canvas, id: u8, at: [2]f32, side: f32) -> bool {
	if id == 0 || id >= TOUCH_ICONS || touch_icons[id].pixels == nil {
		return false
	}
	icon := touch_icons[id]
	step := max(1, int(side + 0.5) / max(icon.w, icon.h))
	size := [2]int{icon.w * step, icon.h * step}
	corner := [2]int{int(math.round(at.x)), int(math.round(at.y))} - size / 2
	for pass in 0 ..< 2 {
		off := pass == 0 ? max(1, step / 2) : 0
		for y in 0 ..< size.y {
			for x in 0 ..< size.x {
				v := icon.pixels[(y / step) * icon.w + x / step]
				a := f32(v >> 24) / 255
				px, py := corner.x + x + off, corner.y + y + off
				if a <= 0 || px < 0 || py < 0 || px >= cv.w || py >= cv.h {
					continue
				}
				color := [4]f32{f32(v >> 16 & 0xff) / 255, f32(v >> 8 & 0xff) / 255, f32(v & 0xff) / 255, 1}
				core.canvas_put(cv, py * cv.w + px, pass == 0 ? core.BTN_DROP : color, a)
			}
		}
	}
	return true
}

// The sign `glyph`, `g` from its middle to its edge, over its shadow.
@(private)
glyph_paint :: proc(cv: ^core.Pad_Canvas, glyph: Touch_Glyph, at: [2]f32, g: f32) {
	glyph_shapes(cv, glyph, at + {0, 0.14 * g}, g, core.BTN_SHADE)
	glyph_shapes(cv, glyph, at, g, core.BTN_INK)
}

@(private)
glyph_shapes :: proc(cv: ^core.Pad_Canvas, glyph: Touch_Glyph, o: [2]f32, g: f32, color: [4]f32) {
	// Lines between points given in units of g about o.
	strokes :: proc(cv: ^core.Pad_Canvas, o: [2]f32, g: f32, color: [4]f32, segs: ..[2][2]f32) {
		lines := core.Pad_Lines{r = 0.15 * g}
		for s in segs {
			lines.seg[lines.n] = {o + s[0] * g, o + s[1] * g}
			lines.n += 1
			if lines.n == len(lines.seg) {
				core.canvas_paint(cv, lines, color)
				lines.n = 0
			}
		}
		if lines.n > 0 {
			core.canvas_paint(cv, lines, color)
		}
	}
	dot :: proc(cv: ^core.Pad_Canvas, c: [2]f32, r: f32, color: [4]f32) {
		core.canvas_paint(cv, core.Pad_Box{c, {r, r}, r}, color)
	}
	switch glyph {
	case .None:
	case .Up:
		strokes(cv, o, g, color, {{-1, 0.35}, {0, -0.55}}, {{0, -0.55}, {1, 0.35}})
	case .Down:
		strokes(cv, o, g, color, {{-1, -0.35}, {0, 0.55}}, {{0, 0.55}, {1, -0.35}})
	case .Left:
		strokes(cv, o, g, color, {{0.35, -1}, {-0.55, 0}}, {{-0.55, 0}, {0.35, 1}})
	case .Right:
		strokes(cv, o, g, color, {{-0.35, -1}, {0.55, 0}}, {{0.55, 0}, {-0.35, 1}})
	case .Back:
		strokes(cv, o, g, color, {{-0.95, 0}, {-0.35, -0.6}}, {{-0.95, 0}, {-0.35, 0.6}}, {{-0.95, 0}, {0.95, 0}})
	case .Check:
		strokes(cv, o, g, color, {{-0.95, 0.05}, {-0.3, 0.7}}, {{-0.3, 0.7}, {0.95, -0.6}})
	case .Close:
		strokes(cv, o, g, color, {{-0.65, -0.65}, {0.65, 0.65}}, {{-0.65, 0.65}, {0.65, -0.65}})
	case .Plus:
		strokes(cv, o, g, color, {{-0.8, 0}, {0.8, 0}}, {{0, -0.8}, {0, 0.8}})
	case .Minus:
		strokes(cv, o, g, color, {{-0.8, 0}, {0.8, 0}})
	case .Talk:
		// A speech bubble, its tail at the bottom left.
		core.canvas_paint(cv, core.Pad_Box{o + {0, -0.14 * g}, {g, 0.72 * g}, 0.45 * g}, color)
		strokes(cv, o, g, color, {{-0.35, 0.45}, {-0.68, 0.9}})
		if color == core.BTN_INK {
			for x in ([]f32{-0.45, 0, 0.45}) {
				dot(cv, o + {x * g, -0.14 * g}, 0.14 * g, {core.BTN_BODY.r, core.BTN_BODY.g, core.BTN_BODY.b, 1})
			}
		}
	case .Search:
		core.canvas_paint(cv, core.Pad_Box{o - 0.2 * g, {0.65 * g, 0.65 * g}, 0.65 * g}, color, stroke = 0.28 * g)
		strokes(cv, o, g, color, {{0.3, 0.3}, {0.85, 0.85}})
	case .Fast:
		for x in ([]f32{-0.75, 0.1}) {
			strokes(cv, o, g, color, {{x, -0.65}, {x + 0.65, 0}}, {{x + 0.65, 0}, {x, 0.65}})
		}
	case .Sort:
		strokes(cv, o, g, color, {{-0.8, -0.6}, {0.8, -0.6}}, {{-0.8, 0}, {0.3, 0}}, {{-0.8, 0.6}, {-0.15, 0.6}})
	case .Eye:
		strokes(cv, o, g, color, {{-1, 0}, {-0.45, -0.5}}, {{-0.45, -0.5}, {0.45, -0.5}}, {{0.45, -0.5}, {1, 0}})
		strokes(cv, o, g, color, {{-1, 0}, {-0.45, 0.5}}, {{-0.45, 0.5}, {0.45, 0.5}}, {{0.45, 0.5}, {1, 0}})
		dot(cv, o, 0.27 * g, color)
	}
}

// Draw the port's buttons and stick.
@(private)
custom_draw :: proc(l: core.Pad_Layout, held: u16) {
	layout := &touch_custom.layout
	for c in layout.controls[:layout.n] {
		if c.anchor == .Inset {
			continue
		}
		centre, half := control_place(l, c) or_continue
		lit := c.bits != 0 && held & c.bits == c.bits || c.action != 0 && touch_holds_action(c.action)
		core.pad_sprite_at(custom_sprite({c.label, c.icon, c.glyph, i32(half.x), i32(half.y), lit}), centre, pad_opacity)
	}
	switch layout.move {
	case .None:
	case .Cross:
		core.cross_draw(pad_set(held), pad_opacity)
	case .Stick:
		u := min(l.w, l.h)
		for f in core.touch_fingers {
			if f.down && f.stick != .None {
				lean := (f.last - f.start)
				core.pad_sprite_at(core.pad_art.ring, f.start, pad_opacity)
				core.pad_sprite_at(core.pad_art.knob, f.start + lean, pad_opacity)
				return
			}
		}
		// At rest, faint, where the thumb would find it.
		rest := [2]f32{0.27 * u, l.h - 0.27 * u}
		core.pad_sprite_at(core.pad_art.ring, rest, 0.5 * pad_opacity)
		core.pad_sprite_at(core.pad_art.knob, rest, 0.5 * pad_opacity)
	}
}

@(private)
pad_log :: proc(format: string, args: ..any) {
	when ODIN_PLATFORM_SUBTARGET == .Android {
		log_androidf(format, ..args)
	} else {
		fmt.eprintfln(format, ..args)
	}
}

// The renderer's output size, in pixels: the surface the pad is drawn on.
@(private)
pad_output_size :: proc() -> (w, h: i32) {
	sdl.GetRendererOutputSize(host.renderer, &w, &h)
	return
}

// Draw the controls over the picture, each part lit while a finger holds it.
pad_draw :: proc() {
	w, h := pad_output_size()
	if w <= 0 || h <= 0 {
		return
	}
	l := core.pad_layout(w, h)
	lw, lh: i32
	sdl.RenderGetLogicalSize(host.renderer, &lw, &lh)
	// Where the canvas is on the screen: as SDL places it, in the middle.
	picture := sdl.Rect{0, 0, w, h}
	if lw > 0 && lh > 0 {
		scale := min(f32(w) / f32(lw), f32(h) / f32(lh))
		pw, ph := i32(f32(lw) * scale), i32(f32(lh) * scale)
		picture = {(w - pw) / 2, (h - ph) / 2, pw, ph}
	}
	core.pad_ps1 = true
	if built, failed := core.pad_art_ready(host.renderer, l, picture); built {
		custom_forget()
		if failed > 0 {
			pad_log("pad: texture: %v (%d)", sdl.GetError(), failed)
		}
		pad_log("pad: laid out for %dx%d", w, h)
	}
	sdl.RenderSetLogicalSize(host.renderer, 0, 0)
	defer sdl.RenderSetLogicalSize(host.renderer, lw, lh)
	held := core.touch_held()
	if touch_custom.on {
		custom_draw(l, pad_bits(held))
	} else {
		core.pad_draw(l, held, pad_opacity)
	}
	core.touch_mark_draw()
}
