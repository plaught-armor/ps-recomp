// The GS's per-pixel pipeline for WebGPU, word for word the software GS
// (ps2/gs/draw.odin: draw_point, draw_tri, draw_sprite and pixel; mem.odin
// for the swizzles). web/gs-gpu.js puts a prelude before this file: the
// F_* procs, each a constant when every state of the pipeline's batch
// agrees on that field, else a field of gA or gB; and BIGTRI, SOFT.
//
// Exactness. Nothing here relies on what WGSL leaves open:
// - Edges are integers in 1/256 pixel^2 (i32 after a shift the host does).
// - The software GS's f64 weights and depth are done as 53-bit mantissas in
//   two u32 (D53), each operation rounded to nearest even as f64's is.
// - Its f32 products and sums are fm and fa: the hardware's, which rounds
//   to nearest even, each result passed through an xor with a uniform that
//   is 0, so a compiler that fuses or reorders cannot reach across them.
//   The host checks fm, fa and fdiv against f32 on the device at start
//   (probe) and sets SOFT when they differ: then they are integers too.
// - Its f32 quotients are fdiv: the hardware's estimate, corrected by its
//   integer remainder. WGSL leaves 2.5 ulp there.
// Not covered: denormal f32 (taken as 0), and texel coordinates of 2^31 and
// up (taken as x86 does, as INT_MIN).

struct Params {
	first: u32, // raster: the batch's tile records; serial: its prim list
	count: u32, // raster: tiles; serial: prims
	zero: u32, // always 0, which no compiler knows
	y0: u32, // serial: the rows drawn, inclusive
	y1: u32,
	a: u32,
	b: u32,
	c: u32,
	v: array<vec4<u32>, 4>,
}

@group(0) @binding(0) var<storage, read_write> vram: array<u32>;
@group(0) @binding(1) var<storage, read> arena: array<u32>;
@group(0) @binding(2) var<uniform> U: Params;
// The arena again, four words at a time: a load costs a phone's GPU the same
// for one word or four.
@group(0) @binding(5) var<storage, read> rec: array<vec4<u32>>;

const VMASK = 0xfffffu; // words of local memory, less one

// ------------------------------------------------------------- arithmetic

var<private> gA: u32; // the state's packed fields (F_*)
var<private> gB: u32;
var<private> gS: u32; // the state's words in the arena
var<private> gClut: u32;

fn S(i: u32) -> u32 {return arena[gS + i];}

// The two words of a * b, low first.
fn mul32(a: u32, b: u32) -> vec2<u32> {
	let a0 = a & 0xffffu;
	let a1 = a >> 16u;
	let b0 = b & 0xffffu;
	let b1 = b >> 16u;
	let p00 = a0 * b0;
	let p01 = a0 * b1;
	let p10 = a1 * b0;
	let mid = (p00 >> 16u) + (p01 & 0xffffu) + (p10 & 0xffffu);
	return vec2<u32>((p00 & 0xffffu) | (mid << 16u), a1 * b1 + (p01 >> 16u) + (p10 >> 16u) + (mid >> 16u));
}

// A positive f64: (h, l) * 2^e with h in [2^20, 2^21), or h = 0 for zero.
struct D53 {
	h: u32,
	l: u32,
	e: i32,
}

// (h, l) * 2^e rounded up by one unit when `up`.
fn d_round(h0: u32, l0: u32, e0: i32, up: bool) -> D53 {
	let l = l0 + u32(up);
	var h = h0 + u32(up && l == 0u);
	var e = e0;
	if (h == 0x200000u) {
		h = 0x100000u; // l is 0
		e += 1;
	}
	return D53(h, l, e);
}

// w * m as an f64 product.
fn d_mul(w: u32, m: D53) -> D53 {
	if (w == 0u || m.h == 0u) {return D53(0u, 0u, 0);}
	let sh = countLeadingZeros(w);
	let n = w << sh;
	let a = mul32(n, m.l);
	let b = mul32(n, m.h);
	let p1 = a.y + b.x;
	let p2 = b.y + u32(p1 < a.y);
	// The product's top bit is 83 or 84 of (p2, p1, a.x).
	let e = m.e - i32(sh);
	let top = p2 >= 0x100000u;
	let h = select((p2 << 1u) | (p1 >> 31u), p2, top);
	let l = select((p1 << 1u) | (a.x >> 31u), p1, top);
	let r = select(a.x << 1u, a.x, top);
	return d_round(h, l, e + select(31, 32, top), r > 0x80000000u || (r == 0x80000000u && (l & 1u) != 0u));
}

// d_mul of the 37-bit weight (wh, wl): a triangle of 2^32 units and up.
fn d_mul_big(wh: u32, wl: u32, m: D53) -> D53 {
	if (wh == 0u) {return d_mul(wl, m);}
	let a = mul32(wl, m.l);
	let b = mul32(wl, m.h);
	let c = mul32(wh, m.l);
	var p1 = a.y + b.x;
	var p2 = b.y + u32(p1 < a.y);
	let q1 = p1 + c.x;
	p2 += u32(q1 < p1) + c.y + wh * m.h;
	p1 = q1;
	let j = 11u - countLeadingZeros(p2); // p2's top bit is 20 + j
	if (j == 0u) {
		return d_round(p2, p1, m.e + 32, a.x > 0x80000000u || (a.x == 0x80000000u && (p1 & 1u) != 0u));
	}
	let l = (p1 >> j) | (p2 << (32u - j));
	let r = p1 & ((1u << j) - 1u);
	let half = 1u << (j - 1u);
	let up = r > half || (r == half && (a.x != 0u || (l & 1u) != 0u));
	return d_round(p2 >> j, l, m.e + 32 + i32(j), up);
}

// a + b as an f64 sum.
fn d_add(x: D53, y: D53) -> D53 {
	if (x.h == 0u) {return y;}
	if (y.h == 0u) {return x;}
	var a = x;
	var b = y;
	if (x.e < y.e) {
		a = y;
		b = x;
	}
	let d = u32(a.e - b.e);
	// Both with ten bits below the mantissa, the last of them sticky.
	let ah = (a.h << 10u) | (a.l >> 22u);
	let al = a.l << 10u;
	let bh = (b.h << 10u) | (b.l >> 22u);
	let bl = b.l << 10u;
	var ch = bh;
	var cl = bl;
	if (d >= 64u) {
		ch = 0u;
		cl = 1u;
	} else if (d >= 32u) {
		let s = d - 32u;
		var lost = bl;
		if (s > 0u) {lost |= bh << (32u - s);}
		ch = 0u;
		cl = (bh >> s) | u32(lost != 0u);
	} else if (d > 0u) {
		ch = bh >> d;
		cl = (bl >> d) | (bh << (32u - d)) | u32((bl << (32u - d)) != 0u);
	}
	let lo = al + cl;
	let hi = ah + ch + u32(lo < al);
	let k = 10u + (hi >> 31u);
	let r = lo & ((1u << k) - 1u);
	let half = 1u << (k - 1u);
	let l = (lo >> k) | (hi << (32u - k));
	return d_round(hi >> k, l, a.e - 10 + i32(k), r > half || (r == half && (l & 1u) != 0u));
}

// f32(d), rounded to nearest even.
fn d_f32(d: D53) -> f32 {
	if (d.h == 0u) {return 0.0;}
	let m = (d.h << 3u) | (d.l >> 29u);
	let r = d.l & 0x1fffffffu;
	let up = r > 0x10000000u || (r == 0x10000000u && (m & 1u) != 0u);
	return bitcast<f32>((u32(d.e + 179) << 23u) + (m & 0x7fffffu) + u32(up));
}

// u32(min(d, 4294967295)).
fn d_u32(d: D53) -> u32 {
	if (d.h == 0u || d.e < -52) {return 0u;}
	if (d.e > -21) {return 0xffffffffu;}
	let s = u32(-d.e);
	if (s >= 32u) {return d.h >> (s - 32u);}
	return (d.h << (32u - s)) | (d.l >> s);
}

// d_f32(d_mul(w, m)) in a third of the steps: 64 bits of the product, short
// by less than 2^18 of the last, settle how it rounds unless they lie that
// close to halfway (one in 2^19), when the long way does.
fn d_mul_f32(w: u32, m: D53) -> f32 {
	if (w == 0u) {return 0.0;}
	let sh = countLeadingZeros(w);
	let n = w << sh;
	let p = mul32(n, (m.h << 11u) | (m.l >> 21u));
	let lo = p.x + (n >> 16u) * ((m.l >> 5u) & 0xffffu);
	let hi = p.y + u32(lo < p.x);
	let top = hi >= 0x80000000u;
	let h = select((hi << 1u) | (lo >> 31u), hi, top);
	let l = select(lo << 1u, lo, top);
	let r = ((h & 255u) << 24u) | (l >> 8u);
	if (r - 0x7ffff000u < 0x2000u) {return d_f32(d_mul(w, m));}
	return bitcast<f32>((u32(m.e - i32(sh) + i32(top) + 209) << 23u) + (h >> 8u) + (r >> 31u));
}

const INF = 0x7f800000u;

// a * b of finite f32, in integers.
fn soft_mul(a: f32, b: f32) -> f32 {
	let x = bitcast<u32>(a);
	let y = bitcast<u32>(b);
	let sign = (x ^ y) & 0x80000000u;
	let ex = (x >> 23u) & 255u;
	let ey = (y >> 23u) & 255u;
	if (ex == 0u || ey == 0u) {return bitcast<f32>(sign);}
	let p = mul32(((x & 0x7fffffu) | 0x800000u) << 8u, (y & 0x7fffffu) | 0x800000u);
	// The product's top bit is 54 or 55: 22 or 23 of the high word.
	let top = p.y >= 0x800000u;
	let m = select((p.y << 1u) | (p.x >> 31u), p.y, top);
	let r = select(p.x << 1u, p.x, top);
	let e = i32(ex + ey) - 127 + i32(top);
	let v = (u32(e) << 23u) + (m & 0x7fffffu) + u32(r > 0x80000000u || (r == 0x80000000u && (m & 1u) != 0u));
	if (e <= 0) {return bitcast<f32>(sign);}
	if (e >= 255) {return bitcast<f32>(sign | INF);}
	return bitcast<f32>(sign | v);
}

// a + b of finite f32, in integers.
fn soft_add(a: f32, b: f32) -> f32 {
	var x = bitcast<u32>(a);
	var y = bitcast<u32>(b);
	if ((x & 0x7fffffffu) < (y & 0x7fffffffu)) {
		let t = x;
		x = y;
		y = t;
	}
	let ex = (x >> 23u) & 255u;
	let ey = (y >> 23u) & 255u;
	if (ey == 0u) {
		if (ex == 0u) {return bitcast<f32>(x & y & 0x80000000u);}
		return bitcast<f32>(x);
	}
	let mx = ((x & 0x7fffffu) | 0x800000u) << 6u;
	var my = ((y & 0x7fffffu) | 0x800000u) << 6u;
	let d = ex - ey;
	if (d >= 31u) {
		my = 1u;
	} else if (d > 0u) {
		my = (my >> d) | u32((my << (32u - d)) != 0u);
	}
	var m = mx + my;
	if (((x ^ y) & 0x80000000u) != 0u) {m = mx - my;}
	if (m == 0u) {return 0.0;}
	// The mantissa's top bit to 30.
	let lz = countLeadingZeros(m);
	let e = i32(ex) + 2 - i32(lz);
	m = m << (lz - 1u); // m < 2^31, so lz >= 1
	let r = m & 127u;
	let v = (u32(e) << 23u) + ((m >> 7u) & 0x7fffffu) + u32(r > 64u || (r == 64u && (m & 128u) != 0u));
	let sign = x & 0x80000000u;
	if (e <= 0) {return bitcast<f32>(sign);}
	if (e >= 255) {return bitcast<f32>(sign | INF);}
	return bitcast<f32>(sign | v);
}

fn fm(a: f32, b: f32) -> f32 {
	if (SOFT) {return soft_mul(a, b);}
	return bitcast<f32>(bitcast<u32>(a * b) ^ U.zero);
}

fn fa(a: f32, b: f32) -> f32 {
	if (SOFT) {return soft_add(a, b);}
	return bitcast<f32>(bitcast<u32>(a + b) ^ U.zero);
}

// fm and fa of four channels.
fn fm4(a: vec4<f32>, b: f32) -> vec4<f32> {
	if (SOFT) {
		var r: vec4<f32>;
		for (var k = 0u; k < 4u; k++) {r[k] = soft_mul(a[k], b);}
		return r;
	}
	return bitcast<vec4<f32>>(bitcast<vec4<u32>>(a * b) ^ vec4<u32>(U.zero));
}

fn fa4(a: vec4<f32>, b: vec4<f32>) -> vec4<f32> {
	if (SOFT) {
		var r: vec4<f32>;
		for (var k = 0u; k < 4u; k++) {r[k] = soft_add(a[k], b[k]);}
		return r;
	}
	return bitcast<vec4<f32>>(bitcast<vec4<u32>>(a + b) ^ vec4<u32>(U.zero));
}

// a / b, rounded to nearest even; b is not 0.
fn fdiv(a: f32, b: f32) -> f32 {
	let x = bitcast<u32>(a);
	let y = bitcast<u32>(b);
	let sign = (x ^ y) & 0x80000000u;
	let ex = (x >> 23u) & 255u;
	let ey = (y >> 23u) & 255u;
	if (ex == 0u) {return bitcast<f32>(sign);}
	if (ey == 0u) {return bitcast<f32>(sign | INF);}
	var n = (x & 0x7fffffu) | 0x800000u;
	let d = (y & 0x7fffffu) | 0x800000u;
	var e = i32(ex) - i32(ey) + 127;
	if (n < d) {
		n = n << 1u;
		e -= 1;
	}
	// q = floor(n * 2^24 / d) in [2^24, 2^25): an estimate, then its
	// remainder, whose low word is enough.
	let fd = f32(d);
	var q = u32(f32(n) / fd * 16777216.0);
	var r = i32((n << 24u) - q * d);
	let k = i32(floor(f32(r) / fd));
	q = u32(i32(q) + k);
	r -= k * i32(d);
	if (r < 0) {
		q -= 1u;
	} else if (r >= i32(d)) {
		q += 1u;
	}
	if (e <= 0) {return bitcast<f32>(sign);}
	if (e >= 255) {return bitcast<f32>(sign | INF);}
	// No tie: a quotient of 24-bit mantissas has no exact 25th bit.
	return bitcast<f32>(sign | ((u32(e) << 23u) + ((q + 1u) >> 1u) - 0x800000u));
}

// i32(f) of an integral f, as x86 converts it.
fn to_i32(f: f32) -> i32 {
	if ((bitcast<u32>(f) & 0x7fffffffu) >= 0x4f000000u) {return bitcast<i32>(0x80000000u);}
	return i32(f);
}

// a + (b - a) * w / 256 per channel, the quotient rounded toward 0.
fn lerp8(a: vec4<i32>, b: vec4<i32>, w: i32) -> vec4<i32> {
	let d = (b - a) * w;
	return a + ((d + ((d >> vec4<u32>(31u)) & vec4<i32>(255))) >> vec4<u32>(8u));
}

fn unpack8(c: u32) -> vec4<i32> {
	return vec4<i32>(vec4<u32>(c, c >> 8u, c >> 16u, c >> 24u) & vec4<u32>(255u));
}

// --------------------------------------------------------- local memory

// A pixel's block and its place in it: the swizzle tables of mem.odin as
// the bit permutations they are.

// Bit i of v, moved to bit j.
fn bit(v: u32, i: u32, j: u32) -> u32 {return ((v >> i) & 1u) << j;}

fn block32(x: u32, y: u32) -> u32 {
	return bit(x, 3u, 0u) | bit(y, 3u, 1u) | bit(x, 4u, 2u) | bit(y, 4u, 3u) | bit(x, 5u, 4u);
}

// Word index of a 32-bit pixel; zx is 24 for the Z formats.
fn addr32(zx: u32, bp: u32, bw: u32, x: u32, y: u32) -> u32 {
	let blk = bp + ((y >> 5u) * bw + (x >> 6u)) * 32u + (block32(x, y) ^ zx);
	return ((blk << 6u) + ((x & 1u) | ((y & 1u) << 1u) | ((x & 6u) << 1u) | ((y & 6u) << 3u))) & VMASK;
}

// Halfword index of a 16-bit pixel; alt is the 16S layout.
fn addr16(zx: u32, alt: bool, bp: u32, bw: u32, x: u32, y: u32) -> u32 {
	let b16 = bit(y, 3u, 0u) | bit(x, 4u, 1u) | bit(y, 4u, 2u) | bit(x, 5u, 3u) | bit(y, 5u, 4u);
	let b16s = bit(y, 3u, 0u) | bit(x, 4u, 1u) | bit(y, 5u, 2u) | bit(y, 4u, 3u) | bit(x, 5u, 4u);
	let blk = bp + ((y >> 6u) * bw + (x >> 6u)) * 32u + (select(b16, b16s, alt) ^ zx);
	let col = bit(x, 3u, 0u) | bit(x, 0u, 1u) | bit(y, 0u, 2u) | ((x & 6u) << 2u) | ((y & 6u) << 4u);
	return ((blk << 7u) + col) & 0x1fffffu;
}

// Byte index of an 8-bit pixel.
fn addr8(bp: u32, bw: u32, x: u32, y: u32) -> u32 {
	let b = bit(x, 4u, 0u) | bit(y, 4u, 1u) | bit(x, 5u, 2u) | bit(y, 5u, 3u) | bit(x, 6u, 4u);
	let blk = bp + ((y >> 6u) * (bw >> 1u) + (x >> 7u)) * 32u + b;
	let f = (x >> 2u) ^ (y >> 1u) ^ (y >> 2u);
	let col = bit(y, 1u, 0u) | bit(x, 3u, 1u) | bit(x, 0u, 2u) | bit(y, 0u, 3u) | bit(x, 1u, 4u) | bit(f, 0u, 5u) | ((y & 12u) << 4u);
	return ((blk << 8u) + col) & 0x3fffffu;
}

// Nibble index of a 4-bit pixel.
fn addr4(bp: u32, bw: u32, x: u32, y: u32) -> u32 {
	let b = bit(y, 4u, 0u) | bit(x, 5u, 1u) | bit(y, 5u, 2u) | bit(x, 6u, 3u) | bit(y, 6u, 4u);
	let blk = bp + ((y >> 7u) * (bw >> 1u) + (x >> 7u)) * 32u + b;
	let f = (x >> 2u) ^ (y >> 1u) ^ (y >> 2u);
	let col = bit(y, 1u, 0u) | bit(x, 3u, 1u) | bit(x, 4u, 2u) | bit(x, 0u, 3u) | bit(y, 0u, 4u) | bit(x, 1u, 5u) | bit(f, 0u, 6u) | ((y & 12u) << 5u);
	return ((blk << 9u) + col) & 0x7fffffu;
}

fn is_z(psm: u32) -> u32 {return select(0u, 24u, (psm & 0x30u) == 0x30u);}

// Where a pixel of any format lies: its word, and its bits there as a shift
// and a mask; an unknown format has mask 0.
struct Place {
	w: u32,
	sh: u32,
	m: u32,
}

fn place(psm: u32, bp: u32, bw: u32, x: u32, y: u32) -> Place {
	switch (psm) {
		case 0x00u, 0x30u: {return Place(addr32(is_z(psm), bp, bw, x, y), 0u, 0xffffffffu);}
		case 0x01u, 0x31u: {return Place(addr32(is_z(psm), bp, bw, x, y), 0u, 0xffffffu);}
		case 0x02u, 0x0au, 0x32u, 0x3au: {
			let a = addr16(is_z(psm), (psm & 8u) != 0u, bp, bw, x, y);
			return Place(a >> 1u, (a & 1u) * 16u, 0xffffu);
		}
		case 0x13u: {
			let a = addr8(bp, bw, x, y);
			return Place(a >> 2u, (a & 3u) * 8u, 0xffu);
		}
		case 0x14u: {
			let a = addr4(bp, bw, x, y);
			return Place(a >> 3u, (a & 7u) * 4u, 0xfu);
		}
		case 0x1bu: {return Place(addr32(0u, bp, bw, x, y), 24u, 0xffu);}
		case 0x24u: {return Place(addr32(0u, bp, bw, x, y), 24u, 0xfu);}
		case 0x2cu: {return Place(addr32(0u, bp, bw, x, y), 28u, 0xfu);}
		default: {return Place(0u, 0u, 0u);}
	}
}

fn read_raw(psm: u32, bp: u32, bw: u32, x: u32, y: u32) -> u32 {
	let p = place(psm, bp, bw, x, y);
	return (vram[p.w] >> p.sh) & p.m;
}
