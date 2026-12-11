// A polygon the game keeps to the wide picture's margins (render
// packet_margin): it fills the margins on either side of the console's
// columns, and leaves VRAM, the shown target and the wide target's own copy of
// the console's columns as they were. Unmarked, the same polygon draws in all
// of them. At the console's resolution and the hi-res target's.
package main

import "core:fmt"
import "core:os"
import gpu "ps:psx/gpu"
import render "ps:psx/render"

@(private = "file")
MARGIN :: 100

@(private = "file")
failed: int

@(private = "file")
xy :: proc(x, y: i32) -> u32 {
	return u32(u16(y)) << 16 | u32(u16(x))
}

// A red quad across the console's columns and both margins, rows 0 to 59.
@(private = "file")
quad :: proc() {
	gpu.gp0_write_words({0xe3000000, 0xe4000000 | 239 << 10 | 319, 0xe5000000})
	gpu.gp0_write_words({0x280000ff, xy(-MARGIN, 0), xy(320 + MARGIN, 0), xy(-MARGIN, 59), xy(320 + MARGIN, 59)})
}

// Whether the wide target holds a drawn pixel at console column x (negative
// in the left margin), row 30.
@(private = "file")
wide_drawn :: proc(x: i32) -> bool {
	t := render.wide_target()
	i := (30 << u32(t.shift)) * t.w + (x + MARGIN) << u32(t.shift)
	return t.shift == 0 ? t.pix[i] != 0 : t.rgb[i] != 0
}

@(private = "file")
check :: proc(ok: bool, scale: i32, what: string) {
	if !ok {
		fmt.eprintfln("FAIL psx_wide_margin: at scale %d: %s", scale, what)
		failed += 1
	}
}

main :: proc() {
	for scale in ([2]i32{1, 2}) {
		// The wide buffers start from VRAM as it is.
		for &p in render.vram {p = 0}
		render.render_targets_set(scale)
		render.wide_set(MARGIN)

		render.packet_margin = true
		quad()
		render.packet_margin = false
		check(render.vram_at(10, 30)^ == 0, scale, "a margin polygon drew into VRAM")
		check(!wide_drawn(10), scale, "a margin polygon drew over the console's columns")
		check(!wide_drawn(319), scale, "a margin polygon drew at the console's last column")
		check(wide_drawn(-1) && wide_drawn(-MARGIN), scale, "a margin polygon left the left margin empty")
		check(wide_drawn(320) && wide_drawn(319 + MARGIN), scale, "a margin polygon left the right margin empty")

		for &p in render.vram {p = 0}
		render.wide_set(0)
		render.wide_set(MARGIN)
		quad()
		check(render.vram_at(10, 30)^ != 0, scale, "an unmarked polygon missed VRAM")
		check(wide_drawn(10) && wide_drawn(-1) && wide_drawn(320), scale, "an unmarked polygon missed the wide picture")
		if failed != 0 {
			os.exit(1)
		}
	}
	fmt.println("ok psx_wide_margin: a margin polygon draws beside the console's columns only")
}
