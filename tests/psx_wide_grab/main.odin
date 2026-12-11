// A copy from the frame buffer being drawn into texture memory in the wide
// picture (psx/render wide_grab): the columns past the console's take the
// wide buffer's margins, not the texture pages VRAM has there. With the wide
// picture off, from rows outside the drawing area, or from a box wholly right
// of the console's columns, VRAM is copied as it is. In a pass that leaves
// VRAM undrawn, the wide buffers give the whole box and the pass is not
// drawn again. At the console's resolution and the hi-res target's.
package main

import "core:fmt"
import "core:os"
import gpu "ps:psx/gpu"
import io "ps:psx/io"
import render "ps:psx/render"

@(private = "file")
MARGIN :: 100

// VRAM pixels, and the command colours that give them.
@(private = "file")
RED :: u16(0x001f)
@(private = "file")
GREEN :: u16(0x03e0)
@(private = "file")
BLUE :: u16(0x7c00)

@(private = "file")
failed: int

@(private = "file")
xy :: proc(x, y: i32) -> u32 {
	return u32(u16(y)) << 16 | u32(u16(x))
}

@(private = "file")
send :: proc(words: ..u32) {
	gpu.gp0_write_words(words)
}

@(private = "file")
draw_area :: proc(y: i32) {
	send(0xe3000000 | u32(y) << 10, 0xe4000000 | u32(y + 239) << 10 | 319, 0xe5000000 | u32(y) << 11)
}

// The buffer at row 256 red, margins too, with green marks in the margins;
// blue in VRAM's last columns, where a column left of 0 wraps to.
@(private = "file")
scene :: proc() {
	for &p in render.vram {p = 0}
	draw_area(256)
	send(0x02ff0000, xy(848, 256), xy(176, 240))
	send(0x020000ff, xy(0, 256), xy(320, 240))
	for mark in ([3][2]i32{{-MARGIN, 4}, {-40, 20}, {330, 10}}) {
		send(0x6000ff00, xy(mark.x, 0), xy(mark.y, 240))
	}
}

// What the wide buffer holds in console column x of a row of the scene.
@(private = "file")
wide_pixel :: proc(x: i32) -> u16 {
	c := clamp(x, -MARGIN, 319 + MARGIN)
	if c < -MARGIN + 4 || c >= -40 && c < -20 || c >= 330 && c < 340 {
		return GREEN
	}
	return RED
}

@(private = "file")
vram_pixel :: proc(x: i32) -> u16 {
	c := x & (render.VRAM_W - 1)
	return c >= 848 ? BLUE : c < 320 ? RED : 0
}

// Copy w columns from sx at row 266 to column 512 of row 0 and check them.
@(private = "file")
grab :: proc(name: string, sx, w: i32, from_wide: bool) {
	send(0x80000000, xy(sx, 266), xy(512, 0), xy(w, 4))
	for i in 0 ..< w {
		at := sx + i
		want := from_wide && (at < 0 || at >= 320) ? wide_pixel(at) : vram_pixel(at)
		for row in i32(0) ..< 4 {
			got := render.vram_at(512 + i, row)^
			if got != want {
				fmt.eprintfln("FAIL psx_wide_grab: %s: source column %d row %d is %4x, want %4x", name, at, row, got, want)
				failed += 1
				return
			}
		}
	}
}

// A pass that draws the wide buffers only: the buffer is drawn green there
// while VRAM keeps its red, and a grab reads the green without the pass
// having missed anything.
@(private = "file")
hi_only_pass :: proc() {
	io.events_frozen = true
	defer io.events_frozen = false
	if !render.hi_only_begin(true) {
		fmt.eprintln("FAIL psx_wide_grab: no hi-only pass")
		failed += 1
		return
	}
	send(0x6000ff00, xy(0, 0), xy(320, 100))
	send(0x80000000, xy(100, 266), xy(512, 0), xy(16, 4))
	if render.hi_only_end() {
		fmt.eprintln("FAIL psx_wide_grab: the grab marked the pass missed")
		failed += 1
	}
	if got := render.vram_at(512, 0)^; got != GREEN {
		fmt.eprintfln("FAIL psx_wide_grab: a grab in a hi-only pass is %4x, want %4x", got, GREEN)
		failed += 1
	}
}

main :: proc() {
	for scale in ([2]i32{1, 2}) {
		render.render_targets_set(scale)
		render.wide_set(MARGIN)
		scene()
		grab("left of the buffer", -48, 96, true)
		grab("past the left margin", -150, 100, true)
		grab("past the right edge", 300, 40, true)
		grab("wholly right of the buffer", 848, 16, false)
		hi_only_pass()
		draw_area(0)
		grab("outside the drawing area", -48, 96, false)
		render.wide_set(0)
		scene()
		grab("no wide picture", -48, 96, false)
		if failed != 0 {
			fmt.eprintfln("FAIL psx_wide_grab: at scale %d", scale)
			os.exit(1)
		}
	}
	fmt.println("ok psx_wide_grab: a grab past the console's columns reads the wide margins")
}
