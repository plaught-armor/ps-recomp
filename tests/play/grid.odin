// The launcher's block grid and its save icons (see main.odin's header).
package main

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "ps:core"
import "ps:play"

// Whether colour c is anywhere in the w x h rectangle at (x, y) of a picture
// stride pixels wide.
has_color :: proc(px: []u32, stride, x, y, w, h: int, c: u32) -> bool {
	for ry in y ..< y + h {
		if slice.contains(px[ry * stride + x:][:w], c) {
			return true
		}
	}
	return false
}

// RGB555 colours (red in the low bits) and the ARGB the icons make of them.
@(private = "file")
RED_555 :: 0x001f
@(private = "file")
GREEN_555 :: 0x03e0
@(private = "file")
BLUE_555 :: 0x7c00
@(private = "file")
RED :: 0xffff0000
@(private = "file")
GREEN :: 0xff00ff00
@(private = "file")
BLUE :: 0xff0000ff

// A 128 KiB PS1 card with one save in block 1: a 3-frame icon whose frame f
// has its left pixel of each pair CLUT colour f + 1 (red, green, blue) and
// its right pixel clear.
ps1_card :: proc() -> []u8 {
	card := make([]u8, 128 * 1024, context.temp_allocator)
	card[0], card[1] = 'M', 'C'
	card[128] = 0x51 // directory frame 1: the first block of a save
	b := card[8192:]
	b[0], b[1], b[2] = 'S', 'C', 0x13
	for v, c in ([?]u16{RED_555, GREEN_555, BLUE_555}) {
		endian.put_u16(b[0x60 + 2 * (c + 1):], .Little, v)
	}
	for f in 0 ..< 3 {
		slice.fill(b[(f + 1) * 128:][:128], u8(f + 1))
	}
	return card
}

// A PS2 .ico of one shape, one triangle (the top left half of its square)
// with every uv 0, one animation frame of one key, and texture type tex_type
// over texture bytes tex.
@(private = "file")
ps2_ico :: proc(tex_type: u32, tex: []u8) -> []u8 {
	VERTS :: 3
	STRIDE :: 1 * 8 + 16
	b := make([dynamic]u8, context.temp_allocator)
	put32 :: proc(b: ^[dynamic]u8, v: u32) {
		w: [4]u8
		endian.put_u32(w[:], .Little, v)
		append(b, ..w[:])
	}
	put32(&b, 0x00010000)
	put32(&b, 1)
	put32(&b, tex_type)
	put32(&b, 0x3f800000)
	put32(&b, VERTS)
	for xy in ([VERTS][2]i16{{-100, -100}, {100, -100}, {-100, 100}}) {
		v: [STRIDE]u8
		endian.put_i16(v[0:], .Little, xy[0])
		endian.put_i16(v[2:], .Little, xy[1])
		v[STRIDE - 4], v[STRIDE - 3], v[STRIDE - 2], v[STRIDE - 1] = 0xff, 0xff, 0xff, 0x80
		append(&b, ..v[:])
	}
	for w in ([?]u32{1, 0, 0, 0, 1}) { 	// the animation header: 1 frame
		put32(&b, w)
	}
	for w in ([?]u32{0, 1, 0, 0}) { 	// frame 0: shape 0, 1 key
		put32(&b, w)
	}
	append(&b, ..tex)
	return b[:]
}

// u16 values as little-endian bytes.
@(private = "file")
le16 :: proc(v: ..u16) -> []u8 {
	b := make([]u8, 2 * len(v), context.temp_allocator)
	for x, i in v {
		endian.put_u16(b[2 * i:], .Little, x)
	}
	return b
}

// A run-length packed texture: its byte count, then codes.
@(private = "file")
rle :: proc(codes: ..u16) -> []u8 {
	b := make([]u8, 4, context.temp_allocator)
	endian.put_u32(b, .Little, u32(2 * len(codes)))
	out := make([dynamic]u8, context.temp_allocator)
	append(&out, ..b)
	append(&out, ..le16(..codes))
	return out[:]
}

// PS1: a card the test builds decodes to its 3 frames; one of the wrong
// size, or with a save block that is not one, is bad; an empty one has
// none. PS2: icon.sys gives one plain file name; a raw and two packed
// textures (a run, then literals and a run) draw the triangle with texel 0,
// clear outside it; a cut file, a vertex count not a multiple of 3 and a
// texture short of 128x128 do not draw. On disc: a bad slot1.mcd is passed
// over for slot2.mcd; with no card and no cover nothing, a save state's
// thumbnail never.
test_save_icon :: proc() {
	name :: "save_icon"
	card := ps1_card()
	icon, found, bad := play.ps1_icon(card, context.temp_allocator)
	check(name, found && !bad && icon.kind == .PS1 && icon.frames == 3 && icon.model != nil && len(icon.model.tex) == 3 * 256, fmt.tprint("ps1 card:", found, bad, icon.kind, icon.frames))
	if found && icon.model != nil && len(icon.model.tex) == 3 * 256 {
		t := icon.model.tex
		check(name, t[0] == RED && t[1] == 0 && t[256] == GREEN && t[2 * 256 + 254] == BLUE && t[2 * 256 + 255] == 0, fmt.tprintf("ps1 frames: %8x %8x %8x %8x", t[0], t[1], t[256], t[512]))
		// A flat card: front on, each frame's texel at full light.
		n :: 64
		for f in 0 ..< 3 {
			play.icon_draw(&icon, n, 0, f, context.temp_allocator)
			want := [?]u32{RED, GREEN, BLUE}
			check(name, slice.contains(icon.px, want[f]) && icon.px[0] == 0, fmt.tprint("ps1 frame drawn:", f))
		}
	}
	_, found, bad = play.ps1_icon(card[:1000], context.temp_allocator)
	check(name, !found && bad, "a cut card is bad")
	broken := slice.clone(card, context.temp_allocator)
	broken[8192] = 'X'
	_, found, bad = play.ps1_icon(broken, context.temp_allocator)
	check(name, !found && bad, "a save block without its title frame is bad")
	broken[8192], broken[8194] = 'S', 0x14
	_, found, bad = play.ps1_icon(broken, context.temp_allocator)
	check(name, !found && bad, "4 icon frames are bad")
	empty := make([]u8, 128 * 1024, context.temp_allocator)
	_, found, bad = play.ps1_icon(empty, context.temp_allocator)
	check(name, !found && !bad, "an empty card has no icon")

	sys := make([]u8, 964, context.temp_allocator)
	copy(sys, "PS2D")
	for c in ([?]struct {
			field: string,
			ok:    bool,
		}{{"icon0.ico", true}, {"../icon0.ico", false}, {"..", false}, {"", false}, {"a\x01b", false}}) {
		slice.zero(sys[0x104:][:64])
		copy(sys[0x104:], c.field)
		got, ok := play.icon_sys_list(sys)
		check(name, ok == c.ok && (!ok || got == c.field), fmt.tprintf("icon.sys %q: %q %v", c.field, got, ok))
	}
	_, sys_ok := play.icon_sys_list(sys[:963])
	check(name, !sys_ok, "a cut icon.sys")

	raw := make([]u8, 128 * 128 * 2, context.temp_allocator)
	endian.put_u16(raw, .Little, RED_555)
	icos := [?]struct {
		what: string,
		ico:  []u8,
		want: u32,
	} {
		{"raw", ps2_ico(0x07, raw), RED},
		{"a run", ps2_ico(0x0f, rle(0x4000, RED_555)), RED},
		{"literals and a run", ps2_ico(0x0f, rle(0xfffe, GREEN_555, BLUE_555, 0x3ffe, RED_555)), GREEN},
	}
	for c in icos {
		got, ok := play.ps2_icon(c.ico, play.ICON_LIGHT_FLAT, context.temp_allocator)
		n :: 96
		if ok {
			play.icon_draw(&got, n, 0, 0, context.temp_allocator)
		}
		check(name, ok && got.kind == .PS2 && len(got.px) == n * n && got.px[n / 4 * n + n / 4] == c.want && got.px[(n - 5) * n + n - 5] == 0, fmt.tprintf("ps2 icon, %s: %v %v %8x", c.what, ok, got.kind, got.px[n / 4 * n + n / 4] if len(got.px) == n * n else 0))
	}
	good := ps2_ico(0x07, raw)
	four := slice.clone(good, context.temp_allocator)
	four[16] = 4
	for c in ([?]struct {
			what: string,
			ico:  []u8,
		}{{"cut", good[:len(good) - 1]}, {"4 vertices", four}, {"a texture short a texel", ps2_ico(0x0f, rle(0x3fff, RED_555))}, {"not an icon", raw[:64]}}) {
		_, ok := play.ps2_icon(c.ico, play.ICON_LIGHT_FLAT, context.temp_allocator)
		check(name, !ok, fmt.tprintf("ps2 icon, %s, draws", c.what))
	}

	// icon.sys's light: corner colours, directions made unit length, a
	// colour that is not a number taken as 0; the shade a normal gets.
	put_f :: proc(b: []u8, o: int, v: f32) {endian.put_u32(b[o:], .Little, transmute(u32)v)}
	lsys := make([]u8, 964, context.temp_allocator)
	copy(lsys, "PS2D")
	for c, i in ([4][3]i32{{255, 0, 0}, {0, 255, 0}, {0, 0, 255}, {255, 255, 300}}) {
		for v, k in c {
			endian.put_u32(lsys[0x10 + 16 * i + 4 * k:], .Little, u32(v))
		}
	}
	put_f(lsys, 0x50 + 8, -2) // light 0 shines along -z
	put_f(lsys, 0x80, 0.5)
	put_f(lsys, 0x80 + 4, 0.25)
	put_f(lsys, 0x80 + 8, transmute(f32)u32(0x7fc00000))
	for k in 0 ..< 3 {
		put_f(lsys, 0xb0 + 4 * k, 0.1)
	}
	light := play.icon_sys_light(lsys)
	check(name, light.dir[0] == {0, 0, -1} && light.dir[1] == {} && light.col[0] == {0.5, 0.25, 0} && light.ambient == {0.1, 0.1, 0.1}, fmt.tprint("icon.sys light:", light))
	check(name, play.icon_sys_light(lsys[:963]) == play.ICON_LIGHT_FLAT, "a cut icon.sys lights flat")
	near :: proc(a, b: [3]f32) -> bool {return abs(a.x - b.x) < 1e-5 && abs(a.y - b.y) < 1e-5 && abs(a.z - b.z) < 1e-5}
	bright := light
	bright.ambient = {0.9, 0.9, 0.9}
	for c in ([?]struct {
			light:   play.Icon_Light,
			n, want: [3]f32,
		}{{light, {0, 0, 1}, {0.6, 0.35, 0.1}}, {light, {0, 0, -1}, {0.1, 0.1, 0.1}}, {light, {0, -0.6, 0.8}, {0.5, 0.3, 0.1}}, {bright, {0, 0, 1}, {1, 1, 0.9}}}) {
		got := play.icon_shade(c.light, c.n)
		check(name, near(got, c.want), fmt.tprint("shade of", c.n, got))
	}

	// Lit: clear around the model, the texel at half light; the spin a
	// step a 2 vblanks, 150 a turn; a half turn shows the triangle mirrored
	// left to right, and a turn back to the front draws the same picture.
	half := play.Icon_Light{ambient = {0.5, 0.5, 0.5}}
	n :: 96
	shaded, sok := play.ps2_icon(ps2_ico(0x07, raw), half, context.temp_allocator)
	check(name, sok && shaded.px == nil, "a lit icon, not drawn until asked")
	if sok {
		play.icon_draw(&shaded, n, 0, 0, context.temp_allocator)
		check(name, shaded.px[0] == 0 && shaded.px[n - 1] == 0 && shaded.px[n * n - 1] == 0 && shaded.px[n / 4 * n + n / 4] == 0xff800000, fmt.tprintf("lit: %8x %8x %8x %8x", shaded.px[0], shaded.px[n - 1], shaded.px[n * n - 1], shaded.px[n / 4 * n + n / 4]))
		front := slice.clone(shaded.px, context.temp_allocator)
		// Left and right of the middle, below it: the triangle's lower left.
		lo_l, lo_r := (n / 2 + n / 8) * n + n / 4, (n / 2 + n / 8) * n + n - 1 - n / 4
		check(name, shaded.px[lo_l] == 0xff800000 && shaded.px[lo_r] != 0xff800000, "the front: the lower left half")
		play.icon_draw(&shaded, n, play.SPIN_STEPS / 2, 0, context.temp_allocator)
		check(name, shaded.step == play.SPIN_STEPS / 2 && shaded.px[lo_l] != 0xff800000 && shaded.px[lo_r] == 0xff800000, fmt.tprintf("a half turn: %8x %8x", shaded.px[lo_l], shaded.px[lo_r]))
		play.icon_draw(&shaded, n, 0, 0, context.temp_allocator)
		check(name, slice.equal(front, shaded.px), "back to the front")
		// Another size draws again at that size; the same one is kept.
		play.icon_draw(&shaded, 48, 0, 0, context.temp_allocator)
		kept := raw_data(shaded.px)
		play.icon_draw(&shaded, 48, 0, 0, context.temp_allocator)
		check(name, len(shaded.px) == 48 * 48 && raw_data(shaded.px) == kept, "redrawn at another size, kept at the same")
	}
	for c in ([?][2]int{{0, 0}, {1, 0}, {2, 1}, {299, 149}, {300, 0}, {301, 0}}) {
		check(name, play.icon_spin(u64(c[0])) == c[1], fmt.tprint("spin at vblank", c[0], play.icon_spin(u64(c[0]))))
	}
	// An item swings to ICON_ROCK steps each way and back, never further.
	for c in ([?][2]int{{0, 0}, {75, play.ICON_ROCK}, {150, 0}, {225, -play.ICON_ROCK}, {300, 0}}) {
		check(name, play.icon_rock(u64(c[0])) == c[1], fmt.tprint("swing at vblank", c[0], play.icon_rock(u64(c[0]))))
	}
	widest := 0
	for v in 0 ..< 300 {
		widest = max(widest, abs(play.icon_rock(u64(v))))
	}
	check(name, widest == play.ICON_ROCK, fmt.tprint("swing widest:", widest))

	// On disc, under a data directory of the test's own.
	data, _ := filepath.join({tmp, "icon_data"}, context.temp_allocator)
	discs := [?]play.Library_Disc{{id = "SLUS-00001.a"}, {id = "SLUS-00002.b"}}
	g := play.Game {
		title  = "Icons",
		system = "ps1",
		discs  = {0},
	}
	disc_dir, _ := filepath.join({data, "discs", discs[0].id}, context.temp_allocator)
	cards := core.disc_path(disc_dir, .Cards, context.temp_allocator)
	slot1, _ := filepath.join({cards, "slot1.mcd"}, context.temp_allocator)
	slot2, _ := filepath.join({cards, "slot2.mcd"}, context.temp_allocator)
	if os.make_directory_all(cards) != nil || os.write_entire_file(slot1, card[:1000]) != nil || os.write_entire_file(slot2, card) != nil {
		check(name, false, "cannot write the cards")
		return
	}
	icon = play.game_icon(data, g, discs[:], context.temp_allocator)
	check(name, icon.kind == .PS1 && icon.frames == 3, fmt.tprint("slot2 after a bad slot1:", icon.kind, icon.frames))
	_ = os.remove(slot2)
	icon = play.game_icon(data, g, discs[:], context.temp_allocator)
	check(name, icon.kind == .Case, fmt.tprint("a bad card alone, its case:", icon.kind))
	// A set whose second disc has a save state's thumbnail: not a picture.
	g.discs = {0, 1}
	thumb_dir, _ := filepath.join({data, "discs", discs[1].id}, context.temp_allocator)
	if os.make_directory_all(thumb_dir) != nil {
		check(name, false, "cannot make the thumbnail's directory")
		return
	}
	red := make([]u32, 320 * 240, context.temp_allocator)
	slice.fill(red, 0xff0000)
	core.thumb_path = core.disc_path(thumb_dir, .Thumb, context.temp_allocator)
	core.thumb_save(red, 320, 320, 240, .Xrgb)
	core.thumb_path = ""
	icon = play.game_icon(data, g, discs[:], context.temp_allocator)
	check(name, icon.kind == .Case, fmt.tprint("a thumbnail, its case:", icon.kind))
	g.discs = {0}
	icon = play.game_icon(data, g, discs[:], context.temp_allocator)
	check(name, icon.kind == .Case && !icon.cover, fmt.tprint("never played, its case:", icon.kind))
}

// Twelve games on a 480 x 360 picture, GRID_COLS wide, the last a set of
// two discs: arrows move in two dimensions, stopping at the ends, a page is
// the grid's rows; Prev_Disc/Next_Disc pick the set's disc round, and do
// nothing for one disc; a point maps to its block, not a gap or past the
// last game, and to none on the settings screen. A PS1 icon shows its
// frames at 11 PAL vblanks each, and the grid's next frame comes when the
// nearest icon's does; the set's block has its count in the corner; a game
// with no picture gets a card shaped like its system's case, its title
// wrapped inside.
test_launcher_grid :: proc() {
	name :: "launcher_grid"
	data, _ := filepath.join({tmp, "grid_data"}, context.temp_allocator)
	old := core.env("DATA")
	os.set_env(core.env_name("DATA"), data)
	defer os.set_env(core.env_name("DATA"), old)
	l: play.Launcher
	defer play.launcher_destroy(&l)
	GAMES :: 12
	l.discs = make([dynamic]play.Library_Disc, GAMES + 1, context.temp_allocator)
	for &d, i in l.discs {
		d.id = fmt.tprintf("SLUS-%05d.x", i)
		d.info[.System], d.info[.Path] = "ps1", fmt.tprintf("/g/%d.iso", i)
	}
	index := [GAMES + 1]int{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}
	games := make([]play.Game, GAMES, context.temp_allocator)
	for &g, i in games {
		g.title, g.system, g.discs = fmt.tprintf("Game %d", i), "ps1", index[i:][:1]
	}
	games[2].title = "Breath of Fire IV Utsurowazaru Mono"
	games[GAMES - 1].discs = index[GAMES - 1:]
	play.launcher_set_games(&l, games)
	W, H :: 480, 360
	play.launcher_resize(&l, W, H)
	lo := l.layout
	check(name, lo.cols == play.GRID_COLS && lo.grid_rows == 3 && lo.block > 0, fmt.tprint("grid:", lo.cols, lo.grid_rows, lo.block))

	step :: proc(l: ^play.Launcher, a: play.Action) {_ = play.launcher_step(l, a)}
	moves := [?]struct {
		a:    play.Action,
		game: int,
	}{{.Right, 1}, {.Down, 6}, {.Down, 11}, {.Down, 11}, {.Left, 10}, {.Up, 5}, {.Page_Down, 11}, {.Page_Up, 0}, {.Left, 0}, {.Up, 0}}
	for m in moves {
		was := l.game
		step(&l, m.a)
		check(name, l.game == m.game && l.sel == l.games[l.game].discs[l.games[l.game].disc], fmt.tprintf("%v from %d: %d, want %d", m.a, was, l.game, m.game))
	}
	step(&l, .Next_Disc)
	check(name, l.game == 0 && l.sel == 0, "Next_Disc on one disc")
	play.launcher_select_row(&l, GAMES - 1)
	discs := [?]struct {
		a:   play.Action,
		sel: int,
	}{{.Next_Disc, 12}, {.Next_Disc, 11}, {.Prev_Disc, 12}}
	for d in discs {
		step(&l, d.a)
		check(name, l.game == GAMES - 1 && l.sel == d.sel, fmt.tprintf("%v: game %d disc %d, want %d", d.a, l.game, l.sel, d.sel))
	}

	at :: proc(l: ^play.Launcher, i: int) -> (x, y: int) {
		r := l.grid_row[i]
		y, _ = play.row_shown(l, r)
		return l.layout.grid_x + (i - l.grid[r].first) * l.layout.pitch, y
	}
	x6, y6 := at(&l, 6)
	x11, y11 := at(&l, 11)
	x12, y12 := x11 + lo.pitch, y11
	x0, y0 := at(&l, 0)
	check(name, play.launcher_block_at(&l, x0, y0) == 0 && play.launcher_block_at(&l, x6 + lo.block - 1, y6 + lo.block - 1) == 6 && play.launcher_block_at(&l, x11, y11) == 11, fmt.tprint("blocks by point:", y0, y6, y11, lo.grid_h, l.top, play.launcher_block_at(&l, x0, y0), play.launcher_block_at(&l, x6 + lo.block - 1, y6 + lo.block - 1), play.launcher_block_at(&l, x11, y11)))
	check(name, play.launcher_block_at(&l, x0, lo.list_y) == -1, "the heading row holds no block")
	check(name, play.launcher_block_at(&l, x6 + lo.block, y6) == -1 && play.launcher_block_at(&l, x6, y6 + lo.block) == -1 && play.launcher_block_at(&l, x12, y12) == -1 && play.launcher_block_at(&l, lo.grid_x - 1, lo.list_y) == -1, "gaps and past the last game")

	// A 3-frame PS1 icon on game 0, a 2-frame one on game 1.
	icon, _, _ := play.ps1_icon(ps1_card(), context.temp_allocator)
	two := icon
	two.frames = 2
	l.icons = make([]play.Save_Icon, GAMES, context.temp_allocator)
	l.icons[0], l.icons[1] = icon, two
	for c in ([?]struct {
			vblank:      u64,
			frame, next: int,
		}{{0, 0, 11}, {10, 0, 1}, {11, 1, 5}, {22, 2, 10}, {33, 0, 11}, {47, 1, 1}}) {
		l.vblank = c.vblank
		check(name, play.icon_frame(icon, c.vblank) == c.frame && play.launcher_next_frame(&l) == c.next, fmt.tprintf("vblank %d: frame %d next %d", c.vblank, play.icon_frame(icon, c.vblank), play.launcher_next_frame(&l)))
	}
	check(name, play.icon_frame(two, 15) == 0 && play.icon_frame(two, 16) == 1 && play.icon_frame(two, 32) == 0, "2 frames at 16 vblanks")
	px := make([]u32, W * H, context.temp_allocator)
	colors := [?]u32{RED, GREEN, BLUE}
	for f in 0 ..< 3 {
		l.vblank = u64(f) * 11
		play.launcher_draw(&l, px)
		inside := lo.grid_x + lo.block / 4
		check(name, has_color(px, W, inside, lo.list_y + lo.block / 4, lo.block / 2, lo.block / 2, colors[f] & 0xffffff) && !has_color(px, W, inside, lo.list_y + lo.block / 4, lo.block / 2, lo.block / 2, colors[(f + 1) % 3] & 0xffffff), fmt.tprint("frame drawn:", f))
	}
	check(name, play.launcher_next_frame(&l) >= 0, "animated on the list")
	l.screen = .Settings
	check(name, play.launcher_next_frame(&l) == -1 && play.launcher_block_at(&l, lo.grid_x, lo.list_y) == -1, "no frames or blocks on the settings screen")
	l.screen = .List
	l.icons[0], l.icons[1] = {}, {}
	check(name, play.launcher_next_frame(&l) == -1, "nothing animates")
	// A PS2 icon turns only while selected, the window woken each spin step;
	// unselected, it faces front again.
	tex := make([]u8, 128 * 128 * 2, context.temp_allocator)
	spun, _ := play.ps2_icon(ps2_ico(0x07, tex), play.ICON_LIGHT_FLAT, context.temp_allocator)
	l.icons[1] = spun
	check(name, play.launcher_next_frame(&l) == -1, "an unselected PS2 icon is still")
	play.launcher_select_row(&l, 1)
	l.vblank = 3
	check(name, play.launcher_next_frame(&l) == 1, fmt.tprint("the selected PS2 icon's next step:", play.launcher_next_frame(&l)))
	play.launcher_draw(&l, px)
	check(name, l.icons[1].step == 1, fmt.tprint("turned to", l.icons[1].step))
	play.launcher_select_row(&l, 0)
	play.launcher_draw(&l, px)
	check(name, l.icons[1].step == 0 && play.launcher_next_frame(&l) == -1, fmt.tprint("faces front again:", l.icons[1].step))
	l.icons[1] = {}

	// The set's badge, in its item's bottom right corner; none on game 10.
	// Games 2 and 3 have no cover: their case cards.
	l.icons[2], l.icons[3] = {kind = .Case, frames = 1}, {kind = .Case, frames = 1}
	play.launcher_draw(&l, px)
	x10, y10 := at(&l, 10)
	b := lo.block
	check(name, px[(y11 + b - 1) * W + x11 + b - 1] == 0x14181e && has_color(px, W, x11 + b - 10, y11 + b - 10, 10, 10, 0xd8d8d8), "the set's badge")
	check(name, px[(y10 + b - 1) * W + x10 + b - 1] != 0x14181e, "no badge on one disc")
	// Game 2's long title, in white: its second line drawn, nothing right of
	// its item or below it.
	x2, y2 := at(&l, 2)
	k := max(lo.scale / 2, 1)
	line := (core.FONT_GLYPH + 1) * k
	check(name, has_color(px, W, x2, y2 + line, b, line, 0xffffff), "a title's second line")
	check(name, !has_color(px, W, x2 + b, y2, lo.pitch - b, b, 0xffffff) && !has_color(px, W, x2, y2 + b, b, lo.row_pitch - b, 0xffffff), "a title kept inside its item")
	// Its case, front on, seen from a little above: a PS1 one square with a
	// grey spine strip on its front; a PS2 one (game 3) upright and
	// narrower, its strip blue, the item clear beside it. The front is
	// case_front's size about the item's middle,
	// a few pixels higher: the view shows the case's top.
	fw, fh := play.case_front(1, b)
	cx, cy := x2 + b / 2, y2 + b / 2
	// The card in the front's lower right, round its title's lines.
	card := has_color(px, W, cx, cy + fh / 2 - 14, fw / 2 - 4, 8, 0x24262c)
	spine := px[cy * W + cx - fw / 2 + 3]
	check(name, l.icons[2].kind == .Case && card && spine == 0xb0b2ba, fmt.tprintf("a PS1 case: %v %v %6x", l.icons[2].kind, card, spine))
	l.games[3].system = "ps2"
	play.icon_forget(&l.icons[3])
	play.launcher_draw(&l, px)
	x3, y3 := at(&l, 3)
	fw, fh = play.case_front(f32(5) / 7, b)
	cx, cy = x3 + b / 2, y3 + b / 2
	beside, spine2, card2 := px[cy * W + x3 + 1], px[cy * W + cx - fw / 2 + 3], px[(cy + fh / 2 - 10) * W + cx + fw / 2 - 10]
	check(name, beside != 0x24262c && beside != 0x1e3c9c && spine2 == 0x1e3c9c && card2 == 0x24262c, fmt.tprintf("a PS2 case: %6x %6x %6x", beside, spine2, card2))
}

// test_launcher_sections: PS2 games, then PS1 games, each under its heading
// row and starting a row; up and down cross a heading to the next row of
// games, and a heading row holds no block.
test_launcher_sections :: proc() {
	name :: "launcher_sections"
	data, _ := filepath.join({tmp, "sections_data"}, context.temp_allocator)
	old := core.env("DATA")
	os.set_env(core.env_name("DATA"), data)
	defer os.set_env(core.env_name("DATA"), old)
	l: play.Launcher
	defer play.launcher_destroy(&l)
	N :: 10
	l.discs = make([dynamic]play.Library_Disc, N, context.temp_allocator)
	index := [N]int{0, 1, 2, 3, 4, 5, 6, 7, 8, 9}
	games := make([]play.Game, N, context.temp_allocator)
	// 7 PS2 games: a row of GRID_COLS (5), a short row of 2; 3 PS1.
	for &g, i in games {
		sys := "ps2" if i < 7 else "ps1"
		l.discs[i].id = fmt.tprintf("SLUS-%05d.x", i)
		l.discs[i].info[.System], l.discs[i].info[.Path] = sys, fmt.tprintf("/g/%d.iso", i)
		g.title, g.system, g.discs = fmt.tprintf("Game %d", i), sys, index[i:][:1]
	}
	play.launcher_set_games(&l, games)
	play.launcher_resize(&l, 480, 360)
	lo := l.layout
	heads := 0
	for g in l.grid {
		heads += 1 if g.count == 0 else 0
	}
	check(name, lo.cols == 5 && len(l.grid) == 5 && heads == 2 && l.grid[0].count == 0 && l.grid[3].count == 0 && l.grid[2].count == 2 && l.grid[4].first == 7, fmt.tprint("grid:", lo.cols, l.grid))
	moves := [?]struct {
		from: int,
		a:    play.Action,
		game: int,
	} {
		{1, .Down, 6}, // into the short last PS2 row's column
		{3, .Down, 6}, // past its end: its last
		{6, .Down, 8}, // across the PlayStation heading, its column
		{5, .Down, 7},
		{7, .Up, 5}, // up from the first PS1 row, across the heading
		{9, .Up, 6}, // its column past the short row's end: its last
		{2, .Up, 0}, // past the first row: the first game
		{8, .Down, 9}, // past the last row: the last game
		{6, .Right, 7}, // left and right go by the list
		{7, .Left, 6},
	}
	for m in moves {
		play.launcher_select_row(&l, m.from)
		_ = play.launcher_step(&l, m.a)
		check(name, l.game == m.game, fmt.tprintf("%v from %d: %d, want %d", m.a, m.from, l.game, m.game))
	}
	// Hit tests: each heading row holds no block; the blocks below do.
	play.launcher_select_row(&l, 0)
	for r in 0 ..< len(l.grid) {
		y, shown := play.row_shown(&l, r)
		if !shown {
			continue
		}
		if l.grid[r].count == 0 {
			for x := lo.grid_x; x < lo.grid_x + lo.cols * lo.pitch; x += lo.pitch / 2 {
				check(name, play.launcher_block_at(&l, x, y) == -1 && play.launcher_block_at(&l, x, y + lo.head - 1) == -1, fmt.tprint("a block in heading row", r, "at", x))
			}
		} else {
			check(name, play.launcher_block_at(&l, lo.grid_x, y) == l.grid[r].first, fmt.tprint("row", r, "block:", play.launcher_block_at(&l, lo.grid_x, y)))
		}
	}
}
