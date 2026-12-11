// What fills the sides of a touch screen wider than a picture of the console's
// shape, which would otherwise show two black bars. Beside a 4:3 picture (a
// title screen, a movie) a side whose edge hardly changes along the rows (a
// plain or graded backdrop) is carried on from its outermost column; any other
// is mirrored out and dimmed toward the screen's edge, so it reads as a
// surround and not as more of the picture. A movie's sides are always
// mirrored: which kind a picture's edge calls for changes from one to the
// next as the scene does, and the fill flickered between the two.
package psx_host

import sdl "vendor:sdl2"

// Whether the left and right edge of a 4:3 picture is a plain backdrop.
Side_Edges :: [2]bool

// The columns an edge is judged over, as a share of the picture's width.
@(private = "file")
EDGE_SHARE :: 32
// How far a channel may differ along a row of an even edge: past the dither of
// 15-bit colour.
@(private = "file")
EDGE_TOLERANCE :: 24
// An even edge stays even while one row in EDGE_ODD_ROWS differs or fewer; one
// that is not becomes so at one in EDGE_EVEN_ROWS. The gap keeps a movie's side
// from flickering between the two.
@(private = "file")
EDGE_ODD_ROWS :: 16
@(private = "file")
EDGE_EVEN_ROWS :: 64
// The brightness, of 255, of a surround where it meets the picture, full so
// that no seam shows there, and at the screen's edge.
@(private = "file")
SURROUND_NEAR :: 255
@(private = "file")
SURROUND_FAR :: 70
// The slices a mirrored side is drawn in, each a step dimmer: narrow enough
// that the steps do not show as stripes.
@(private = "file")
SURROUND_STEPS :: 50

// Judge the edges of a picture of XRGB8888 pixels, w by h; `was` is the last
// picture's verdict.
@(private)
side_edges :: proc(pixels: []u32, w, h: i32, was: Side_Edges) -> (even: Side_Edges) {
	reach := max(w / EDGE_SHARE, 2)
	// The last column is left out (side_fill).
	last := w - 2
	if last <= 2 * reach || h <= 0 || len(pixels) < int(w * h) {
		return
	}
	for &e, side in even {
		edge, inward: i32 = side == 0 ? 0 : last, side == 0 ? 1 : -1
		odd: i32
		for y in 0 ..< h {
			row := pixels[y * w:][:w]
			if !alike(row[edge], row[edge + inward * reach / 2]) || !alike(row[edge], row[edge + inward * reach]) {
				odd += 1
			}
		}
		e = odd <= h / (was[side] ? EDGE_ODD_ROWS : EDGE_EVEN_ROWS)
	}
	return
}

@(private = "file")
alike :: proc(a, b: u32) -> bool {
	for shift := u32(0); shift < 24; shift += 8 {
		if abs(i32(a >> shift & 0xff) - i32(b >> shift & 0xff)) > EDGE_TOLERANCE {
			return false
		}
	}
	return true
}

// The brightness of a surround `d` steps of `n` out from the picture.
@(private = "file")
surround_level :: proc(d, n: i32) -> u32 {
	return u32(SURROUND_NEAR - (SURROUND_NEAR - SURROUND_FAR) * d / n)
}

// Fill the canvas left and right of a 4:3 picture, the area `src` of
// `texture`, whose edges are `even`. Returns the part of the area to draw
// between them: all but a last column, which a movie leaves dark.
@(private)
side_fill :: proc(texture: ^sdl.Texture, src: sdl.Rect, even: Side_Edges) -> sdl.Rect {
	frame := canvas_4x3()
	if !touch_ui || frame.x <= 0 || src.w <= 2 {
		return src
	}
	area := src
	area.w -= 1
	// The picture's columns a margin's width of canvas covers.
	strip := clamp(frame.x * area.w / frame.w, 1, area.w)
	for flat, side in even {
		if flat {
			column := sdl.Rect{side == 0 ? area.x : area.x + area.w - 1, area.y, 1, area.h}
			dst := sdl.Rect{side == 0 ? 0 : frame.x + frame.w, 0, frame.x, frame.h}
			sdl.RenderCopy(host.renderer, texture, &column, &dst)
			continue
		}
		for i in i32(0) ..< SURROUND_STEPS {
			near, far := i * strip / SURROUND_STEPS, (i + 1) * strip / SURROUND_STEPS
			if far <= near {
				continue
			}
			part := sdl.Rect{side == 0 ? area.x + near : area.x + area.w - far, area.y, far - near, area.h}
			from, to := i * frame.x / SURROUND_STEPS, (i + 1) * frame.x / SURROUND_STEPS
			dst := sdl.Rect{side == 0 ? frame.x - to : frame.x + frame.w + from, 0, to - from, frame.h}
			lit := u8(surround_level(i, SURROUND_STEPS))
			sdl.SetTextureColorMod(texture, lit, lit, lit)
			sdl.RenderCopyEx(host.renderer, texture, &part, &dst, 0, nil, .HORIZONTAL)
		}
		sdl.SetTextureColorMod(texture, 255, 255, 255)
	}
	return area
}
