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
//
// Every grid item is such a model, so each turns the same way when chosen:
// a PS1 icon is a flat two-sided card of its 16x16 picture, clear where its
// CLUT is. A game with no icon is its case (case_draw): a box in perspective,
// its cover, or a card made in its place, on the front, that swings and does not
// turn, for its back is blank. Each is drawn at the block's own size, once a layout, again only
// when its spin step or frame changes.
package play

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "ps:core"
import "ps:core/coldsort"

// A PS1 icon's side, in pixels.
ICON_PS1 :: 16
// The most frames a PS1 icon has.
ICON_FRAMES :: 3

@(private = "file")
CARD_BYTES :: 128 * 1024
@(private)
CARD_FRAME :: 128
@(private = "file")
CARD_BLOCK :: 8192
@(private = "file")
CARD_SAVES :: 15
@(private = "file")
DIR_FIRST :: 0x51
@(private)
ICON_SYS_BYTES :: 964
@(private)
ICON_SYS_LIST :: 0x104
@(private)
ICON_NAME :: 64
@(private)
SYS_LIGHT_DIR :: 0x50
@(private)
SYS_LIGHT_COL :: 0x80
@(private)
SYS_AMBIENT :: 0xb0
@(private)
ICO_MAGIC :: 0x00010000
@(private)
ICO_HEADER :: 20
@(private)
ICO_SHAPES :: 16
@(private)
ICO_TEX :: 128
// The most saves of one PS2 card looked at.
@(private = "file")
PS2_SAVES :: 64

Icon_Kind :: enum u8 {
	None,
	PS1,
	PS2,
	Case, // no save icon: the game's case, its cover (cover.odin) on the front
}

// A grid item's model and its last drawing: px, side x side ARGB pixels
// (alpha 0 where clear), the model at spin step step and, for a PS1 icon,
// frame frame of its frames. A Case's model is made for its side (its
// front's texture fits it) by the launcher, nil until then; cover says
// whether a kept cover was there to put on it.
Save_Icon :: struct {
	kind:   Icon_Kind,
	frames: int,
	cover:  bool,
	model:  ^Icon_Model,
	px:     []u32,
	side:   int,
	step:   int,
	frame:  int,
	saved:  bool, // from the game's own save (card_icon)
}

// <data>/icons/<id>: the icon kept for the game whose first disc is id when
// its cards have none: a PS2 icon as a save keeps one (icon.sys and the
// .ico it names), a PS1 icon as its save's title and icon frames
// (ICON_PS1_KEPT). The cover thread keeps ps2iodb's there (icon_db.odin),
// and the disc's own (disc_icon.odin).
icon_dir :: proc(data, id: string, allocator := context.temp_allocator) -> string {
	p, _ := filepath.join({data, "icons", id}, allocator)
	return p
}

// The name of a kept PS1 icon's frames in its icon_dir.
ICON_PS1_KEPT :: "ps1.title"

// Whether id's icon_dir has an icon.sys or a PS1 icon's frames: an icon is
// kept there.
icon_kept :: proc(data, id: string) -> bool {
	dir := icon_dir(data, id)
	p, _ := filepath.join({dir, "icon.sys"}, context.temp_allocator)
	q, _ := filepath.join({dir, ICON_PS1_KEPT}, context.temp_allocator)
	return os.exists(p) || os.exists(q)
}

// The icon of the first save on the cards of disc id of system (ps1 or
// ps2), None without one.
disc_card_icon :: proc(data, id, system: string, allocator := context.allocator) -> Save_Icon {
	disc_dir, _ := filepath.join({data, "discs", id}, context.temp_allocator)
	dir := core.disc_path(disc_dir, .Cards, context.temp_allocator)
	if system == "ps2" {
		for port in ([?]string{"memcard0", "memcard1"}) {
			saves, _ := filepath.join({dir, port}, context.temp_allocator)
			if icon, ok := ps2_card_icon(saves, allocator); ok {
				return icon
			}
		}
		return {}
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
	return {}
}

// How many saves memory card i (0 or 1) in directory dir holds: a PS2 card's
// saves are directories, a PS1 card's the first blocks its directory marks. 0
// for no card.
card_saves :: proc(dir: string, ps2_disc: bool, i: int) -> (n: int) {
	path, _ := filepath.join({dir, fmt.tprintf("memcard%d", i) if ps2_disc else fmt.tprintf("slot%d.mcd", i + 1)}, context.temp_allocator)
	if ps2_disc {
		infos, err := core.read_dir(path, context.allocator)
		if err != nil {
			return
		}
		defer os.file_info_slice_delete(infos, context.allocator)
		for info in infos {
			n += 1 if info.type == .Directory else 0
		}
		return
	}
	card, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return
	}
	defer delete(card)
	if len(card) == CARD_BYTES {
		for k in 1 ..= CARD_SAVES {
			n += 1 if u32le(card, k * CARD_FRAME) == DIR_FIRST else 0
		}
	}
	return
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
		ok: bool
		if icon, ok = ps1_title_icon(card[n * CARD_BLOCK:][:CARD_BLOCK], allocator); ok {
			return icon, true, bad
		}
		bad = true
	}
	return {}, false, bad
}

// The bytes of a PS1 save's title frame and its icon frames: all a PS1
// icon needs.
PS1_TITLE_BYTES :: (1 + ICON_FRAMES) * CARD_FRAME

// The icon of a PS1 save whose title frame starts b (at least its frames'
// bytes long): a two-sided card of its picture, clear where its CLUT is
// 0x0000, its frames one above another in the texture. False when b holds
// no title frame.
ps1_title_icon :: proc(b: []u8, allocator := context.allocator) -> (icon: Save_Icon, ok: bool) {
	if len(b) < CARD_FRAME {
		return
	}
	frames := int(b[2]) - 0x10
	if b[0] != 'S' || b[1] != 'C' || frames < 1 || frames > ICON_FRAMES || len(b) < (1 + frames) * CARD_FRAME {
		return
	}
	clut: [16]u32
	for c in 0 ..< 16 {
		v := u16(b[0x60 + 2 * c]) | u16(b[0x61 + 2 * c]) << 8
		clut[c] = 0 if v == 0 else argb555(v)
	}
	tex := make([]u32, frames * ICON_PS1 * ICON_PS1, allocator)
	for f in 0 ..< frames {
		img := b[(f + 1) * CARD_FRAME:][:CARD_FRAME]
		out := tex[f * ICON_PS1 * ICON_PS1:]
		for i in 0 ..< CARD_FRAME {
			out[2 * i] = clut[img[i] & 15]
			out[2 * i + 1] = clut[img[i] >> 4]
		}
	}
	m := new(Icon_Model, allocator)
	m.tex, m.tw, m.th, m.frames = tex, ICON_PS1, ICON_PS1, frames
	m.light, m.two_sided = ICON_LIGHT_OBJECT, true
	h :: f32(ICON_PS1) / 2
	quad(m, {{-h, -h, 0}, {h, -h, 0}, {h, h, 0}, {-h, h, 0}}, {0, 0, -1}, {{0, 0}, {ICON_PS1, 0}, {ICON_PS1, ICON_PS1}, {0, ICON_PS1}}, allocator)
	model_fit(m)
	return {kind = .PS1, frames = frames, model = m, step = -1}, true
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
	coldsort.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	for info in infos[:min(len(infos), PS2_SAVES)] {
		if info.type != .Directory {
			continue
		}
		if icon, ok = ps2_save_icon(info.fullpath, allocator); ok {
			return
		}
	}
	return
}

// The list icon of the PS2 save in dir, its icon.sys's light on it. A dir
// without an icon.sys is no icon, quietly; one whose files do not decode is
// logged.
ps2_save_icon :: proc(dir: string, allocator := context.allocator) -> (icon: Save_Icon, ok: bool) {
	sys_path, _ := filepath.join({dir, "icon.sys"}, context.temp_allocator)
	sys, serr := os.read_entire_file(sys_path, context.allocator)
	if serr != nil {
		return
	}
	defer delete(sys)
	name, nok := icon_sys_list(sys)
	if !nok {
		fmt.eprintln("launcher: not an icon.sys, no icon from it:", sys_path)
		return
	}
	ico_path, _ := filepath.join({dir, name}, context.temp_allocator)
	ico, ierr := os.read_entire_file(ico_path, context.allocator)
	if ierr != nil {
		fmt.eprintln("launcher: icon.sys names a missing icon:", ico_path)
		return
	}
	defer delete(ico)
	if icon, ok = ps2_icon(ico, icon_sys_light(sys), allocator); !ok {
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
		n += 1
	}
	name = string(field[:n])
	return name, plain_name(name)
}

// Whether name is one file's plain name: printable ASCII, no path, not
// "." or "..".
plain_name :: proc(name: string) -> bool {
	for c in transmute([]u8)name {
		if c == '/' || c == '\\' || c < 0x20 || c >= 0x7f {
			return false
		}
	}
	return name != "" && name != "." && name != ".."
}

// An icon.sys's light for its icon (ps2savetools; sceMcIconSys): three
// directional lights and the ambient. The launcher draws icons over its
// own background, so icon.sys's four background corner colours go unread. A light's direction is the way it shines, in the model's space
// (y down, the viewer on -z): it lights a vertex by the dot of the vertex's
// normal with the direction reversed, as libvu0's sceVu0NormalLightMatrix
// builds its rows from the negated, normalized lights (PS2Recomp's
// re-implementation of it). Gran Turismo 4's lights shine along
// -z onto a card whose normals point +z, into the model, so with the dot
// taken the other way its front face would get no light but the ambient.
Icon_Light :: struct {
	dir:    [3][3]f32, // unit length, or 0 for none
	col:     [3][3]f32,
	ambient: [3]f32,
}

// No icon.sys light: a clear background, the model at its own colours.
ICON_LIGHT_FLAT :: Icon_Light {
	ambient = {1, 1, 1},
}

// The light on a model that brings none of its own (a PS1 icon, a case, a
// PS2 icon without an icon.sys): from the viewer's upper left, so a face
// front on shows its own colours and the sides and top a shade darker.
ICON_LIGHT_OBJECT :: Icon_Light {
	dir     = {{0.35, 0.35, 0.868}, {}, {}},
	col     = {{0.6, 0.6, 0.6}, {}, {}},
	ambient = {0.55, 0.55, 0.55},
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
// light's colour by how squarely it shines onto n (against n's direction),
// each channel at most 1.
icon_shade :: proc(light: Icon_Light, n: [3]f32) -> [3]f32 {
	c := light.ambient
	for i in 0 ..< 3 {
		c += max(-linalg.dot(n, light.dir[i]), 0) * light.col[i]
	}
	return linalg.clamp(c, 0, 1)
}

// A PS2 icon's spin: a step every SPIN_VBLANKS PAL vblanks, SPIN_STEPS steps
// a turn (a turn per 6 s).
SPIN_VBLANKS :: 1
SPIN_STEPS :: 300

// The spin step a selected PS2 icon shows vblank PAL vblanks in.
icon_spin :: proc(vblank: u64) -> int {
	return int(vblank / SPIN_VBLANKS % SPIN_STEPS)
}

// How far a selected case swings each way, in degrees: its back (no picture on
// it) never shows, and its front never narrows much.
CASE_ROCK :: 30

// The degrees a selected case is turned at spin step step: a swing to
// CASE_ROCK each way and back, one a turn of icon_spin's.
case_rock :: proc(step: int) -> f32 {
	return CASE_ROCK * math.sin(f32(step) * 2 * math.PI / SPIN_STEPS)
}

// A grid item's model, kept to draw it again at another size, spin step or
// frame: its triangles' vertices (3 a triangle), its texture (frames
// pictures of tw x th, one above another, ARGB, alpha 0 a hole) and its
// light, and its extent: r the farthest any vertex is from the spin's
// axis, lo_y and hi_y its top and bottom, so every step fits the picture.
// A two-sided model's faces are lit on whichever side faces the viewer.
Icon_Model :: struct {
	pos:          [dynamic][3]f32, // model units, y down, the viewer on -z
	nrm:          [dynamic][3]f32, // unit length
	uv:           [dynamic][2]f32, // texels of one frame
	col:          [dynamic][3]f32, // 0..1
	tex:          []u32,
	tw, th:       int,
	frames:       int,
	light:        Icon_Light,
	two_sided:    bool,
	r, lo_y, hi_y: f32,
	// A case (case_draw) instead of triangles.
	is_case:      bool,
	box:          Case_Box,
}

// Draw icon's model side x side at spin step (0 front on) and frame into
// its px, unless px holds that drawing already; px is made in allocator
// when there is none or its side differs (the launcher lets the old one go
// with its layout). A smooth drawing is made at twice the size and halved,
// its edges a pixel soft, its colours multiplied by their alpha; a case is
// always drawn so.
icon_draw :: proc(icon: ^Save_Icon, side, step, frame: int, allocator := context.allocator, smooth := false) {
	if icon.model == nil || side <= 0 {
		return
	}
	if icon.px != nil && icon.side == side {
		if icon.step == step && icon.frame == frame {
			return
		}
	} else {
		icon.px = make([]u32, side * side, allocator)
		icon.side = side
	}
	switch {
	case icon.model.is_case:
		case_draw(icon.model^, case_rock(step), icon.px, side)
	case smooth:
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		big := make([]u32, 4 * side * side, context.temp_allocator)
		ico_draw(icon.model^, step, frame, big, 2 * side)
		halve(big, icon.px, side)
	case:
		ico_draw(icon.model^, step, frame, icon.px, side)
	}
	icon.step, icon.frame = step, frame
}

// px, side x side, from a picture of twice the size whose pixels are clear or
// opaque: the mean of each four.
@(private = "file")
halve :: proc(big, px: []u32, side: int) {
	for y in 0 ..< side {
		a, b := big[4 * y * side:][:2 * side], big[(4 * y + 2) * side:][:2 * side]
		for x in 0 ..< side {
			c := [4]u32{a[2 * x], a[2 * x + 1], b[2 * x], b[2 * x + 1]}
			ag, rb: u32
			for v in c {
				ag += v >> 8 & 0xff00ff
				rb += v & 0xff00ff
			}
			px[y * side + x] = ((ag + 0x20002) >> 2 & 0xff00ff) << 8 | (rb + 0x20002) >> 2 & 0xff00ff
		}
	}
}

// Let go of icon's drawing (it lives in the launcher's icon arena), and of
// a case's model, made for one block size: both are made again when next
// drawn.
icon_forget :: proc(icon: ^Save_Icon) {
	icon.px, icon.side = nil, 0
	if icon.kind == .Case {
		icon.model = nil
	}
}

// Add to m the quad p (corners in order round it) facing n, its corners'
// texels uv, at the model's own colour.
@(private = "file")
quad :: proc(m: ^Icon_Model, p: [4][3]f32, n: [3]f32, uv: [4][2]f32, allocator := context.allocator) {
	if m.pos == nil {
		m.pos = make([dynamic][3]f32, allocator)
		m.nrm = make([dynamic][3]f32, allocator)
		m.uv = make([dynamic][2]f32, allocator)
		m.col = make([dynamic][3]f32, allocator)
	}
	for c in ([6]int{0, 1, 2, 0, 2, 3}) {
		append(&m.pos, p[c])
		append(&m.nrm, n)
		append(&m.uv, uv[c])
		append(&m.col, [3]f32{1, 1, 1})
	}
}

// Set m's extent from its vertices.
@(private = "file")
model_fit :: proc(m: ^Icon_Model) {
	m.r, m.lo_y, m.hi_y = 0, 1e9, -1e9
	for p in m.pos {
		m.r = max(m.r, linalg.length(p.xz))
		m.lo_y, m.hi_y = min(m.lo_y, p.y), max(m.hi_y, p.y)
	}
}

// The sizes of a case in points (docs/look.md): a PS2 one, a PS1 one, their
// depth, and the square both turn in. A case is drawn seen from CASE_ABOVE
// degrees above and CASE_FAR points away.
CASE_PS2 :: [2]f32{82, 117}
CASE_PS1 :: [2]f32{104, 104}
CASE_DEPTH :: 12
CASE_BLOCK :: 124
CASE_ABOVE :: 4
CASE_FAR :: 620

// A case: its front's size in points and its sides' colours, each from top to
// bottom.
Case_Box :: struct {
	size:        [2]f32,
	left, right: [2]u32,
	top:         u32,
}

// A case with front, a fw x fh picture, on its front.
case_model :: proc(box: Case_Box, front: []u32, fw, fh: int, allocator := context.allocator) -> ^Icon_Model {
	m := new(Icon_Model, allocator)
	m.is_case, m.box = true, box
	m.tex, m.tw, m.th, m.frames = slice.clone(front, allocator), fw, fh, 1
	return m
}

// Draw case m turned by degrees to the right into px (N x N), clear around it:
// each face that faces the viewer, in perspective, lit from the upper left in
// front, its colours multiplied by the share of the pixel it covers. Faces side
// by side share their edge's pixels, so none of what is behind shows between
// them.
@(private = "file")
case_draw :: proc(m: Icon_Model, degrees: f32, px: []u32, N: int) {
	slice.fill(px[:N * N], 0)
	k := f32(N) / CASE_BLOCK
	a, t := degrees * math.PI / 180, f32(CASE_ABOVE) * math.PI / 180
	ca, sa, ct, st := math.cos(a), math.sin(a), math.cos(t), math.sin(t)
	x, y, z := m.box.size.x / 2, m.box.size.y / 2, f32(CASE_DEPTH) / 2
	// Model space: x right, y down, z away from the viewer.
	Face :: struct {
		p: [4][3]f32, // top left, top right, bottom right, bottom left
		n: [3]f32,
	}
	faces := [?]Face {
		{{{-x, -y, -z}, {x, -y, -z}, {x, y, -z}, {-x, y, -z}}, {0, 0, -1}},
		{{{-x, -y, z}, {-x, -y, -z}, {-x, y, -z}, {-x, y, z}}, {-1, 0, 0}},
		{{{x, -y, -z}, {x, -y, z}, {x, y, z}, {x, y, -z}}, {1, 0, 0}},
		{{{-x, -y, z}, {x, -y, z}, {x, -y, -z}, {-x, -y, -z}}, {0, -1, 0}},
	}
	turn :: proc(v: [3]f32, ca, sa, ct, st: f32) -> [3]f32 {
		u := [3]f32{v.x * ca + v.z * sa, v.y, v.z * ca - v.x * sa}
		// Seen from above: the top comes to the front.
		return {u.x, u.y * ct - u.z * st, u.z * ct + u.y * st}
	}
	for f, fi in faces {
		s: [4][3]f32 // x, y on the picture, 1 / distance
		for p, i in f.p {
			v := turn(p, ca, sa, ct, st)
			w := CASE_FAR / (CASE_FAR + v.z + z)
			s[i] = {v.x * k * w + f32(N) / 2, v.y * k * w + f32(N) / 2, w}
		}
		// Which way round it is seen.
		if (s[1].x - s[0].x) * (s[2].y - s[0].y) - (s[2].x - s[0].x) * (s[1].y - s[0].y) <= 0.5 {
			continue
		}
		n := turn(f.n, ca, sa, ct, st)
		light := clamp(0.62 - 0.38 * n.z - 0.13 * n.x - 0.12 * n.y, 0.4, 1)
		// 1 / distance and each texture coordinate over the distance are flat
		// across the picture: a value, and what a pixel right and down adds.
		plane :: proc(s: [4][3]f32, v: [3]f32) -> [3]f32 {
			ax, ay := s[1].x - s[0].x, s[1].y - s[0].y
			bx, by := s[3].x - s[0].x, s[3].y - s[0].y
			d := ax * by - bx * ay
			da, db := v[1] - v[0], v[2] - v[0]
			gx, gy := (da * by - db * ay) / d, (db * ax - da * bx) / d
			return {v[0] - gx * s[0].x - gy * s[0].y, gx, gy}
		}
		pw := plane(s, {s[0].z, s[1].z, s[3].z})
		pu := plane(s, {0, s[1].z, 0})
		pv := plane(s, {0, 0, s[3].z})
		// Each edge as the distance inside it.
		edge: [4][3]f32
		for i in 0 ..< 4 {
			p, q := s[i], s[(i + 1) & 3]
			dx, dy := q.x - p.x, q.y - p.y
			l := max(math.hypot(dx, dy), 1e-3)
			edge[i] = {(p.x * dy - p.y * dx) / l + 0.5, -dy / l, dx / l}
		}
		x0 := clamp(int(min(s[0].x, s[1].x, s[2].x, s[3].x)) - 1, 0, N)
		x1 := clamp(int(max(s[0].x, s[1].x, s[2].x, s[3].x)) + 2, 0, N)
		y0 := clamp(int(min(s[0].y, s[1].y, s[2].y, s[3].y)) - 1, 0, N)
		y1 := clamp(int(max(s[0].y, s[1].y, s[2].y, s[3].y)) + 2, 0, N)
		shade := u32(light * 256)
		for py in y0 ..< y1 {
			for qx in x0 ..< x1 {
				cx, cy := f32(qx) + 0.5, f32(py) + 0.5
				in_ := f32(1)
				for e in edge {
					in_ = min(in_, e[0] + e[1] * cx + e[2] * cy)
				}
				if in_ <= 0 {
					continue
				}
				w := 1 / (pw[0] + pw[1] * cx + pw[2] * cy)
				u := clamp((pu[0] + pu[1] * cx + pu[2] * cy) * w, 0, 1)
				v := clamp((pv[0] + pv[1] * cx + pv[2] * cy) * w, 0, 1)
				c: u32
				switch fi {
				case 0:
					c = texel(m, u, v)
				case 1:
					c = mix(m.box.left[0], m.box.left[1], u32(v * 256))
				case 2:
					c = mix(m.box.right[0], m.box.right[1], u32(v * 256))
				case 3:
					c = m.box.top
				}
				if shade != 256 {
					c = ((c & 0xff00ff) * shade >> 8 & 0xff00ff) | ((c & 0xff00) * shade >> 8 & 0xff00)
				}
				o := &px[py * N + qx]
				i := min(u32(in_ * 255 + 0.5), 255 - o^ >> 24)
				j := i + i >> 7
				o^ += i << 24 | ((c & 0xff00ff) * j >> 8 & 0xff00ff) | ((c & 0xff00) * j >> 8 & 0xff00)
			}
		}
	}
}

// The front's colour at u, v (0..1), between its texels.
@(private = "file")
texel :: proc(m: Icon_Model, u, v: f32) -> u32 {
	x, y := int(clamp(u * f32(m.tw) - 0.5, 0, f32(m.tw - 1)) * 256), int(clamp(v * f32(m.th) - 0.5, 0, f32(m.th - 1)) * 256)
	i, j := x >> 8, y >> 8
	i1, j1 := min(i + 1, m.tw - 1), min(j + 1, m.th - 1)
	a := mix(m.tex[j * m.tw + i], m.tex[j * m.tw + i1], u32(x & 255))
	b := mix(m.tex[j1 * m.tw + i], m.tex[j1 * m.tw + i1], u32(x & 255))
	return mix(a, b, u32(y & 255))
}

// A PS2 .ico's first shape under light. False for a file whose counts or
// sizes do not fit it. Only the first shape: an animated model's other
// shapes and keys are not played.
ps2_icon :: proc(ico: []u8, light: Icon_Light, allocator := context.allocator) -> (icon: Save_Icon, ok: bool) {
	shapes, verts, at := ico_layout(ico) or_return
	tex_type := u32le(ico, 8)
	stride := shapes * 8 + 16
	tex16 := make([]u16, ICO_TEX * ICO_TEX, context.temp_allocator)
	if !ico_texture(ico[at:], tex_type, tex16) {
		return
	}
	m := new(Icon_Model, allocator)
	m.tex = make([]u32, ICO_TEX * ICO_TEX, allocator)
	for v, i in tex16 {
		m.tex[i] = argb555(v)
	}
	m.tw, m.th, m.frames, m.light = ICO_TEX, ICO_TEX, 1, light
	m.pos = make([dynamic][3]f32, verts, allocator)
	m.nrm = make([dynamic][3]f32, verts, allocator)
	m.uv = make([dynamic][2]f32, verts, allocator)
	m.col = make([dynamic][3]f32, verts, allocator)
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
	}
	model_fit(m)
	return {kind = .PS2, frames = 1, model = m, step = -1}, true
}

// An .ico's shape and vertex counts and the offset of its texture, past
// its vertices and animation. False for a file whose counts or sizes do not
// fit it.
@(private)
ico_layout :: proc(ico: []u8) -> (shapes, verts, tex_at: int, ok: bool) {
	if len(ico) < ICO_HEADER || u32le(ico, 0) != ICO_MAGIC {
		return
	}
	shapes, verts = int(u32le(ico, 4)), int(u32le(ico, 16))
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
	return shapes, verts, at, true
}

// The length of the .ico that starts ico, which may run on past it: its
// layout and its texture, raw or packed. 0 when it does not fit ico.
@(private)
ico_size :: proc(ico: []u8) -> int {
	_, _, at, ok := ico_layout(ico)
	if !ok {
		return 0
	}
	n := ICO_TEX * ICO_TEX * 2
	if u32le(ico, 8) & 8 != 0 {
		if len(ico) - at < 4 {
			return 0
		}
		n = 4 + int(u32le(ico, at))
	}
	return at + n if n <= len(ico) - at else 0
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

// Draw model m turned step steps about its y axis, at frame, into px (N x
// N), clear around it: the model fitted to N less a pixel each side, each
// vertex shaded by its turned normal, the shade and vertex colour blended
// across each triangle and laid on its texel, a texel of alpha 0 a hole,
// nearer z drawn over farther.
@(private = "file")
ico_draw :: proc(m: Icon_Model, step, frame: int, px: []u32, N: int) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	slice.fill(px[:N * N], 0)
	a := f32(step) * 2 * math.PI / SPIN_STEPS
	ca, sa := math.cos(a), math.sin(a)
	turn :: proc(v: [3]f32, c, s: f32) -> [3]f32 {return {v.x * c + v.z * s, v.y, v.z * c - v.x * s}}
	k := f32(N - 2) / max(2 * m.r, m.hi_y - m.lo_y, 1e-6)
	oy := (f32(N) - (m.hi_y - m.lo_y) * k) / 2 - m.lo_y * k
	depth := make([]f32, N * N, context.temp_allocator)
	slice.fill(depth, 1e9)
	tex := m.tex[clamp(frame, 0, m.frames - 1) * m.tw * m.th:][:m.tw * m.th]
	// The count first: a range's end is read again each pass.
	tris := len(m.pos) / 3
	for t in 0 ..< tris {
		sx, sy, sz, su, sv: [3]f32
		shade: [3][3]f32
		for c in 0 ..< 3 {
			i := t * 3 + c
			p := turn(m.pos[i], ca, sa)
			sx[c], sy[c], sz[c] = p.x * k + f32(N) / 2, p.y * k + oy, p.z
			su[c], sv[c] = m.uv[i].x, m.uv[i].y
			n := turn(m.nrm[i], ca, sa)
			if m.two_sided && n.z > 0 {
				n = -n
			}
			shade[c] = m.col[i] * icon_shade(m.light, n)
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
				tu := clamp(int(w0 * su[0] + w1 * su[1] + w2 * su[2]), 0, m.tw - 1)
				tv := clamp(int(w0 * sv[0] + w1 * sv[1] + w2 * sv[2]), 0, m.th - 1)
				texel := tex[tv * m.tw + tu]
				if texel >> 24 == 0 {
					continue
				}
				depth[o] = z
				px[o] = lit(texel, w0 * shade[0] + w1 * shade[1] + w2 * shade[2])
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

@(private)
s16le :: proc(b: []u8, o: int) -> i16 {return i16(u16le(b, o))}

@(private = "file")
u32le :: proc(b: []u8, o: int) -> u32 {return u32(u16le(b, o)) | u32(u16le(b, o + 2)) << 16}

// The length of the PS1 save's title and icon frames that start b, as a
// save's look (ps1_frame) and ps1_title_icon decodes them; 0 when b does not
// start with them. b must hold at least 2 frames, a title's header.
@(private)
ps1_title_at :: proc(b: []u8) -> int {
	if b[0] != 'S' || b[1] != 'C' || b[2] < 0x11 || b[2] > 0x13 || b[3] < 1 || b[3] > 15 || b[4] < 0x81 || b[4] > 0x83 {
		return 0
	}
	size := (1 + int(b[2]) - 0x10) * CARD_FRAME
	if size > len(b) || !ps1_frame(b) {
		return 0
	}
	if _, ok := ps1_title_icon(b[:size], context.temp_allocator); !ok {
		return 0
	}
	return size
}

// Whether a title frame looks as a save's does, not as other bytes that
// start with "SC": its title (0x04 to 0x43) Shift-JIS pairs and ASCII up to
// a 0, zeros after it; 0x44 to 0x4F, reserved, all 0; a palette of two
// colours or more.
@(private = "file")
ps1_frame :: proc(title: []u8) -> bool {
	i := 0x04
	for i < 0x44 && title[i] != 0 {
		c := title[i]
		switch {
		case c >= 0x20 && c < 0x7f:
			i += 1
		case (c >= 0x81 && c <= 0x9f) || (c >= 0xe0 && c <= 0xef):
			t := title[i + 1]
			if i + 1 >= 0x44 || t < 0x40 || t == 0x7f || t > 0xfc {
				return false
			}
			i += 2
		case:
			return false
		}
	}
	for b in title[i:0x50] {
		if b != 0 {
			return false
		}
	}
	first := u16(title[0x60]) | u16(title[0x61]) << 8
	for c in 1 ..< 16 {
		if u16(title[0x60 + 2 * c]) | u16(title[0x61 + 2 * c]) << 8 != first {
			return true
		}
	}
	return false
}
