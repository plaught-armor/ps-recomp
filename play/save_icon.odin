#+build !wasi
// The save icons of the launcher's block grid: each game's first save on
// its own memory cards, decoded once per launcher_reload.
//
// PS1 (psx-spx, "Memory Card Data Format"): a card is 16 blocks of 8 KiB,
// block 0 its directory. Directory frame n (1..15, 128 bytes) describes
// block n; state 0x51 marks the first block of a save. That block's frame 0
// is the title frame: "SC", the icon flag at +2 (0x11, 0x12, 0x13 for 1, 2,
// 3 frames), the Shift-JIS title at +4, a 16-colour RGB555 CLUT at +0x60.
// Frames 1..3 hold the 16x16 4-bit icon images, the low nibble the left
// pixel; CLUT colour 0x0000 is clear. The BIOS shows a 2-frame icon a frame
// per 16 PAL vblanks and a 3-frame icon a frame per 11 (psx-spx, same page).
//
// PS2 (ps2savetools' icon.sys and icon formats): a save directory's icon.sys
// (964 bytes, "PS2D") names the list icon's file at +0x104. The .ico holds
// a model (header: 0x00010000, shape count, texture type, 1.0, vertex
// count; each vertex shapes x 4 s16 position, 4 s16 normal, 2 s16 uv in
// 1/4096, 4 u8 colour), its animation (5 words, then per frame its shape,
// key count and keys of 2 words each), then a 128x128 RGB555 texture,
// run-length packed when the texture type has bit 3. icon.sys also gives
// the icon its light: the background's corner colours at +0x10 (4 x 4 s32),
// 3 light directions at +0x50 and colours at +0x80 (3 x 4 f32 each), the
// ambient at +0xb0 (4 f32). The launcher draws the first shape lit, front on;
// the selected block's icon turns about its y axis, as in the PS2 browser.
package play

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "ps:core"

// A PS1 icon's side, in pixels.
ICON_PS1 :: 16
// The side of the picture a PS2 icon's model is drawn into once, then
// scaled to its block.
ICON_PS2 :: 96
// The most frames a PS1 icon has.
ICON_FRAMES :: 3
// A game's thumbnail shrunk for its block, when it has no save icon: the
// size of a block's inside at scale 2, so a 960 x 720 window draws it 1:1.
ICON_THUMB_W :: 96
ICON_THUMB_H :: 72

@(private = "file")
CARD_BYTES :: 128 * 1024
@(private = "file")
CARD_FRAME :: 128
@(private = "file")
CARD_BLOCK :: 8192
@(private = "file")
CARD_SAVES :: 15
@(private = "file")
DIR_FIRST :: 0x51
@(private = "file")
ICON_SYS_BYTES :: 964
@(private = "file")
ICON_SYS_LIST :: 0x104
@(private = "file")
ICON_NAME :: 64
@(private = "file")
SYS_BG :: 0x10
@(private = "file")
SYS_LIGHT_DIR :: 0x50
@(private = "file")
SYS_LIGHT_COL :: 0x80
@(private = "file")
SYS_AMBIENT :: 0xb0
@(private = "file")
ICO_MAGIC :: 0x00010000
@(private = "file")
ICO_HEADER :: 20
@(private = "file")
ICO_SHAPES :: 16
@(private = "file")
ICO_TEX :: 128
// The most saves of one PS2 card looked at.
@(private = "file")
PS2_SAVES :: 64

Icon_Kind :: enum u8 {
	None,
	PS1,
	PS2,
	Thumb, // no save icon: the game's thumbnail (core/thumb.odin), shrunk
}

// A decoded icon: ARGB pixels, alpha 0 where clear. PS1: frames images of
// ICON_PS1 x ICON_PS1, one after another; PS2: one ICON_PS2 x ICON_PS2,
// its model at spin step step; Thumb: one ICON_THUMB_W x ICON_THUMB_H,
// opaque.
Save_Icon :: struct {
	kind:   Icon_Kind,
	frames: int,
	px:     []u32,
	model:  ^Icon_Model, // PS2 only
	step:   int,
}

// The icon of game g's first save, looking at each of its discs' cards in
// turn: a PS1 game's slot1.mcd then slot2.mcd, a PS2 game's memcard0 then
// memcard1 saves by name (ps2/iop/mcserv.odin). A file that is there but
// does not decode is logged and passed over. With no save icon, the
// thumbnail of the disc the game has chosen, else of its next disc that has
// one; None when no disc has one either: a game never played.
game_icon :: proc(data: string, g: Game, discs: []Library_Disc, allocator := context.allocator) -> Save_Icon {
	if icon := card_icon(data, g, discs, allocator); icon.kind != .None {
		return icon
	}
	n := len(g.discs)
	for j in 0 ..< n {
		disc_dir, _ := filepath.join({data, "discs", discs[g.discs[(g.disc + j) % n]].id}, context.temp_allocator)
		thumb := core.thumb_load(core.disc_path(disc_dir, .Thumb, context.temp_allocator), context.allocator)
		if thumb != nil {
			defer delete(thumb)
			return thumb_icon(thumb, allocator)
		}
	}
	return {}
}

// A THUMB_W x THUMB_H RGB888 thumbnail shrunk to ICON_THUMB_W x
// ICON_THUMB_H, each pixel the average of its box.
thumb_icon :: proc(thumb: []u8, allocator := context.allocator) -> Save_Icon {
	px := make([]u32, ICON_THUMB_W * ICON_THUMB_H, allocator)
	for ty in 0 ..< ICON_THUMB_H {
		y0 := ty * core.THUMB_H / ICON_THUMB_H
		y1 := max((ty + 1) * core.THUMB_H / ICON_THUMB_H, y0 + 1)
		for tx in 0 ..< ICON_THUMB_W {
			x0 := tx * core.THUMB_W / ICON_THUMB_W
			x1 := max((tx + 1) * core.THUMB_W / ICON_THUMB_W, x0 + 1)
			sum: [3]int
			for y in y0 ..< y1 {
				for x in x0 ..< x1 {
					o := (y * core.THUMB_W + x) * 3
					sum += {int(thumb[o]), int(thumb[o + 1]), int(thumb[o + 2])}
				}
			}
			k := (y1 - y0) * (x1 - x0)
			px[ty * ICON_THUMB_W + tx] = 0xff000000 | u32(sum[0] / k) << 16 | u32(sum[1] / k) << 8 | u32(sum[2] / k)
		}
	}
	return {kind = .Thumb, frames = 1, px = px}
}

// The icon of game g's first save on its discs' cards, None without one.
@(private = "file")
card_icon :: proc(data: string, g: Game, discs: []Library_Disc, allocator := context.allocator) -> Save_Icon {
	for k in g.discs {
		disc_dir, _ := filepath.join({data, "discs", discs[k].id}, context.temp_allocator)
		dir := core.disc_path(disc_dir, .Cards, context.temp_allocator)
		if g.system == "ps2" {
			for port in ([?]string{"memcard0", "memcard1"}) {
				saves, _ := filepath.join({dir, port}, context.temp_allocator)
				if icon, ok := ps2_card_icon(saves, allocator); ok {
					return icon
				}
			}
			continue
		}
		for slot in ([?]string{"slot1.mcd", "slot2.mcd"}) {
			path, _ := filepath.join({dir, slot}, context.temp_allocator)
			card, err := os.read_entire_file(path, context.allocator)
			if err != nil {
				continue
			}
			defer delete(card)
			icon, found, bad := ps1_icon(card, allocator)
			if bad {
				fmt.eprintln("launcher: not a PS1 memory card, no icon from it:", path)
			}
			if found {
				return icon
			}
		}
	}
	return {}
}

// A PAL vblank (50 per second), in ms: the pace of a PS1 icon's frames.
PAL_VBLANK_MS :: 20

// The PAL vblanks each frame of an n-frame PS1 icon shows for, at the
// BIOS's pace; 0 for one that does not animate.
icon_pace :: proc(frames: int) -> u64 {
	switch frames {
	case 2:
		return 16
	case 3:
		return 11
	}
	return 0
}

// The frame icon shows vblank PAL vblanks in.
icon_frame :: proc(icon: Save_Icon, vblank: u64) -> int {
	per := icon_pace(icon.frames) if icon.kind == .PS1 else 0
	return 0 if per == 0 else int(vblank / per % u64(icon.frames))
}

// The icon of a PS1 card's first save. found false on a card without one;
// bad for a file that is not a card, or a save without its title frame.
ps1_icon :: proc(card: []u8, allocator := context.allocator) -> (icon: Save_Icon, found, bad: bool) {
	if len(card) != CARD_BYTES {
		return {}, false, true
	}
	for n in 1 ..= CARD_SAVES {
		if u32le(card, n * CARD_FRAME) != DIR_FIRST {
			continue
		}
		b := card[n * CARD_BLOCK:][:CARD_BLOCK]
		frames := int(b[2]) - 0x10
		if b[0] != 'S' || b[1] != 'C' || frames < 1 || frames > ICON_FRAMES {
			bad = true
			continue
		}
		clut: [16]u32
		for c in 0 ..< 16 {
			v := u16(b[0x60 + 2 * c]) | u16(b[0x61 + 2 * c]) << 8
			clut[c] = 0 if v == 0 else argb555(v)
		}
		px := make([]u32, frames * ICON_PS1 * ICON_PS1, allocator)
		for f in 0 ..< frames {
			img := b[(f + 1) * CARD_FRAME:][:CARD_FRAME]
			out := px[f * ICON_PS1 * ICON_PS1:]
			for i in 0 ..< CARD_FRAME {
				out[2 * i] = clut[img[i] & 15]
				out[2 * i + 1] = clut[img[i] >> 4]
			}
		}
		return {kind = .PS1, frames = frames, px = px}, true, bad
	}
	return {}, false, bad
}

// The icon of the first save, by directory name, of the PS2 card whose
// saves are the directories under dir.
@(private = "file")
ps2_card_icon :: proc(dir: string, allocator := context.allocator) -> (icon: Save_Icon, ok: bool) {
	infos, err := core.read_dir(dir, context.allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	for info in infos[:min(len(infos), PS2_SAVES)] {
		if info.type != .Directory {
			continue
		}
		sys_path, _ := filepath.join({info.fullpath, "icon.sys"}, context.temp_allocator)
		sys, serr := os.read_entire_file(sys_path, context.allocator)
		if serr != nil {
			continue
		}
		defer delete(sys)
		name, nok := icon_sys_list(sys)
		if !nok {
			fmt.eprintln("launcher: not an icon.sys, no icon from it:", sys_path)
			continue
		}
		ico_path, _ := filepath.join({info.fullpath, name}, context.temp_allocator)
		ico, ierr := os.read_entire_file(ico_path, context.allocator)
		if ierr != nil {
			fmt.eprintln("launcher: icon.sys names a missing icon:", ico_path)
			continue
		}
		defer delete(ico)
		if icon, ok = ps2_icon(ico, icon_sys_light(sys), allocator); ok {
			return
		}
		fmt.eprintln("launcher: not a PS2 icon, no icon from it:", ico_path)
	}
	return
}

// The list icon's file name an icon.sys gives: one plain name, no path.
icon_sys_list :: proc(sys: []u8) -> (name: string, ok: bool) {
	if len(sys) != ICON_SYS_BYTES || string(sys[:4]) != "PS2D" {
		return
	}
	field := sys[ICON_SYS_LIST:][:ICON_NAME]
	n := 0
	for n < ICON_NAME && field[n] != 0 {
		c := field[n]
		if c == '/' || c == '\\' || c < 0x20 || c >= 0x7f {
			return
		}
		n += 1
	}
	name = string(field[:n])
	if n == 0 || name == "." || name == ".." {
		return "", false
	}
	return name, true
}

// An icon.sys's light for its icon (ps2savetools; sceMcIconSys): the
// background's four corner colours, three directional lights and the
// ambient. A light lights a vertex by the dot of its normal with the light's
// direction, both in the model's space (y down, the viewer on -z).
Icon_Light :: struct {
	bg:      [4]u32, // ARGB, upper left, upper right, lower left, lower right
	dir:     [3][3]f32, // unit length, or 0 for none
	col:     [3][3]f32,
	ambient: [3]f32,
}

// No icon.sys light: a clear background, the model at its own colours.
ICON_LIGHT_FLAT :: Icon_Light {
	ambient = {1, 1, 1},
}

// The light an icon.sys gives its icons; ICON_LIGHT_FLAT for a file that is
// not an icon.sys. A value that is not a finite number counts as 0.
icon_sys_light :: proc(sys: []u8) -> Icon_Light {
	if len(sys) != ICON_SYS_BYTES || string(sys[:4]) != "PS2D" {
		return ICON_LIGHT_FLAT
	}
	f :: proc(b: []u8, o: int) -> f32 {
		v := transmute(f32)u32le(b, o)
		return v if v == v && abs(v) <= 1e6 else 0
	}
	light: Icon_Light
	for c in 0 ..< 4 {
		o := SYS_BG + c * 16
		rgb: [3]u32
		for k in 0 ..< 3 {
			rgb[k] = u32(clamp(i32(u32le(sys, o + 4 * k)), 0, 255))
		}
		light.bg[c] = 0xff000000 | rgb[0] << 16 | rgb[1] << 8 | rgb[2]
	}
	for i in 0 ..< 3 {
		d: [3]f32
		for k in 0 ..< 3 {
			d[k] = f(sys, SYS_LIGHT_DIR + i * 16 + 4 * k)
			light.col[i][k] = f(sys, SYS_LIGHT_COL + i * 16 + 4 * k)
		}
		if n := linalg.length(d); n > 1e-6 {
			light.dir[i] = d / n
		}
	}
	for k in 0 ..< 3 {
		light.ambient[k] = f(sys, SYS_AMBIENT + 4 * k)
	}
	return light
}

// The light on a vertex of normal n (unit length): the ambient plus each
// light's colour by how squarely it meets n, each channel at most 1.
icon_shade :: proc(light: Icon_Light, n: [3]f32) -> [3]f32 {
	c := light.ambient
	for i in 0 ..< 3 {
		c += max(linalg.dot(n, light.dir[i]), 0) * light.col[i]
	}
	return linalg.clamp(c, 0, 1)
}

// A PS2 icon's spin: a step every SPIN_VBLANKS PAL vblanks, SPIN_STEPS steps
// a turn (a turn per 6 s).
SPIN_VBLANKS :: 2
SPIN_STEPS :: 150

// The spin step a selected PS2 icon shows vblank PAL vblanks in.
icon_spin :: proc(vblank: u64) -> int {
	return int(vblank / SPIN_VBLANKS % SPIN_STEPS)
}

// A PS2 icon's model, kept to draw it again at another spin step: its first
// shape's vertices (3 a triangle), its texture and its light, and the fit
// that keeps every step inside ICON_PS2 square.
Icon_Model :: struct {
	pos:   [][3]f32, // model units
	nrm:   [][3]f32, // unit length
	uv:    [][2]f32, // texels
	col:   [][3]f32, // 0..1
	tex:   []u16, // ICO_TEX x ICO_TEX RGB555
	light: Icon_Light,
	k, oy: f32, // pixels a model unit; the picture's y of y = 0
}

// Draw a PS2 icon at spin step (0 front on) into its px, unless px holds
// that step already.
icon_turn :: proc(icon: ^Save_Icon, step: int) {
	if icon.kind != .PS2 || icon.model == nil || icon.step == step {
		return
	}
	ico_draw(icon.model^, step, icon.px)
	icon.step = step
}

// A PS2 .ico's first shape under light, drawn front on into ICON_PS2
// square. False for a file whose counts or sizes do not fit it. Only the
// first shape: an animated model's other shapes and keys are not played.
ps2_icon :: proc(ico: []u8, light: Icon_Light, allocator := context.allocator) -> (icon: Save_Icon, ok: bool) {
	if len(ico) < ICO_HEADER || u32le(ico, 0) != ICO_MAGIC {
		return
	}
	shapes, tex_type, verts := int(u32le(ico, 4)), u32le(ico, 8), int(u32le(ico, 16))
	if shapes < 1 || shapes > ICO_SHAPES || verts < 3 || verts % 3 != 0 {
		return
	}
	stride := shapes * 8 + 16
	if verts > (len(ico) - ICO_HEADER) / stride {
		return
	}
	at := ICO_HEADER + verts * stride
	if len(ico) - at < 20 {
		return
	}
	frames := int(u32le(ico, at + 16))
	at += 20
	if frames > (len(ico) - at) / 8 {
		return
	}
	for _ in 0 ..< frames {
		if len(ico) - at < 8 {
			return
		}
		keys := int(u32le(ico, at + 4))
		at += 8
		if keys > (len(ico) - at) / 8 {
			return
		}
		at += keys * 8
	}
	tex := make([]u16, ICO_TEX * ICO_TEX, allocator)
	if !ico_texture(ico[at:], tex_type, tex) {
		delete(tex, allocator)
		return
	}
	m := new(Icon_Model, allocator)
	m.tex, m.light = tex, light
	m.pos = make([][3]f32, verts, allocator)
	m.nrm = make([][3]f32, verts, allocator)
	m.uv = make([][2]f32, verts, allocator)
	m.col = make([][3]f32, verts, allocator)
	r, lo_y, hi_y := f32(0), f32(1e9), f32(-1e9)
	for i in 0 ..< verts {
		v := ico[ICO_HEADER + i * stride:][:stride]
		p := [3]f32{f32(s16le(v, 0)), f32(s16le(v, 2)), f32(s16le(v, 4))}
		n := [3]f32{f32(s16le(v, shapes * 8)), f32(s16le(v, shapes * 8 + 2)), f32(s16le(v, shapes * 8 + 4))}
		if l := linalg.length(n); l > 1e-6 {
			n /= l
		}
		m.pos[i], m.nrm[i] = p, n
		m.uv[i] = {f32(s16le(v, shapes * 8 + 8)), f32(s16le(v, shapes * 8 + 10))} * ICO_TEX / 4096
		c := v[shapes * 8 + 12:]
		m.col[i] = {f32(c[0]), f32(c[1]), f32(c[2])} / 255
		// The farthest from the spin's axis, so every step fits.
		r = max(r, linalg.length(p.xz))
		lo_y, hi_y = min(lo_y, p.y), max(hi_y, p.y)
	}
	m.k = f32(ICON_PS2 - 2) / max(2 * r, hi_y - lo_y, 1)
	m.oy = (f32(ICON_PS2) - (hi_y - lo_y) * m.k) / 2 - lo_y * m.k
	icon = {.PS2, 1, make([]u32, ICON_PS2 * ICON_PS2, allocator), m, -1}
	icon_turn(&icon, 0)
	return icon, true
}

// Unpack an .ico's texture into tex: 128x128 raw, or with texture type bit
// 3 a byte count, then runs: a u16 n below 0x8000 repeats the next texel n
// times; 0x10000 - n texels follow as they are otherwise.
@(private = "file")
ico_texture :: proc(b: []u8, tex_type: u32, tex: []u16) -> bool {
	if tex_type & 8 == 0 {
		if len(b) < len(tex) * 2 {
			return false
		}
		for i in 0 ..< len(tex) {
			tex[i] = u16le(b, 2 * i)
		}
		return true
	}
	if len(b) < 4 {
		return false
	}
	size := int(u32le(b, 0))
	if size > len(b) - 4 {
		return false
	}
	src := b[4:][:size]
	at, out := 0, 0
	for at + 2 <= len(src) && out < len(tex) {
		code := int(u16le(src, at))
		at += 2
		if code < 0x8000 {
			if at + 2 > len(src) {
				return false
			}
			v := u16le(src, at)
			at += 2
			// The count first: a range's end is read again each pass.
			n := min(code, len(tex) - out)
			for _ in 0 ..< n {
				tex[out] = v
				out += 1
			}
		} else {
			n := min(0x10000 - code, len(tex) - out)
			for _ in 0 ..< n {
				if at + 2 > len(src) {
					return false
				}
				tex[out] = u16le(src, at)
				at += 2
				out += 1
			}
		}
	}
	return out == len(tex)
}

// Draw model m turned step steps about its y axis into px, over its light's
// background (corner colours blended across the square): each vertex
// shaded by its turned normal, the shade and vertex colour blended across
// each triangle and laid on its texel, nearer z drawn over farther.
@(private = "file")
ico_draw :: proc(m: Icon_Model, step: int, px: []u32) {
	N :: ICON_PS2
	bg := m.light.bg
	for y in 0 ..< N {
		for x in 0 ..< N {
			fx, fy := f32(x) / (N - 1), f32(y) / (N - 1)
			c: u32
			for ch in 0 ..< 4 {
				sh := u32(ch * 8)
				top := f32(bg[0] >> sh & 255) * (1 - fx) + f32(bg[1] >> sh & 255) * fx
				low := f32(bg[2] >> sh & 255) * (1 - fx) + f32(bg[3] >> sh & 255) * fx
				c |= u32(top * (1 - fy) + low * fy + 0.5) << sh
			}
			px[y * N + x] = c
		}
	}
	a := f32(step) * 2 * math.PI / SPIN_STEPS
	ca, sa := math.cos(a), math.sin(a)
	turn :: proc(v: [3]f32, c, s: f32) -> [3]f32 {return {v.x * c + v.z * s, v.y, v.z * c - v.x * s}}
	depth: [N * N]f32
	slice.fill(depth[:], 1e9)
	// The count first: a range's end is read again each pass.
	tris := len(m.pos) / 3
	for t in 0 ..< tris {
		sx, sy, sz, su, sv: [3]f32
		shade: [3][3]f32
		for c in 0 ..< 3 {
			i := t * 3 + c
			p := turn(m.pos[i], ca, sa)
			sx[c], sy[c], sz[c] = p.x * m.k + N / 2, p.y * m.k + m.oy, p.z
			su[c], sv[c] = m.uv[i].x, m.uv[i].y
			shade[c] = m.col[i] * icon_shade(m.light, turn(m.nrm[i], ca, sa))
		}
		area := (sx[1] - sx[0]) * (sy[2] - sy[0]) - (sx[2] - sx[0]) * (sy[1] - sy[0])
		if abs(area) < 1e-6 {
			continue
		}
		x0 := clamp(int(min(sx[0], sx[1], sx[2])), 0, N - 1)
		x1 := clamp(int(max(sx[0], sx[1], sx[2])) + 1, 0, N)
		y0 := clamp(int(min(sy[0], sy[1], sy[2])), 0, N - 1)
		y1 := clamp(int(max(sy[0], sy[1], sy[2])) + 1, 0, N)
		for py in y0 ..< y1 {
			for qx in x0 ..< x1 {
				cx, cy := f32(qx) + 0.5, f32(py) + 0.5
				w0 := ((sx[1] - cx) * (sy[2] - cy) - (sx[2] - cx) * (sy[1] - cy)) / area
				w1 := ((sx[2] - cx) * (sy[0] - cy) - (sx[0] - cx) * (sy[2] - cy)) / area
				w2 := 1 - w0 - w1
				if w0 < 0 || w1 < 0 || w2 < 0 {
					continue
				}
				z := w0 * sz[0] + w1 * sz[1] + w2 * sz[2]
				o := py * N + qx
				if z >= depth[o] {
					continue
				}
				depth[o] = z
				tu := clamp(int(w0 * su[0] + w1 * su[1] + w2 * su[2]), 0, ICO_TEX - 1)
				tv := clamp(int(w0 * sv[0] + w1 * sv[1] + w2 * sv[2]), 0, ICO_TEX - 1)
				px[o] = lit(argb555(m.tex[tv * ICO_TEX + tu]), w0 * shade[0] + w1 * shade[1] + w2 * shade[2])
			}
		}
	}
}

// Opaque colour c with each channel scaled by shade's (0..1).
@(private = "file")
lit :: proc(c: u32, shade: [3]f32) -> u32 {
	r := u32(f32(c >> 16 & 255) * shade[0] + 0.5)
	g := u32(f32(c >> 8 & 255) * shade[1] + 0.5)
	b := u32(f32(c & 255) * shade[2] + 0.5)
	return 0xff000000 | r << 16 | g << 8 | b
}

// An RGB555 colour (red in the low bits), opaque.
@(private = "file")
argb555 :: proc(v: u16) -> u32 {
	r, g, b := u32(v & 31), u32(v >> 5 & 31), u32(v >> 10 & 31)
	return 0xff000000 | (r << 3 | r >> 2) << 16 | (g << 3 | g >> 2) << 8 | (b << 3 | b >> 2)
}

@(private = "file")
u16le :: proc(b: []u8, o: int) -> u16 {return u16(b[o]) | u16(b[o + 1]) << 8}

@(private = "file")
s16le :: proc(b: []u8, o: int) -> i16 {return i16(u16le(b, o))}

@(private = "file")
u32le :: proc(b: []u8, o: int) -> u32 {return u32(u16le(b, o)) | u32(u16le(b, o + 2)) << 16}
