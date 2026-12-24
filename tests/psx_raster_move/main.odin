// PS1 VRAM copies (GP0 80) in a walk whose draws are queued (raster_begin,
// two targets): a copy the queued draws meet draws them first, one they do
// not meet goes ahead of them, and either way VRAM and the hi-res target end
// as they would had each draw been drawn before the copy.
// The cases: a copy onto a queued draw's texels, out of the pixels it draws
// or onto them drains the queues; one onto the CLUT row a queued 4-bit draw
// reads keeps a copy of the row and leaves the queues, as does one no draw
// meets (its rows are not taken for others at the hi-res target's scale);
// one onto more CLUT rows than the queues keep (CLUT_KEEP, 8) drains.
// An area moved right by one onto itself is read before it is written, 128
// pixels of a row at a time, so only pixel 128 is a copy of a copy
// (JaCzekanski's ps1-tests gpu/vram-to-vram-overlap, up to 16 pixels wide).
package main

import "core:fmt"
import "core:os"
import gpu "ps:psx/gpu"
import render "ps:psx/render"

@(private = "file")
failed: int

@(private = "file")
fail :: proc(format: string, args: ..any) {
	fmt.eprint("FAIL psx_raster_move: ")
	fmt.eprintfln(format, ..args)
	failed += 1
	if failed > 20 {
		os.exit(1)
	}
}

@(private = "file")
Case :: struct {
	name:           string,
	// The draws' texture page word (GP0 E1) and the first one's CLUT word;
	// each next draw's CLUT is a row lower.
	texpage, clut:  u32,
	draws:          u32,
	// The copy, VRAM's sx, sy, w x h to dx, dy.
	sx, sy, dx, dy: u32,
	w, h:           u32,
	// Whether the copy draws the queues before it.
	drains:         bool,
	// The draws' y.
	y:              u32,
}

// Each draw: a 16 x 16 raw textured rectangle at 0, y.
@(private = "file")
DRAW_W :: 16

// VRAM before each run: a pattern with no transparent (zero) pixel, the
// hi-res target clear.
@(private = "file")
vram_reset :: proc() {
	for &p, i in render.vram {
		p = u16(i * 7) & 0x7ffe | 1
	}
	for &c in render.targets[1].rgb {c = 0}
	gpu.gp.uploading = false
	gpu.gp.need = 0
	gpu.gp.polyline = false
}

// Whether the draw's pixels are in the hi-res target yet.
@(private = "file")
drawn :: proc(at: u32) -> bool {
	t := &render.targets[1]
	for y in i32(at) << t.shift ..< i32(at + DRAW_W) << t.shift {
		for x in 0 ..< i32(DRAW_W) << t.shift {
			if t.rgb[y * t.w + x] != 0 {
				return true
			}
		}
	}
	return false
}

// Case c in a walk: the draw queued, then the copy. With `first`, the
// queues are drawn before the copy, the order the console draws them in.
// The result: whether the draw was drawn by the time the copy was done.
@(private = "file")
run :: proc(c: Case, first: bool) -> bool {
	vram_reset()
	setup := []u32 {
		0xe1000000 | c.texpage,
		0xe3000000, // draw area from 0, 0
		0xe4000000 | 511 << 10 | 1023, // to 1023, 511
		0xe5000000, // no offset
		0xe6000000, // no mask bits
	}
	for w in setup {gpu.gp0_write(w)}
	render.raster_begin()
	for i in 0 ..< c.draws {
		draw := []u32{0x65808080, c.y << 16, (c.clut + i << 6) << 16, DRAW_W << 16 | DRAW_W}
		for w in draw {gpu.gp0_write(w)}
	}
	if first {
		render.raster_sync()
	}
	move := []u32{0x80000000, c.sy << 16 | c.sx, c.dy << 16 | c.dx, c.h << 16 | c.w}
	for w in move {gpu.gp0_write(w)}
	was := drawn(c.y)
	render.raster_end()
	render.raster_wait()
	return was
}

main :: proc() {
	render.render_targets_set(2)
	// Texture pages: 15-bit at 640, 0 (E1 x 10, depth 2); 4-bit at 704, 0
	// (x 11, depth 0) with its CLUT at 0, 480.
	page15 :: 0x100 | 10
	page4 :: 11
	clut4 :: 480 << 6
	cases := []Case {
		{"texels", page15, 0, 1, 800, 100, 644, 4, 8, 8, true, 0},
		{"drawn", page15, 0, 1, 4, 4, 300, 300, 8, 8, true, 0},
		{"over", page15, 0, 1, 300, 300, 4, 4, 8, 8, true, 0},
		{"clut", page4, clut4, 1, 0, 490, 0, 480, 16, 1, false, 0},
		{"cluts", page4, clut4, 9, 0, 500, 0, 480, 16, 9, true, 0},
		{"apart", page15, 0, 1, 900, 300, 900, 400, 32, 32, false, 0},
		// The draw's rows are its own at the hi-res target's scale too.
		{"above", page15, 0, 1, 900, 300, 0, 128, 16, 16, false, 256},
		{"below", page15, 0, 1, 900, 300, 4, 260, 8, 8, true, 256},
	}
	want := make([]u16, len(render.vram))
	want_hi := make([]u32, len(render.targets[1].rgb))
	for c in cases {
		run(c, true)
		copy(want, render.vram[:])
		copy(want_hi, render.targets[1].rgb)
		if was := run(c, false); was != c.drains {
			fail("%s: the copy drew the queues %v, want %v", c.name, was, c.drains)
		}
		for i in 0 ..< len(want) {
			if render.vram[i] != want[i] {
				fail("%s: VRAM %d,%d %4x, drawn first %4x", c.name, i % render.VRAM_W, i / render.VRAM_W, render.vram[i], want[i])
				break
			}
		}
		for i in 0 ..< len(want_hi) {
			if render.targets[1].rgb[i] != want_hi[i] {
				fail("%s: hi-res target pixel %d %8x, drawn first %8x", c.name, i, render.targets[1].rgb[i], want_hi[i])
				break
			}
		}
		free_all(context.temp_allocator)
	}
	for x in 0 ..< 160 {render.vram[64 + x] = u16(x + 1)}
	render.move_image(64, 0, 65, 0, 150, 1)
	for x in 0 ..< 150 {
		from := x == 128 ? 128 : x + 1
		if got := int(render.vram[65 + x]); got != from {
			fail("moved right by one: pixel %d is %d, want %d", x, got, from)
		}
	}
	if failed > 0 {
		os.exit(1)
	}
	fmt.println("ok psx_raster_move")
}
