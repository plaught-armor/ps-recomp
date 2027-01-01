// The picture a port draws over the game's (gs.overlay) on the GPU GS,
// against the blend worked out here per pixel: over images of one colour, at
// whole multiples of its size (each pixel an exact square), halved (the mean
// of four), at a size between, hanging over the edges, and with the image
// darkened under it.
package main

import "core:fmt"
import "core:os"
import "ps:ps2/gs"

@(private = "file")
W :: 24
@(private = "file")
H :: 16

@(private = "file")
seed: u64 = 0x2545f4914f6cdd1d

// xorshift64*, fixed seed: the same picture every run.
@(private = "file")
rnd :: proc() -> u64 {
	seed ~= seed >> 12
	seed ~= seed << 25
	seed ~= seed >> 27
	return seed * 0x2545f4914f6cdd1d
}

@(private = "file")
failed := 0

// How far a colour may be off: the device may round the colour, the alpha and
// the blend to 8 bits, half a level each.
@(private = "file")
TOLERANCE :: 1.5

// Red, green and blue of c over dst, which shade has darkened.
@(private = "file")
over :: proc(c, dst: [4]f32) -> (out: [4]f32) {
	for &o, i in out[:3] {o = c[i] + dst[i] * (1 - c.a)}
	return
}

// 0xAARRGGBB as {r, g, b, a}, 0..1, the colour multiplied by the alpha.
@(private = "file")
split :: proc(v: u32) -> [4]f32 {
	a := f32(v >> 24) / 255
	return {f32(v >> 16 & 0xff) / 255 * a, f32(v >> 8 & 0xff) / 255 * a, f32(v & 0xff) / 255 * a, a}
}

// The overlay drawn over a w x h image of the colour under, against want for
// each pixel of the picture, given its place in the area the overlay covers.
@(private = "file")
check :: proc(name: string, w, h: u32, under: u32, want: proc(dx, dy: i32) -> [4]f32) {
	o := gs.overlay
	got := gs.probe_hw_overlay(w, h, under)
	defer delete(got)
	dst := split(under | 0xff << 24)
	dst.rgb *= 1 - o.shade
	bad := 0
	for y in 0 ..< i32(h) {
		for x in 0 ..< i32(w) {
			dx, dy := x - o.x, y - o.y
			c: [4]f32
			if dx >= 0 && dy >= 0 && dx < o.dw && dy < o.dh {c = want(dx, dy)}
			e := over(c, dst)
			v := got[y * i32(w) + x]
			g := [3]i32{i32(v >> 16 & 0xff), i32(v >> 8 & 0xff), i32(v & 0xff)}
			for i in 0 ..< 3 {
				if abs(f32(g[i]) - e[i] * 255) > TOLERANCE {
					if bad == 0 {fmt.eprintfln("FAIL gs_overlay, %s: at %d,%d %v, want %v", name, x, y, g, e.rgb * 255)}
					bad += 1
					break
				}
			}
		}
	}
	if bad > 0 {
		fmt.eprintfln("FAIL gs_overlay, %s: %d of %d pixels", name, bad, w * h)
		failed += 1
	}
}

// The overlay's own pixel, and past an edge the edge's.
@(private = "file")
texel :: proc(x, y: i32) -> [4]f32 {
	return split(gs.overlay.px[clamp(y, 0, H - 1) * W + clamp(x, 0, W - 1)])
}

@(private = "file")
whole :: proc(dx, dy: i32) -> [4]f32 {
	return texel(dx * W / gs.overlay.dw, dy * H / gs.overlay.dh)
}

@(private = "file")
halved :: proc(dx, dy: i32) -> [4]f32 {
	x, y := 2 * dx, 2 * dy
	return (texel(x, y) + texel(x + 1, y) + texel(x, y + 1) + texel(x + 1, y + 1)) / 4
}

main :: proc() {
	if gs.overlay_on() {
		fmt.eprintln("FAIL gs_overlay: on before it is set")
		failed += 1
	}
	if !gs.hw_init(nil, 1) {
		fmt.eprintln("gs_overlay: skip, no Vulkan device")
		os.exit(failed != 0 ? 1 : 0)
	}
	// Every alpha, clear and solid pixels among them.
	px := make([]u32, W * H)
	for &p, i in px {
		p = u32(rnd() >> 32)
		if i % 7 == 0 {p &= 0x00ffffff}
		if i % 5 == 0 {p |= 0xff000000}
	}
	gs.overlay = {px = px, w = W, h = H, x = 5, y = 3, dw = W, dh = H}
	if !gs.overlay_on() {
		fmt.eprintln("FAIL gs_overlay: off with a picture set")
		failed += 1
	}
	check("1x", 40, 30, 0xff000000, whole)
	check("1x on white", 40, 30, 0xffffffff, whole)
	gs.overlay.shade = 0.35
	check("1x, darkened", 40, 30, 0xffe08040, whole)
	gs.overlay.x, gs.overlay.y, gs.overlay.dw, gs.overlay.dh = 11, 7, 3 * W, 3 * H
	check("3x, darkened", 100, 64, 0xffe08040, whole)
	gs.overlay.x, gs.overlay.y = -10, -8
	check("3x, over the edges", 40, 30, 0xff204060, whole)
	gs.overlay.x, gs.overlay.y, gs.overlay.dw, gs.overlay.dh = 2, 1, W / 2, H / 2
	check("halved", 16, 12, 0xff606060, halved)

	// Between two multiples only the edges mix, each one pixel wide: a
	// picture of one colour stays that colour up to its border.
	for &p in px {p = 0xff3366cc}
	gs.overlay.x, gs.overlay.y, gs.overlay.dw, gs.overlay.dh = 3, 2, W * 3 / 2, H * 3 / 2
	check("1.5x, one colour", 48, 32, 0xffffffff, whole)

	// A larger picture after a smaller one, then none: nothing is left on.
	large := make([]u32, 2 * W * H)
	for &p, i in large {p = 0xff000000 | u32(i) * 0x010203}
	gs.overlay = {px = large[:W * H], w = W, h = H, dw = W, dh = H}
	check("new pixels", W, H, 0xffffffff, whole)
	gs.overlay.w = 2 * W
	if gs.overlay_on() {
		fmt.eprintln("FAIL gs_overlay: on with fewer pixels than its size")
		failed += 1
	}
	gs.overlay = {}
	if gs.overlay_on() {
		fmt.eprintln("FAIL gs_overlay: on after it was cleared")
		failed += 1
	}
	if failed != 0 {os.exit(1)}
	fmt.println("ok gs_overlay")
}
