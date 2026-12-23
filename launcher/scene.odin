// A small software renderer in the manner of the consoles (docs/look.md): light
// at the corners of a few hundred triangles, small textures made here from
// numbers, a depth for each pixel. A PS2 scene has its textures smoothed; a PS1
// one has its corners on whole pixels, no smoothing, and 15-bit colour with a dot
// pattern.
//
// x is to the right, y down and z to the viewer. What reaches the pixels is whole
// numbers, or sums, products and square roots of f32, which every processor
// rounds alike.
package launcher

import "core:math"
import "core:math/linalg"

@(private)
Vert :: struct {
	p, n: [3]f32,
	uv:   [2]f32, // in turns of the texture
	c, a: f32, // how much of the light it takes, and its opacity
}

@(private)
Mesh :: struct {
	v: [dynamic]Vert,
	t: [dynamic]i32,
}

@(private)
Tex :: struct {
	px:   []u32, // opacity, red, green, blue
	w, h: int, // when it repeats, powers of two
	wrap: bool,
}

@(private)
Blend :: enum {
	None, // hides what is behind it
	Mix,
	Add,
}

// What a mesh is made of.
@(private)
Paint :: struct {
	tex:   ^Tex,
	col:   [3]f32, // 0..255
	shine: f32, // a broad soft light, matte plastic's: nothing here mirrors
	broad: f32,
	unlit: bool,
	blend: Blend,
	bias:  f32, // nearer than it is, a part of its distance
	deep:  bool, // a large face that leans: its texture in perspective
	even:  bool, // light added, one colour to a triangle
}

// The picture a scene is drawn into: colours multiplied by their opacity, and
// how near each pixel is; with no z, what comes later is over what came before.
@(private)
Target :: struct {
	px:   []u32,
	z:    []f32,
	w, h: int,
	clip: Rect,
	ps1:  bool,
}

// The viewer is `far` from `to`, which is at mid, k pixels a point there; lowered
// by the angle of the sine and cosine sn and cs, so a little of the near sides
// shows.
@(private)
Eye :: struct {
	to:        [3]f32,
	far:       f32,
	sn, cs, k: f32,
	mid:       [2]f32,
}

@(private)
Lamps :: struct {
	ambient: f32,
	dir:     [2][3]f32, // to the light
	dir_k:   [2]f32,
	lamp:    [3]f32, // a near one
	lamp_k:  f32,
	reach:   f32,
}

// A corner on the picture.
@(private)
Corner :: struct {
	x, y: f32,
	v:    [8]f32, // depth, red, green, blue, u, v, opacity, 1 / distance
}

@(private)
unit :: proc(v: [3]f32) -> [3]f32 {
	return v / max(math.sqrt(v.x * v.x + v.y * v.y + v.z * v.z), 1e-9)
}

// Where p is on the picture, and how much larger than at `to`.
@(private)
eye_see :: proc(e: Eye, p: [3]f32) -> (x, y, w: f32) {
	d := p - e.to
	w = e.far / (e.far - d.y * e.sn - d.z * e.cs)
	return e.mid.x + d.x * w * e.k, e.mid.y + (d.y * e.cs - d.z * e.sn) * w * e.k, w
}

// base to a whole power: libraries' own differ in the last bit.
@(private = "file")
power :: proc(base, e: f32) -> f32 {
	r, b := f32(1), base
	for n := int(e); n > 0; n >>= 1 {
		if n & 1 != 0 {
			r *= b
		}
		b *= b
	}
	return r
}

@(private)
mesh_make :: proc() -> (m: Mesh) {
	m.v = make([dynamic]Vert, 0, 128, context.temp_allocator)
	m.t = make([dynamic]i32, 0, 512, context.temp_allocator)
	return
}

// A clear picture of its own for a scene, w by h.
@(private)
target_make :: proc(w, h: int, ps1 := false) -> Target {
	return {make([]u32, w * h, context.temp_allocator), make([]f32, w * h, context.temp_allocator), w, h, {0, 0, w, h}, ps1}
}

// A scene drawn straight on a picture, in its own pixels, seen from above.
@(private)
target_on :: proc(cv: Canvas) -> (t: Target, e: Eye) {
	return {px = cv.px, w = cv.w, h = cv.h, clip = {0, 0, cv.w, cv.h}}, {far = 1e5, cs = 1, k = 1}
}

@(private)
mesh_draw :: proc(t: ^Target, m: Mesh, p: Paint, e: Eye, l: Lamps) {
	p := p
	o := make([]Corner, len(m.v), context.temp_allocator)
	see := e.to + [3]f32{0, e.sn, e.cs} * e.far
	tw, th: f32 = 1, 1
	if p.tex != nil {
		tw, th = f32(p.tex.w), f32(p.tex.h)
	}
	for v, i in m.v {
		c := &o[i]
		w: f32
		c.x, c.y, w = eye_see(e, v.p)
		c.v[0] = w * (1 + p.bias)
		if t.ps1 {
			c.x, c.y = f32(int(c.x + 4096.5) - 4096), f32(int(c.y + 4096.5) - 4096)
		}
		d, s: f32 = 1, 0
		if !p.unlit {
			d = l.ambient
			for k in 0 ..< 2 {
				d += max(linalg.dot(v.n, l.dir[k]), 0) * l.dir_k[k]
			}
			to := l.dir[0]
			if l.lamp_k > 0 {
				to = l.lamp - v.p
				far2 := linalg.dot(to, to)
				to = unit(to)
				d += l.lamp_k * max(linalg.dot(to, v.n), 0) * min(l.reach * l.reach / far2, 1)
			}
			if p.shine > 0 {
				s = power(max(linalg.dot(unit(to + unit(see - v.p)), v.n), 0), p.broad) * p.shine * 255
			}
		}
		for k in 0 ..< 3 {
			c.v[1 + k] = clamp((p.col[k] * d + s) * v.c, 0.5, 1000) * 65536
		}
		q := w if p.deep else 1
		c.v[4], c.v[5] = v.uv.x * tw * 65536 * q, v.uv.y * th * 65536 * q
		c.v[6] = clamp(v.a, 0, 1) * 256 * 65536
		c.v[7] = q
	}
	for i := 0; i + 2 < len(m.t); i += 3 {
		triangle(t, &o[m.t[i]], &o[m.t[i + 1]], &o[m.t[i + 2]], &p)
	}
}

// Four channels at once: c over d, a of 256.
@(private)
mix4 :: #force_inline proc "contextless" (d, c: u32, a: u32) -> u32 {
	i := 256 - a
	rb := ((d & 0xff00ff) * i + (c & 0xff00ff) * a + 0x800080) >> 8 & 0xff00ff
	ag := (d >> 8 & 0xff00ff) * i + (c >> 8 & 0xff00ff) * a + 0x800080
	return rb | ag & 0xff00ff00
}

// c's light on top of d's, no channel past 255; d's opacity stays.
@(private = "file")
add_light :: #force_inline proc "contextless" (d, c: u32) -> u32 {
	rb, g := (d & 0xff00ff) + (c & 0xff00ff), (d & 0xff00) + (c & 0xff00)
	rb |= 0x1000100 - (rb >> 8 & 0x10001)
	g |= 0x10000 - (g >> 8 & 0x100)
	return d & 0xff000000 | rb & 0xff00ff | g & 0xff00
}

// The texture's colour at u, v, in 65536ths of a texel.
@(private = "file")
sample :: #force_inline proc "contextless" (t: ^Tex, u, v: i32, smooth: bool) -> u32 #no_bounds_check {
	w, h := i32(t.w), i32(t.h)
	if !smooth {
		x, y := u >> 16, v >> 16
		if t.wrap {
			x, y = x & (w - 1), y & (h - 1)
		} else {
			x, y = clamp(x, 0, w - 1), clamp(y, 0, h - 1)
		}
		return t.px[y * w + x]
	}
	a, b := u - 0x8000, v - 0x8000
	x, y := a >> 16, b >> 16
	x1, y1 := x + 1, y + 1
	fx, fy := u32(a >> 8 & 255), u32(b >> 8 & 255)
	if t.wrap {
		x, y, x1, y1 = x & (w - 1), y & (h - 1), x1 & (w - 1), y1 & (h - 1)
	} else {
		x, y, x1, y1 = clamp(x, 0, w - 1), clamp(y, 0, h - 1), clamp(x1, 0, w - 1), clamp(y1, 0, h - 1)
	}
	return mix4(mix4(t.px[y * w + x], t.px[y * w + x1], fx), mix4(t.px[y1 * w + x], t.px[y1 * w + x1], fx), fy)
}

// A triangle, whichever way round it is. A pixel on an edge two share belongs to
// one of them.
@(private = "file")
triangle :: proc(t: ^Target, a, b, c: ^Corner, p: ^Paint) #no_bounds_check {
	a, b, c := a, b, c
	// From the top down.
	if b.y < a.y {a, b = b, a}
	if c.y < a.y {a, c = c, a}
	if c.y < b.y {b, c = c, b}
	y0 := max(int(math.ceil(a.y - 0.5)), t.clip.y)
	y1 := min(int(math.ceil(c.y - 0.5)), t.clip.y + t.clip.h)
	area := (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
	if y0 >= y1 || abs(area) < 1e-3 {
		return
	}
	left := area > 0 // the long edge a-c is at the left
	long := (c.x - a.x) / (c.y - a.y)
	up, low := (b.x - a.x) / max(b.y - a.y, 1e-9), (c.x - b.x) / max(c.y - b.y, 1e-9)
	// Where a row is inside it.
	span :: #force_inline proc(t: ^Target, a, b: ^Corner, long, up, low, fy: f32, left: bool) -> (x0, x1: int) {
		xa := a.x + (fy - a.y) * long
		xb := a.x + (fy - a.y) * up if fy < b.y else b.x + (fy - b.y) * low
		if !left {
			xa, xb = xb, xa
		}
		return max(int(math.ceil(xa - 0.5)), t.clip.x), min(int(math.ceil(xb - 0.5)), t.clip.x + t.clip.w)
	}
	if p.even {
		c := u32(min(a.v[1], 0xff0000)) & 0xff0000 | u32(min(a.v[2], 0xff0000)) >> 16 << 8 | u32(min(a.v[3], 0xff0000)) >> 16
		for y in y0 ..< y1 {
			x0, x1 := span(t, a, b, long, up, low, f32(y) + 0.5, left)
			for &q in t.px[y * t.w + x0:][:max(x1 - x0, 0)] {
				q = add_light(q, c)
			}
		}
		return
	}
	k := 1 / area
	gx := ((b.v - a.v) * (c.y - a.y) - (c.v - a.v) * (b.y - a.y)) * k
	gy := ((c.v - a.v) * (b.x - a.x) - (b.v - a.v) * (c.x - a.x)) * k
	lo, hi := linalg.min(a.v, linalg.min(b.v, c.v)), linalg.max(a.v, linalg.max(b.v, c.v))
	smooth := !t.ps1
	// Light through a texture, with nothing hidden: the loading room's glass.
	glass := p.blend == .Add && p.tex != nil && t.z == nil && smooth && !p.deep
	for y in y0 ..< y1 {
		fy := f32(y) + 0.5
		x0, x1 := span(t, a, b, long, up, low, fy, left)
		n := x1 - x0
		if n <= 0 {
			continue
		}
		at := a.v + gx * (f32(x0) + 0.5 - a.x) + gy * (fy - a.y)
		// Both ends kept inside what the corners hold: a sliver's slopes are
		// steep, and its numbers would run off.
		end := linalg.clamp(at + gx * f32(n - 1), lo, hi)
		at = linalg.clamp(at, lo, hi)
		step: [8]f32
		if n > 1 {
			step = (end - at) * (1 / f32(n - 1))
		}
		z, dz := at[0], step[0]
		r, g, bl := i32(at[1]), i32(at[2]), i32(at[3])
		dr, dg, db := i32(step[1]), i32(step[2]), i32(step[3])
		u, v, o := i32(at[4]), i32(at[5]), i32(at[6])
		du, dv, dop := i32(step[4]), i32(step[5]), i32(step[6])
		px := t.px[y * t.w + x0:][:n]
		if glass {
			for &q in px {
				s, m := sample(p.tex, u, v, true), u32(r) >> 16
				q = add_light(q, ((s & 0xff00ff) * m >> 8 & 0xff00ff) | ((s & 0xff00) * m >> 8 & 0xff00))
				r, u, v = r + dr, u + du, v + dv
			}
			continue
		}
		zb := t.z[y * t.w + x0:][:n] if t.z != nil else nil
		for x in 0 ..< n {
			near := z + dz * f32(x)
			if zb == nil || near >= zb[x] {
				cr, cg, cb, ca := u32(r) >> 16, u32(g) >> 16, u32(bl) >> 16, u32(o) >> 16
				if p.tex != nil {
					tu, tv := u, v
					if p.deep {
						w := 1 / (at[7] + step[7] * f32(x))
						tu, tv = i32((at[4] + step[4] * f32(x)) * w), i32((at[5] + step[5] * f32(x)) * w)
					}
					s := sample(p.tex, tu, tv, smooth)
					cr, cg, cb = cr * (s >> 16 & 255) * 257 >> 16, cg * (s >> 8 & 255) * 257 >> 16, cb * (s & 255) * 257 >> 16
					if q := s >> 24; q != 255 {
						ca = ca * (q + q >> 7) >> 8
					}
				}
				cr, cg, cb = min(cr, 255), min(cg, 255), min(cb, 255)
				if ca >= 4 {
					col := 0xff000000 | cr << 16 | cg << 8 | cb
					switch p.blend {
					case .None:
						px[x] = col
						if zb != nil {
							zb[x] = near
						}
					case .Mix:
						px[x] = mix4(px[x], col, min(ca, 256))
					case .Add:
						d := px[x]
						px[x] = d & 0xff000000 | min((d >> 16 & 255) + (cr * ca >> 8), 255) << 16 | min((d >> 8 & 255) + (cg * ca >> 8), 255) << 8 | min((d & 255) + (cb * ca >> 8), 255)
					}
				}
			}
			r, g, bl, u, v, o = r + dr, g + dg, bl + db, u + du, v + dv, o + dop
		}
	}
}

// 15-bit colour with the consoles' 4 x 4 dot pattern.
@(private)
ps1_color :: proc "contextless" (c: u32, x, y: int) -> u32 {
	@(static, rodata)
	DOTS := [16]i32{-4, 0, -3, 1, 2, -2, 3, -1, -3, 1, -4, 0, 3, -1, 2, -2}
	d := DOTS[(y & 3) * 4 + x & 3]
	out := c & 0xff000000
	for shift in ([3]uint{16, 8, 0}) {
		v := u32(clamp(i32(c >> shift & 255) + d, 0, 255)) & 0xf8
		out |= (v | v >> 5) << shift
	}
	return out
}

// Shapes.

// Turn an outline of (radius, height, light taken) round (cx, cy), n sides; k is
// its size, and fades the opacity of each ring when given.
@(private)
mesh_lathe :: proc(m: ^Mesh, cx, cy, k: f32, prof: [][3]f32, n: int, uvk: f32, fade: []f32 = nil) {
	prev := -1
	for q, i in prof {
		slope :: proc(a, b: [3]f32) -> [2]f32 {
			d := [2]f32{b.x - a.x, b.y - a.y}
			l := math.sqrt(d.x * d.x + d.y * d.y)
			return {-d.y, d.x} / l if l > 0 else {}
		}
		s := slope(prof[max(i - 1, 0)], q) + slope(q, prof[min(i + 1, len(prof) - 1)])
		l := math.sqrt(s.x * s.x + s.y * s.y)
		s = s / l if l > 0 else {0, -1}
		first := len(m.v)
		for j in 0 ..= n {
			sn, cs := sin_cos((f32(j) + 0.5) / f32(n) * 2 * math.PI)
			at := [2]f32{cx + cs * q.x * k, cy + sn * q.x * k}
			append(&m.v, Vert{{at.x, at.y, q.y * k}, {-cs * s.x, -sn * s.x, -s.y}, at * uvk, q.z, fade[i] if fade != nil else 1})
		}
		if prev >= 0 {
			for j in 0 ..< n {
				a, b := i32(prev + j), i32(first + j)
				append(&m.t, a, a + 1, b, b, a + 1, b + 1)
			}
		}
		prev = first
	}
}

// The outline p, d inside of itself.
@(private = "file")
outline_inset :: proc(p: [][2]f32, d: f32) -> [][2]f32 {
	out := make([][2]f32, len(p), context.temp_allocator)
	side :: proc(u, v: [2]f32) -> [2]f32 {
		e := v - u
		return {-e.y, e.x} / max(math.sqrt(e.x * e.x + e.y * e.y), 1e-6)
	}
	for q, i in p {
		s := side(p[(i + len(p) - 1) % len(p)], q) + side(q, p[(i + 1) % len(p)])
		out[i] = q + s * min(2 / max(s.x * s.x + s.y * s.y, 1e-3), 1.6) * d
	}
	return out
}

// A solid of the convex outline p, clockwise as it is seen, whose edge goes
// through rings of (how far inside, height, light taken), the last one its flat
// top.
@(private)
mesh_solid :: proc(m: ^Mesh, p: [][2]f32, rings: [][3]f32, uvk: f32, fade: []f32 = nil) {
	n := len(p)
	prev := -1
	top: [][2]f32
	for r, i in rings {
		slope :: proc(a, b: [3]f32) -> [2]f32 {
			d := [2]f32{b.x - a.x, b.y - a.y}
			return [2]f32{d.y, d.x} / max(math.sqrt(d.x * d.x + d.y * d.y), 1e-6)
		}
		s := slope(rings[i - 1], r) if i > 0 else slope(r, rings[min(1, len(rings) - 1)])
		s += slope(r, rings[i + 1]) if i + 1 < len(rings) else {0, 1}
		s /= max(math.sqrt(s.x * s.x + s.y * s.y), 1e-6)
		top = outline_inset(p, r.x)
		first := len(m.v)
		for q, j in top {
			e := p[(j + 1) % n] - p[(j + n - 1) % n]
			e /= max(math.sqrt(e.x * e.x + e.y * e.y), 1e-6)
			append(&m.v, Vert{{q.x, q.y, r.y}, {e.y * s.x, -e.x * s.x, s.y}, q * uvk, r.z, fade[i] if fade != nil else 1})
		}
		if prev >= 0 {
			for j in 0 ..< n {
				a, b, c, d := i32(prev + j), i32(first + j), i32(prev + (j + 1) % n), i32(first + (j + 1) % n)
				append(&m.t, a, c, b, c, d, b)
			}
		}
		prev = first
	}
	last := len(rings) - 1
	mid: [2]f32
	for q in top {
		mid += q
	}
	mid /= f32(n)
	append(&m.v, Vert{{mid.x, mid.y, rings[last].y}, {0, 0, 1}, mid * uvk, rings[last].z, fade[last] if fade != nil else 1})
	c := i32(len(m.v) - 1)
	for j in 0 ..< n {
		append(&m.t, c, i32(prev + j), i32(prev + (j + 1) % n))
	}
}

// Four corners in order round a face, its whole texture on it.
@(private)
mesh_face :: proc(m: ^Mesh, p: [4][3]f32, n: [3]f32, c: f32 = 1, a: f32 = 1) {
	i := i32(len(m.v))
	UV := [4][2]f32{{0, 0}, {1, 0}, {1, 1}, {0, 1}}
	for q, k in p {
		append(&m.v, Vert{q, n, UV[k], c, a})
	}
	append(&m.t, i, i + 1, i + 2, i, i + 2, i + 3)
}

// A flat rectangle at height z, its whole texture on it.
@(private)
mesh_quad :: proc(m: ^Mesh, x, y, w, h, z: f32, c: f32 = 1, a: f32 = 1) {
	mesh_face(m, {{x, y, z}, {x + w, y, z}, {x + w, y + h, z}, {x, y + h, z}}, {0, 0, 1}, c, a)
}

// The textures, made once.

@(private)
Stuff :: enum {
	Key,
	Rubber,
	Fog, // the grey the games stand on
	Smoke, // a panel's
	Night, // the loading room's
	Glass, // what its cubes mirror
}

@(private = "file")
STUFF :: 128

@(private = "file")
stuff_px: [Stuff][2][STUFF * STUFF]u32
@(private = "file")
stuff_tex: [Stuff][2]Tex

// A texture; a PS1 scene's is half as large.
@(private)
stuff :: proc(s: Stuff, ps1 := false) -> ^Tex {
	i := 1 if ps1 else 0
	t := &stuff_tex[s][i]
	if t.w > 0 {
		return t
	}
	n := STUFF / 2 if ps1 else STUFF
	px := stuff_px[s][i][:n * n]
	switch s {
	case .Key:
		grain(px, n, 222, 18 if ps1 else 13, 5, 0.2)
	case .Rubber:
		grain(px, n, 205, 44 if ps1 else 38, 9, 0.5)
	case .Fog:
		cloud(px, n, 3, 11, 122, 42, 0)
	case .Smoke:
		cloud(px, n, 3, 8, 27, 14, 0)
	case .Night:
		cloud(px, n, 4, 21, 0, 130, 0)
	case .Glass:
		cloud(px, n, 4, 33, 0, {170, 203, 236}, 0.72)
	}
	t^ = {px = px, w = n, h = n, wrap = true}
	return t
}

@(private = "file")
next_random :: proc(s: ^u32) -> f32 {
	s^ = (s^ * 1103515245 + 12345) & 0x7fffffff
	return f32(s^ >> 7) / (1 << 24)
}

// Plastic's skin: small bumps lit from the upper left.
@(private = "file")
grain :: proc(px: []u32, n: int, base, much: f32, seed: u32, fine: f32) {
	a, b := make([]f32, n * n, context.temp_allocator), make([]f32, n * n, context.temp_allocator)
	s := seed * 9973 + 7
	for &v in a {
		v = next_random(&s)
	}
	at :: proc(v: []f32, n, x, y: int) -> f32 {
		return v[(y & (n - 1)) * n + x & (n - 1)]
	}
	for y in 0 ..< n {
		for x in 0 ..< n {
			q: f32
			for j in -1 ..= 1 {
				for i in -1 ..= 1 {
					q += at(a, n, x + i, y + j)
				}
			}
			b[y * n + x] = q / 9 * 0.55 + at(a, n, x, y) * 0.2 + (at(a, n, x + 1, y) + at(a, n, x, y + 1)) * 0.125
		}
	}
	for y in 0 ..< n {
		for x in 0 ..< n {
			e := (at(b, n, x + 1, y + 1) - at(b, n, x - 1, y - 1)) * 2.2 + (at(a, n, x, y) - 0.5) * fine
			px[y * n + x] = 0xff000000 | u32(clamp(base + e * much, 0, 255)) * 0x010101
		}
	}
}

// Fog, `octaves` of it, each twice as fine and half as strong: base, and gain
// for each 1 it is over `from`.
@(private = "file")
cloud :: proc(px: []u32, n, octaves: int, seed: u32, base, gain: [3]f32, from: f32) {
	o := make([]f32, n * n, context.temp_allocator)
	g := make([]f32, n * n, context.temp_allocator)
	s := seed
	f, a := 4, f32(1)
	for _ in 0 ..< octaves {
		for &v in g[:f * f] {
			v = next_random(&s)
		}
		for y in 0 ..< n {
			for x in 0 ..< n {
				i, j := x * f / n, y * f / n
				u, v := f32(x * f % n) / f32(n), f32(y * f % n) / f32(n)
				u, v = u * u * (3 - 2 * u), v * v * (3 - 2 * v)
				i1, j1 := (i + 1) % f, (j + 1) % f
				o[y * n + x] += a * ((g[j * f + i] * (1 - u) + g[j * f + i1] * u) * (1 - v) + (g[j1 * f + i] * (1 - u) + g[j1 * f + i1] * u) * v)
			}
		}
		f, a = f * 2, a / 2
	}
	for v, i in o {
		c: u32
		for k in 0 ..< 3 {
			c = c << 8 | u32(clamp(base[k] + max(v - from, 0) * gain[k], 0, 255))
		}
		px[i] = 0xff000000 | c
	}
}
