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
// run-length packed when the texture type has bit 3. The launcher draws the
// first shape front on, textured, without lighting.
package play

import "core:fmt"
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
// ICON_PS1 x ICON_PS1, one after another; PS2: one ICON_PS2 x ICON_PS2;
// Thumb: one ICON_THUMB_W x ICON_THUMB_H, opaque.
Save_Icon :: struct {
	kind:   Icon_Kind,
	frames: int,
	px:     []u32,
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
	return {.Thumb, 1, px}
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
		return {.PS1, frames, px}, true, bad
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
		if icon, ok = ps2_icon(ico, allocator); ok {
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

// A PS2 .ico's first shape drawn front on, textured, into ICON_PS2 square.
// False for a file whose counts or sizes do not fit it.
ps2_icon :: proc(ico: []u8, allocator := context.allocator) -> (icon: Save_Icon, ok: bool) {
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
	tex := make([]u16, ICO_TEX * ICO_TEX, context.allocator)
	defer delete(tex)
	if !ico_texture(ico[at:], tex_type, tex) {
		return
	}
	px := make([]u32, ICON_PS2 * ICON_PS2, allocator)
	ico_draw(ico[ICO_HEADER:], verts, stride, shapes * 8 + 8, tex, px)
	return {.PS2, 1, px}, true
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

// Draw verts vertices (stride bytes each, uv at uv_at) front on into px,
// fitted to it, nearer z drawn over farther.
@(private = "file")
ico_draw :: proc(v: []u8, verts, stride, uv_at: int, tex: []u16, px: []u32) {
	lo_x, lo_y, hi_x, hi_y := f32(1e9), f32(1e9), f32(-1e9), f32(-1e9)
	for i in 0 ..< verts {
		x, y := f32(s16le(v, i * stride)), f32(s16le(v, i * stride + 2))
		lo_x, hi_x = min(lo_x, x), max(hi_x, x)
		lo_y, hi_y = min(lo_y, y), max(hi_y, y)
	}
	span := max(hi_x - lo_x, hi_y - lo_y, 1)
	k := f32(ICON_PS2 - 2) / span
	ox := (f32(ICON_PS2) - (hi_x - lo_x) * k) / 2 - lo_x * k
	oy := (f32(ICON_PS2) - (hi_y - lo_y) * k) / 2 - lo_y * k
	depth: [ICON_PS2 * ICON_PS2]f32
	slice.fill(depth[:], 1e9)
	for t in 0 ..< verts / 3 {
		sx, sy, sz, su, sv: [3]f32
		for c in 0 ..< 3 {
			o := (t * 3 + c) * stride
			sx[c] = f32(s16le(v, o)) * k + ox
			sy[c] = f32(s16le(v, o + 2)) * k + oy
			sz[c] = f32(s16le(v, o + 4))
			su[c] = f32(s16le(v, o + uv_at)) * ICO_TEX / 4096
			sv[c] = f32(s16le(v, o + uv_at + 2)) * ICO_TEX / 4096
		}
		area := (sx[1] - sx[0]) * (sy[2] - sy[0]) - (sx[2] - sx[0]) * (sy[1] - sy[0])
		if abs(area) < 1e-6 {
			continue
		}
		x0 := clamp(int(min(sx[0], sx[1], sx[2])), 0, ICON_PS2 - 1)
		x1 := clamp(int(max(sx[0], sx[1], sx[2])) + 1, 0, ICON_PS2)
		y0 := clamp(int(min(sy[0], sy[1], sy[2])), 0, ICON_PS2 - 1)
		y1 := clamp(int(max(sy[0], sy[1], sy[2])) + 1, 0, ICON_PS2)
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
				o := py * ICON_PS2 + qx
				if z >= depth[o] {
					continue
				}
				depth[o] = z
				tu := clamp(int(w0 * su[0] + w1 * su[1] + w2 * su[2]), 0, ICO_TEX - 1)
				tv := clamp(int(w0 * sv[0] + w1 * sv[1] + w2 * sv[2]), 0, ICO_TEX - 1)
				px[o] = argb555(tex[tv * ICO_TEX + tu])
			}
		}
	}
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
