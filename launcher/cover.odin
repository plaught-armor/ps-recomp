package launcher

// src (sw x sh, ch bytes a pixel, its grey or RGB) to dst (w x h RGB888),
// each pixel the average of its box.
shrink :: proc(src: []u8, sw, sh, ch: int, dst: []u8, w, h: int) {
	for ty in 0 ..< h {
		y0 := ty * sh / h
		y1 := max((ty + 1) * sh / h, y0 + 1)
		for tx in 0 ..< w {
			x0 := tx * sw / w
			x1 := max((tx + 1) * sw / w, x0 + 1)
			sum: [3]int
			for y in y0 ..< y1 {
				for x in x0 ..< x1 {
					o := (y * sw + x) * ch
					sum += {int(src[o]), int(src[o + min(1, ch - 1)]), int(src[o + min(2, ch - 1)])}
				}
			}
			k := (y1 - y0) * (x1 - x0)
			o := (ty * w + tx) * 3
			dst[o], dst[o + 1], dst[o + 2] = u8(sum[0] / k), u8(sum[1] / k), u8(sum[2] / k)
		}
	}
}

// A sw x sh RGB888 cover made w x h, each pixel the average of its box (a
// grown one's pixels repeated), opaque ARGB in allocator.
cover_fit :: proc(rgb: []u8, sw, sh, w, h: int, allocator := context.allocator) -> []u32 {
	fitted := make([]u8, w * h * 3, context.temp_allocator)
	shrink(rgb, sw, sh, 3, fitted, w, h)
	px := make([]u32, w * h, allocator)
	for &p, i in px {
		p = 0xff000000 | u32(fitted[3 * i]) << 16 | u32(fitted[3 * i + 1]) << 8 | u32(fitted[3 * i + 2])
	}
	return px
}
