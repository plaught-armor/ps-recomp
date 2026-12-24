// ---------------------------------------------------------------- texture

// Local memory as it was before the batch, for primitives that sample what
// they draw over (gs-gpu.js, feedback and wordFits).
@group(0) @binding(4) var<storage, read> snap: array<u32>;

// The word of a 32-bit frame that is this pixel's, and the bits of it a
// 24-bit one leaves: no other pixel of the batch writes it, so a texel in it
// is what the primitives before this one left in fraw.
var<private> own_w: u32;
var<private> own_hi: u32;

// The ordered pass: bit k is set when the pixel's texel k is one that an
// earlier pixel wrote, so in memory; else it is in the snapshot.
var<private> live_taps: u32;

fn tex_word(w: u32) -> u32 {
	if (ORDERED) {
		let live = (live_taps & 1u) != 0u;
		live_taps >>= 1u;
		if (live) {return vram[w];}
		return snap[w];
	}
	if (SNAP) {
		if (w == own_w) {return fraw | own_hi;}
		return snap[w];
	}
	return vram[w];
}

fn expand16(c: u32) -> u32 {
	let rgb = ((c & 0x1fu) << 3u) | ((c & 0x3e0u) << 6u) | ((c & 0x7c00u) << 9u);
	if ((c & 0x8000u) != 0u) {return rgb | (S(37u) << 24u);}
	if (F_AEM() != 0u && (c & 0x7fffu) == 0u) {return rgb;}
	return rgb | (S(36u) << 24u);
}

// Every proc below is called from one place, and what repeats is a loop:
// shader compilers inline all calls, and the generic pipeline would grow
// past what they compile in reasonable time.

// Where a column and a row of texels lie: a texel is at base + c.x + r.x +
// (c.y ^ r.y) in units of the format's size, addr32 to addr4 of
// gs-gpu-core.wgsl taken apart, as a filtered sample has two of each.
fn tex_col(x: u32) -> vec2<u32> {
	var at: vec2<u32>;
	switch (F_TPSM()) {
		case 2u: {at = vec2<u32>((x >> 6u) << 12u, bit(x, 3u, 0u) | bit(x, 0u, 1u) | ((x & 6u) << 2u) | bit(x, 4u, 8u) | bit(x, 5u, 10u));}
		case 3u: {at = vec2<u32>((x >> 6u) << 12u, bit(x, 3u, 0u) | bit(x, 0u, 1u) | ((x & 6u) << 2u) | bit(x, 4u, 8u) | bit(x, 5u, 11u));}
		case 4u: {at = vec2<u32>((x >> 7u) << 13u, bit(x, 3u, 1u) | bit(x, 0u, 2u) | bit(x, 1u, 4u) | bit(x, 2u, 5u) | bit(x, 4u, 8u) | bit(x, 5u, 10u) | bit(x, 6u, 12u));}
		case 5u: {at = vec2<u32>((x >> 7u) << 14u, bit(x, 3u, 1u) | bit(x, 4u, 2u) | bit(x, 0u, 3u) | bit(x, 1u, 5u) | bit(x, 2u, 6u) | bit(x, 5u, 10u) | bit(x, 6u, 12u));}
		default: {at = vec2<u32>((x >> 6u) << 11u, (x & 1u) | ((x & 6u) << 1u) | bit(x, 3u, 6u) | bit(x, 4u, 8u) | bit(x, 5u, 10u));}
	}
	return at;
}

fn tex_row(y: u32, bw: u32) -> vec2<u32> {
	var at: vec2<u32>;
	switch (F_TPSM()) {
		case 2u: {at = vec2<u32>(((y >> 6u) * bw) << 12u, bit(y, 0u, 2u) | ((y & 6u) << 4u) | bit(y, 3u, 7u) | bit(y, 4u, 9u) | bit(y, 5u, 11u));}
		case 3u: {at = vec2<u32>(((y >> 6u) * bw) << 12u, bit(y, 0u, 2u) | ((y & 6u) << 4u) | bit(y, 3u, 7u) | bit(y, 5u, 9u) | bit(y, 4u, 10u));}
		case 4u: {at = vec2<u32>(((y >> 6u) * (bw >> 1u)) << 13u, bit(y, 1u, 0u) | bit(y, 0u, 3u) | bit(y ^ (y >> 1u), 1u, 5u) | ((y & 12u) << 4u) | bit(y, 4u, 9u) | bit(y, 5u, 11u));}
		case 5u: {at = vec2<u32>(((y >> 7u) * (bw >> 1u)) << 14u, bit(y, 1u, 0u) | bit(y, 0u, 4u) | bit(y ^ (y >> 1u), 1u, 6u) | ((y & 12u) << 5u) | bit(y, 4u, 9u) | bit(y, 5u, 11u) | bit(y, 6u, 13u));}
		default: {at = vec2<u32>(((y >> 5u) * bw) << 11u, ((y & 1u) << 1u) | ((y & 6u) << 3u) | bit(y, 3u, 7u) | bit(y, 4u, 9u));}
	}
	return at;
}

// The texel in column c and row r of a level at bp, RGBA8888: fetch. c and r
// have the texel's x and y last, which the formats without a tex_col need.
fn texel(bp: u32, c: vec3<u32>, r: vec3<u32>, bw: u32) -> u32 {
	let k = F_TPSM();
	let at = c.x + r.x + (c.y ^ r.y);
	var w: u32; // the texel's word, and its place there
	var sh = 0u;
	var m = 0xffffffffu;
	switch (k) {
		case 2u, 3u: {
			let a = (bp << 7u) + at;
			w = (a >> 1u) & VMASK;
			sh = (a & 1u) * 16u;
			m = 0xffffu;
		}
		case 4u: {
			let a = (bp << 8u) + at;
			w = (a >> 2u) & VMASK;
			sh = (a & 3u) * 8u;
			m = 0xffu;
		}
		case 5u: {
			let a = (bp << 9u) + at;
			w = (a >> 3u) & VMASK;
			sh = (a & 7u) * 4u;
			m = 15u;
		}
		case 9u: { // a Z format, or none
			let p = place(S(24u), bp, bw, c.z, r.z);
			w = p.w;
			sh = p.sh;
			m = p.m;
		}
		default: {
			w = ((bp << 6u) + at) & VMASK;
			switch (k) {
				case 0u: {}
				case 1u: {m = 0xffffffu;}
				case 6u: {sh = 24u;}
				case 7u: {
					sh = 24u;
					m = 15u;
				}
				default: {sh = 28u;}
			}
		}
	}
	var t = (tex_word(w) >> sh) & m;
	if (k == 0u) {return t;}
	if (k == 1u) {
		if (F_AEM() != 0u && t == 0u) {return t;}
		return t | (S(36u) << 24u);
	}
	if (k >= 4u) {
		t = arena[gClut + ((S(29u) * 16u + t) & 511u)];
		if (F_CPSM() == 0u) {return t;}
	}
	return expand16(t & 0xffffu);
}

// One axis's wrap at level n: wrap_axis.
fn wrap(i: i32, mode: u32, size: u32, lo: u32, hi: u32, n: u32) -> u32 {
	switch (mode) {
		case 0u: {return u32(i) & (max(size >> n, 1u) - 1u);}
		case 1u: {return u32(clamp(i, 0, i32(max(size >> n, 1u)) - 1));}
		case 2u: {return u32(min(max(i, i32(lo >> n)), i32(hi >> n)));}
		default: {return (u32(i) & lo) | hi;}
	}
}

fn wrap_x(i: i32, n: u32) -> u32 {return wrap(i, F_WMS(), S(25u), S(32u), S(33u), n);}
fn wrap_y(i: i32, n: u32) -> u32 {return wrap(i, F_WMT(), S(26u), S(34u), S(35u), n);}

const UV_EPS = 0.001953125;

// The texel colour at texel coordinates (u, v), q the pixel's Q (1 for UV):
// tex_lod, sample, sample_min and sample_level.
fn sample(tu: f32, tv: f32, q: f32) -> vec4<i32> {
	var n = 0u;
	var f = 0; // the next level's share, in 1/256ths
	var bil = F_BILINEAR() != 0u;
	if (F_FLAT() == 0u) {
		var lod = bitcast<i32>(S(41u)) << 19u;
		if (F_LCM() == 0u) {
			lod += clamp((127 << 23u) - i32(bitcast<u32>(q) & 0x7fffffffu), -(16 << 23u), 16 << 23u) << S(40u);
		}
		let mmin = F_MMIN();
		let mxl = S(38u);
		if (lod > 0) {
			bil = mmin == 1u || mmin >= 4u;
			if (mmin == 2u || mmin == 4u) {
				n = min(u32((lod + (1 << 22u)) >> 23u), mxl);
			} else if (mmin == 3u || mmin == 5u) {
				n = min(u32(lod >> 23u), mxl);
				if (n < mxl) {f = (lod >> 15u) & 255;}
			}
		}
	}
	var out: vec4<i32>;
	for (var l = 0u; l < 2u; l++) {
		var u = tu;
		var v = tv;
		if (F_FLAT() == 0u) { // by 2^-n: exact
			let s = bitcast<f32>((127u - n) << 23u);
			u *= s;
			v *= s;
		}
		if (bil) {
			u = fa(fa(u, -0.5), UV_EPS);
			v = fa(fa(v, -0.5), UV_EPS);
		}
		let fu = floor(u);
		let fv = floor(v);
		let iu = to_i32(fu);
		let iv = to_i32(fv);
		var c: vec4<i32>;
		let bp = S(42u + n);
		let bw = S(49u + n);
		// Columns and rows as (c.xy, x): the first, then the filter's second.
		var c0: vec3<u32>;
		var c1: vec3<u32>;
		var r0: vec3<u32>;
		var r1: vec3<u32>;
		for (var k = 0; k < 2; k++) {
			c0 = c1;
			r0 = r1;
			let x = wrap_x(iu + k, n);
			let y = wrap_y(iv + k, n);
			c1 = vec3<u32>(tex_col(x), x);
			r1 = vec3<u32>(tex_row(y, bw), y);
			if (!bil) {break;}
		}
		if (bil) {
			let au = i32(fa(u, -fu) * 256.0);
			let av = i32(fa(v, -fv) * 256.0);
			var left: vec4<i32>;
			var top: vec4<i32>;
			for (var k = 0u; k < 4u; k++) {
				c = unpack8(texel(bp, select(c0, c1, (k & 1u) != 0u), select(r0, r1, k > 1u), bw));
				if ((k & 1u) == 0u) {
					left = c;
				} else {
					c = lerp8(left, c, au);
					if (k == 1u) {
						top = c;
					} else {
						c = lerp8(top, c, av);
					}
				}
			}
		} else {
			c = unpack8(texel(bp, c1, r1, bw));
		}
		if (F_FLAT() != 0u) {return c;}
		if (l == 1u) {return lerp8(out, c, f);}
		if (f == 0) {return c;}
		out = c;
		n += 1u;
	}
	return out;
}

// ------------------------------------------------------------------ pixel

// The pixel drawn: its frame and Z bits, as read_raw gives them, and
// whether they were written.
var<private> fraw: u32;
var<private> zraw: u32;
var<private> fdirty: bool;
var<private> zdirty: bool;

// Whether the pixel passes DATE and whether it passes the depth test, both
// ahead of the rest: a pixel failing either stores nothing whatever its
// alpha test says.
fn date_test() -> bool {
	if (F_DATE() == 0u) {return true;}
	let on = (fraw & select(0x8000u, 0x80000000u, F_FB32() != 0u)) != 0u;
	return on == (F_DATM() != 0u);
}

fn z_test(z: u32) -> bool {
	switch (F_ZTST()) {
		case 1u: {return z >= zraw;}
		case 2u: {return z > zraw;}
		default: {return true;}
	}
}

fn blend_sel(n: u32, s: vec3<i32>, d: vec3<i32>) -> vec3<i32> {
	switch (n) {
		case 0u: {return s;}
		case 1u: {return d;}
		default: {return vec3<i32>(0);}
	}
}

// The rest of `pixel`: s the fragment's colour, t its texel, fog its fog.
fn px_shade(z: u32, s: vec4<i32>, t: vec4<i32>, fog: i32) {
	var c = s.rgb;
	var a = s.a;
	if (F_TME() != 0u) {
		let tcc = F_TCC() != 0u;
		switch (F_TFX()) {
			case 0u: {
				c = min((t.rgb * c) >> vec3<u32>(7u), vec3<i32>(255));
				if (tcc) {a = min((t.a * a) >> 7u, 255);}
			}
			case 1u: {
				c = t.rgb;
				if (tcc) {a = t.a;}
			}
			default: {
				c = min(((t.rgb * c) >> vec3<u32>(7u)) + a, vec3<i32>(255));
				if (tcc) {a = select(t.a, min(t.a + a, 255), F_TFX() == 2u);}
			}
		}
	}
	if (F_FGE() != 0u) {
		c = (fog * c + (255 - fog) * unpack8(S(22u)).rgb) >> vec3<u32>(8u);
	}

	var write_fb = true;
	var write_z = F_ZWR() != 0u;
	var write_alpha = true;
	if (F_ATE() != 0u) {
		let ref_a = i32(S(13u));
		var ok: bool;
		switch (F_ATST()) {
			case 0u: {ok = false;}
			case 1u: {ok = true;}
			case 2u: {ok = a < ref_a;}
			case 3u: {ok = a <= ref_a;}
			case 4u: {ok = a == ref_a;}
			case 5u: {ok = a >= ref_a;}
			case 6u: {ok = a > ref_a;}
			default: {ok = a != ref_a;}
		}
		if (!ok) {
			switch (F_AFAIL()) {
				case 0u: {return;}
				case 1u: {write_z = false;}
				case 2u: {write_fb = false;}
				default: {
					write_z = false;
					write_alpha = false;
				}
			}
		}
	}
	if (write_z) {
		zraw = z;
		zdirty = true;
	}
	if (!write_fb) {return;}

	let fb32 = F_FB32() != 0u;
	var dst: vec4<i32>;
	if (fb32) {
		dst = unpack8(fraw);
		if (F_FB24() != 0u) {dst.a = 0x80;}
	} else {
		dst = vec4<i32>(vec4<u32>(fraw << 3u, fraw >> 2u, fraw >> 7u, fraw >> 8u) & vec4<u32>(0xf8u, 0xf8u, 0xf8u, 0x80u));
	}
	if (F_ABE() != 0u && !(F_PABE() != 0u && a < 0x80)) {
		let ca = blend_sel(F_BA(), c, dst.rgb);
		let cb = blend_sel(F_BB(), c, dst.rgb);
		let cd = blend_sel(F_BD(), c, dst.rgb);
		var k: i32;
		switch (F_BC()) {
			case 0u: {k = a;}
			case 1u: {k = dst.a;}
			default: {k = i32(S(20u));}
		}
		c = (((ca - cb) * k) >> vec3<u32>(7u)) + cd;
	}
	if (F_CLAMP() != 0u) {
		c = clamp(c, vec3<i32>(0), vec3<i32>(255));
	} else {
		c = c & vec3<i32>(255);
	}
	if (F_FBA() != 0u) {a |= 0x80;}
	if (!write_alpha) {a = dst.a;}
	let o = vec3<u32>(c);
	var v: u32;
	if (fb32) {
		v = o.r | (o.g << 8u) | (o.b << 16u) | (u32(a & 255) << 24u);
	} else {
		v = (o.r >> 3u) | ((o.g >> 3u) << 5u) | ((o.b >> 3u) << 10u) | (u32(a & 0x80) << 8u);
	}
	if (F_FMSK() != 0u) {
		let m = S(5u);
		v = (v & ~m) | (fraw & m);
	}
	if (F_FB24() != 0u) {v &= 0xffffffu;}
	fraw = v;
	fdirty = true;
}

// ------------------------------------------------------------- primitives

// A primitive's words (web/gs-gpu.js writes them), four at a time: 0 kind
// and flags, 1 the state's offset, 2 and 3 its box of pixels inclusive,
// x | y << 16, 4 the CLUT's offset, then by kind.
const P_TRI = 1u;
const P_SPRITE = 2u;
const P_FLAT = 4u; // a triangle's word 23 is every pixel's colour
const P_Z0 = 8u; // depth is 0, or nothing reads it
const P_LATE = 16u; // whether it draws a pixel is known without its colour or the frame's
const P_COVER = 32u; // P_LATE, and it leaves nothing of the frame's pixel
const P_ZEXACT = 64u; // words 40..46 do not hold its depth

// A triangle of a batch is numbered from TRI_BASE, and gs-gpu-setup.wgsl has
// made its words; one drawn out of its batch has them in the arena.
const TRI_BASE = 0x80000u;
@group(0) @binding(6) var<storage, read> made: array<vec4<u32>>;

fn tri_rec(p: u32, i: u32) -> vec4<u32> {
	if (ONE) {return rec[p + i];}
	return made[(p - TRI_BASE) * 12u + i];
}

fn is_tri(p: u32, head: u32) -> bool {
	if (ONE) {return (head & 3u) == P_TRI;}
	return HAS_TRI && p >= TRI_BASE;
}

fn prim_head(p: u32) -> vec4<u32> {
	if (is_tri(p, 0u)) {return tri_rec(p, 0u);}
	return rec[p];
}

// The cells of a bin, each way, and an entry's flag that all of its cell is
// inside the primitive: gs-gpu-bin.wgsl.
const CELLS = 32u / CELL;
const FULL = 0x80000000u;

var<private> cover_z: u32; // depth where covers() is true

// Edge values of the triangle at pixel (x, y): a, b, c its words 4..15.
fn edges(b: vec4<u32>, c: vec4<u32>, x: u32, y: u32) -> vec3<i32> {
	return vec3<i32>(bitcast<i32>(b.x), bitcast<i32>(b.z), bitcast<i32>(c.x)) * i32(y) -
		vec3<i32>(bitcast<i32>(b.y), bitcast<i32>(b.w), bitcast<i32>(c.y)) * i32(x);
}

// Whether the primitive at rec[p] draws pixel (x, y) of its box before any
// test, and its depth there, in cover_z. inside: it is known to.
fn covers(p: u32, head: u32, x: u32, y: u32, inside: bool) -> bool {
	if (F_SCAN() >= 2u && (y & 1u) == F_SCAN() - 2u) {return false;}
	if (!is_tri(p, head)) {
		cover_z = min(rec[p + 1u].y, z_most());
		return true;
	}
	if (!inside) {
		let e = edges(tri_rec(p, 2u), tri_rec(p, 3u), x, y);
		if (any(e < bitcast<vec3<i32>>(tri_rec(p, 1u).yzw))) {return false;}
	}
	cover_z = 0u;
	if ((head & P_Z0) != 0u) {return true;}
	if ((head & P_ZEXACT) == 0u) {
		// The plane through the corners' depths in 1/2^24ths, 64 bits wide,
		// from the pixel in word 39. It is off by less than word 46; when that
		// may matter, depth is worked out as the software GS does.
		let m = tri_rec(p, 10u);
		let n = tri_rec(p, 11u);
		let org = tri_rec(p, 9u).w;
		let dx = x - (org & 0xffffu);
		let dy = y - (org >> 16u);
		let xl = (m.z & 0xffffu) * dx;
		let xm = (m.z >> 16u) * dx + (xl >> 16u);
		let yl = (n.x & 0xffffu) * dy;
		let ym = (n.x >> 16u) * dy + (yl >> 16u);
		let l1 = m.x + ((xm << 16u) | (xl & 0xffffu));
		let h1 = m.y + m.w * dx + (xm >> 16u) + u32(l1 < m.x);
		let l = l1 + ((ym << 16u) | (yl & 0xffffu));
		let h = h1 + n.y * dy + (ym >> 16u) + u32(l < l1);
		let part = l & 0xffffffu;
		if (part >= n.z && part + n.z <= 0x1000000u) {
			cover_z = min((h << 8u) | (l >> 24u), z_most());
			return true;
		}
	}
	let c = tri_rec(p, 3u);
	let d = tri_rec(p, 4u);
	let g = tri_rec(p, 5u);
	let e = edges(tri_rec(p, 2u), c, x, y);
	let inv = D53(d.y, d.z, bitcast<i32>(d.w));
	let k = vec3<u32>(c.zw, d.x);
	var zd = D53(0u, 0u, 0);
	for (var i = 0u; i < 3u; i++) {zd = d_add(zd, d_mul(g[i], weight(p, e[i], k[i], i, inv)));}
	cover_z = min(d_u32(zd), z_most());
	return true;
}

// The largest depth of the format.
fn z_most() -> u32 {
	switch (F_ZPSM()) {
		case 1u: {return 0xffffffu;}
		case 2u, 3u: {return 0xffffu;}
		default: {return 0xffffffffu;}
	}
}

// Corner i's weight: e * 16 + k over the area, in f64.
fn weight(p: u32, e: i32, k: u32, i: u32, inv: D53) -> D53 {
	let w = (u32(e) << 4u) + k;
	if (BIGTRI) {return d_mul_big(u32(e >> 28u) + tri_rec(p, 9u)[i] + u32(w < k), w, inv);}
	return d_mul(w, inv);
}

// The colour the primitive at rec[p] gives pixel (x, y), which it covers at
// depth z, and what that does to the pixel.
fn shade(p: u32, head: u32, z: u32, x: u32, y: u32) {
	var s: vec4<i32>;
	var tc: vec4<f32>; // S, T, Q and fog
	if (is_tri(p, head)) {
		let gouraud = (head & P_FLAT) == 0u;
		let g = tri_rec(p, 5u);
		gClut = tri_rec(p, 1u).x;
		s = unpack8(g.w);
		if (gouraud || F_TME() != 0u || F_FGE() != 0u) {
			let b = tri_rec(p, 2u);
			let c = tri_rec(p, 3u);
			let d = tri_rec(p, 4u);
			let e = edges(b, c, x, y);
			let k = vec3<u32>(c.zw, d.x);
			let inv = D53(d.y, d.z, bitcast<i32>(d.w));
			let h = tri_rec(p, 6u);
			let j = tri_rec(p, 7u);
			let q = tri_rec(p, 8u);
			let col = vec3<u32>(g.w, h.x, h.y);
			let st = array<vec2<u32>, 3>(h.zw, j.xy, j.zw);
			var v = vec4<f32>(0.0);
			for (var i = 0u; i < 3u; i++) {
				var f: f32;
				if (BIGTRI) {
					f = d_f32(weight(p, e[i], k[i], i, inv));
				} else {
					f = d_mul_f32((u32(e[i]) << 4u) + k[i], inv);
				}
				if (gouraud) {v = fa4(v, fm4(vec4<f32>(unpack8(col[i])), f));}
				if (F_TME() != 0u || F_FGE() != 0u) {
					tc = fa4(tc, fm4(vec4<f32>(bitcast<vec2<f32>>(st[i]), bitcast<f32>(q[i]), f32((q.w >> (8u * i)) & 255u)), f));
				}
			}
			if (gouraud) {s = vec4<i32>(fa4(v, vec4<f32>(0.00390625)));} // col_int
		}
	} else {
		let a = rec[p + 1u];
		s = unpack8(a.z);
		gClut = a.x;
		if (F_TME() != 0u) {
			let b = rec[p + 2u];
			tc = vec4<f32>(bitcast<vec3<f32>>(b.xyz), 0.0);
			if ((head & 3u) == P_SPRITE) {
				// b: the box's left edge and width, top and height; c: its U or S
				// and V or T there, each with how much it grows.
				let at = vec2<f32>(fa(f32(x), -tc.x), fa(f32(y), -tc.z));
				let size = bitcast<vec2<f32>>(b.yw);
				let o = bitcast<vec4<f32>>(rec[p + 3u]);
				for (var i = 0u; i < 2u; i++) {tc[i] = fa(o[2u * i], fm(o[2u * i + 1u], fdiv(at[i], size[i])));}
				tc.z = bitcast<f32>(rec[p + 4u].x);
			}
		}
		tc.w = f32(a.w);
	}
	var t = vec4<i32>(0);
	if (F_TME() != 0u) { // tex_at
		if (F_FST() == 0u) {
			let q = select(tc.z, 1.0, tc.z == 0.0);
			for (var i = 0u; i < 2u; i++) {tc[i] = fdiv(tc[i], q) * f32(S(25u + i));}
		} else {
			tc.z = 1.0;
		}
		t = sample(tc.x, tc.y, tc.z);
	}
	px_shade(z, s, t, i32(tc.w));
}

// One primitive on one pixel of its box, start to end.
fn draw_prim(p: u32, head: u32, x: u32, y: u32) {
	if (covers(p, head, x, y, false) && z_test(cover_z) && date_test()) {shade(p, head, cover_z, x, y);}
}

fn set_state(s: u32) {
	if (s != gS) {
		gS = s;
		let f = rec[(s >> 2u) + 15u];
		gA = f.z;
		gB = f.w;
	}
}
