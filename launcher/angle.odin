package launcher

// The sine and cosine of a angle in radians, the same to the last bit on every
// processor, which a system's own are not: a picture must not differ between a
// PC, a phone and a page.
sin_cos :: proc(a: f32) -> (s, c: f32) {
	PI :: 3.14159265358979323846
	// Within half a turn, and then a quarter: sine is the same mirrored there.
	x := f64(a)
	turns := x / (2 * PI)
	x -= f64(i64(turns + (0.5 if turns >= 0 else -0.5))) * (2 * PI)
	flip := abs(x) > PI / 2
	if flip {
		x = (PI if x > 0 else -PI) - x
	}
	// Taylor's series, past an f32's last bit at a quarter turn.
	q := x * x
	sine := x * (1 - q / 6 * (1 - q / 20 * (1 - q / 42 * (1 - q / 72 * (1 - q / 110 * (1 - q / 156 * (1 - q / 210 * (1 - q / 272))))))))
	cosine := 1 - q / 2 * (1 - q / 12 * (1 - q / 30 * (1 - q / 56 * (1 - q / 90 * (1 - q / 132 * (1 - q / 182 * (1 - q / 240)))))))
	return f32(sine), f32(-cosine if flip else cosine)
}
