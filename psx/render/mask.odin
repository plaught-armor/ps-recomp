// Masks: a packet drawn only inside, or only outside, a convex shape on
// screen (not a PS1 feature).
//
// The game points mask_now at the mask of each packet the ordering-table
// walk reaches (scene_hooks packet), or at none; plot tests each pixel
// against it.
package psx_render

// Corners of a mask: an opening's four, plus one per cut at the near plane.
MASK_CORNERS :: 8

Mask :: struct {
	// The shape on screen, as packets hold positions: convex, n corners,
	// turning the way `turn` says (+1 or -1).
	corner: [MASK_CORNERS][2]f32,
	n:      int,
	turn:   f32,
	// Drawn inside the shape, or with false only outside it.
	inside: bool,
}

// The mask of the packet being drawn, during a walk.
mask_now: ^Mask

// Whether screen point `at` lies inside the convex shape of n corners
// turning `turn`; false when n < 3.
opening_holds :: proc(corner: [MASK_CORNERS][2]f32, n: int, turn: f32, at: [2]f32) -> bool #no_bounds_check {
	if n < 3 {
		return false
	}
	a := corner[n - 1]
	for i in 0 ..< n {
		b := corner[i]
		if !edge_holds(a, b, turn, at) {
			return false
		}
		a = b
	}
	return true
}

// Whether `at` lies on the inner side of the shape's edge a to b.
@(private = "file")
edge_holds :: #force_inline proc(a, b: [2]f32, turn: f32, at: [2]f32) -> bool {
	return !(((b.x - a.x) * (at.y - a.y) - (b.y - a.y) * (at.x - a.x)) * turn < 0)
}

// Whether mask p (the walk's when the pixel was drawn) lets a pixel whose
// middle is at screen x, y (as packets hold positions) be drawn.
@(private)
mask_lets :: proc(p: ^Mask, x, y: f32) -> bool {
	return opening_holds(p.corner, p.n, p.turn, {x, y}) == p.inside
}

// The pixels x0 ..= x1 of target row y whose middles mask p's shape holds,
// as mask_lets tests them one by one: lo ..= hi, empty when lo > hi. Each
// edge's test only grows or only shrinks along a row (every step of it
// rounds the same way as x grows), so each edge keeps a run at one end of
// the row and the shape the run the edges share; a search finds each end.
@(private)
mask_row :: proc(p: ^Mask, t: ^Target, e: ^Plot_Env, y, x0, x1: i32) -> (lo, hi: i32) #no_bounds_check {
	if p.n < 3 {
		return x0, x0 - 1
	}
	py := f32(y) * t.unit - f32(e.st.off_y) + 0.5 * t.unit
	middle :: #force_inline proc(t: ^Target, e: ^Plot_Env, x: i32, py: f32) -> [2]f32 {
		px := f32(x) * t.unit - f32(e.st.off_x)
		return {px + 0.5 * t.unit, py}
	}
	lo, hi = x0, x1
	a := p.corner[p.n - 1]
	for b in p.corner[:p.n] {
		first, last := edge_holds(a, b, p.turn, middle(t, e, lo, py)), edge_holds(a, b, p.turn, middle(t, e, hi, py))
		switch {
		case !first && !last:
			return x0, x0 - 1
		case !first:
			// The edge's run ends at hi: find where it starts.
			l, h := lo, hi
			for l + 1 < h {
				m := l + (h - l) / 2
				if edge_holds(a, b, p.turn, middle(t, e, m, py)) {h = m} else {l = m}
			}
			lo = h
		case !last:
			l, h := lo, hi
			for l + 1 < h {
				m := l + (h - l) / 2
				if edge_holds(a, b, p.turn, middle(t, e, m, py)) {l = m} else {h = m}
			}
			hi = l
		}
		a = b
	}
	return lo, hi
}
