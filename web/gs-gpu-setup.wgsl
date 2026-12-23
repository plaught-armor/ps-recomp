// ------------------------------------------------------------------ setup

// Makes each triangle's words (gs-gpu-pixel.wgsl, covers and shade) from its
// three vertices as the stream has them, in integers: edges, the inverse of
// its area as the f64 the software GS divides to, and its depth as a plane.
// gs-gpu.js's record() makes the same words but the plane's.
//
// A head: flags, state, box from and to, CLUT, and the vertices' place in
// the arena, ten words each: x y z rgba s t q u v fog.
@group(0) @binding(7) var<storage, read> heads: array<vec4<u32>>;
@group(0) @binding(8) var<storage, read_write> make: array<vec4<u32>>;

const P_FLAT = 4u;
const P_Z0 = 8u;
const P_ZEXACT = 64u;
const P_SWAP = 128u; // clockwise: the second and third vertex change places
const P_USESZ = 256u;
const P_GOURAUD = 512u;
const P_ST = 1024u;
const P_UV = 2048u;
const P_FOG = 4096u;

// 64-bit two's complement, low word first.
fn neg64(a: vec2<u32>) -> vec2<u32> {return vec2<u32>(~a.x + 1u, ~a.y + u32(a.x == 0u));}

fn add64(a: vec2<u32>, b: vec2<u32>) -> vec2<u32> {
	let l = a.x + b.x;
	return vec2<u32>(l, a.y + b.y + u32(l < a.x));
}

fn mul64(a: i32, b: i32) -> vec2<u32> {
	let p = mul32(u32(abs(a)), u32(abs(b)));
	if ((a < 0) != (b < 0)) {return neg64(p);}
	return p;
}

// a * 16 for |a| < 2^59, and floor(a / 16)'s low word.
fn shl4(a: vec2<u32>) -> vec2<u32> {return vec2<u32>(a.x << 4u, (a.y << 4u) | (a.x >> 28u));}
fn div16(a: vec2<u32>) -> u32 {return (a.x >> 4u) | (a.y << 28u);}

// b, negative when `minus`, in 1/2^24ths, rounded towards 0; and its size
// there in 2^32nds, for the bound on what is lost.
struct Fixed {
	v: vec2<u32>,
	size: f32,
}

fn to_fixed(d: D53, minus: bool) -> Fixed {
	if (d.h == 0u) {return Fixed(vec2<u32>(0u), 0.0);}
	let s = d.e + 24;
	var v = vec2<u32>(0u);
	if (s >= 10) {return Fixed(v, 4294967296.0);} // 2^62 and up: no plane
	if (s > 0) {
		v = vec2<u32>(d.l << u32(s), (d.h << u32(s)) | (d.l >> (32u - u32(s))));
	} else if (s == 0) {
		v = vec2<u32>(d.l, d.h);
	} else if (s > -32) {
		v = vec2<u32>((d.l >> u32(-s)) | (d.h << (32u - u32(-s))), d.h >> u32(-s));
	} else if (s > -64) {
		v = vec2<u32>(d.h >> u32(-s - 32), 0u);
	}
	let size = f32(v.y) + 1.0;
	if (minus) {v = neg64(v);}
	return Fixed(v, size);
}

// z * w / area: w in 64 bits, less than 2^37 either way.
fn part(z: u32, less: bool, w: vec2<u32>, inv: D53) -> Fixed {
	let minus = (w.y >> 31u) != 0u;
	var a = w;
	if (minus) {a = neg64(w);}
	if (a.y >= 32u) {return Fixed(vec2<u32>(0u), 4294967296.0);}
	return to_fixed(d_mul(z, d_mul_big(a.y, a.x, inv)), minus != less);
}

fn edge_from(ex: i32, ey: i32, k: vec2<u32>) -> u32 {
	let own = select(1u, 0u, ey < 0 || (ey == 0 && ex > 0));
	return div16(add64(neg64(k), vec2<u32>(own + 15u, 0u)));
}

@compute @workgroup_size(64)
fn setup(@builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_index) li: u32) {
	let i = wid.x * 64u + li;
	if (i >= U.count) {return;}
	let h0 = heads[2u * i];
	let h1 = heads[2u * i + 1u];
	var head = h0.x;
	let to = (U.first + i) * 12u;
	let swap = (head & P_SWAP) != 0u;
	let va = h1.y;
	let vb = va + select(10u, 20u, swap);
	let vd = va + select(20u, 10u, swap);
	let a = bitcast<vec2<i32>>(vec2<u32>(arena[va], arena[va + 1u]));
	let b = bitcast<vec2<i32>>(vec2<u32>(arena[vb], arena[vb + 1u]));
	let d = bitcast<vec2<i32>>(vec2<u32>(arena[vd], arena[vd + 1u]));
	// The edges b to d, d to a and a to b: 16 (ex y - ey x) + k at a pixel.
	let e0 = d - b;
	let e1 = a - d;
	let e2 = b - a;
	let k0 = add64(mul64(e0.y, b.x), neg64(mul64(e0.x, b.y)));
	let k1 = add64(mul64(e1.y, d.x), neg64(mul64(e1.x, d.y)));
	let k2 = add64(mul64(e2.y, a.x), neg64(mul64(e2.x, a.y)));
	make[to + 1u] = vec4<u32>(h1.x, edge_from(e0.x, e0.y, k0), edge_from(e1.x, e1.y, k1), edge_from(e2.x, e2.y, k2));
	make[to + 2u] = bitcast<vec4<u32>>(vec4<i32>(e0, e1));
	make[to + 3u] = vec4<u32>(bitcast<vec2<u32>>(e2), k0.x, k1.x);

	// 1 / area as an f64: 53 bits of 2^(53 + m) / area by long division,
	// 2^m the power of 2 at or below it.
	let area = add64(add64(k0, k1), k2);
	let m = select(31u - countLeadingZeros(area.x), 63u - countLeadingZeros(area.y), area.y != 0u);
	var inv = D53(0x100000u, 0u, -i32(m) - 52);
	var r = vec2<u32>(select(1u << (m & 31u), 0u, m >= 32u), select(0u, 1u << (m & 31u), m >= 32u));
	if (any(r != area)) {
		var q = vec2<u32>(0u);
		for (var n = 0u; n < 54u; n++) {
			if (n == 53u) { // the bit below the last rounds it: no tie, area is no power of 2
				inv = D53(q.y, q.x, -i32(m) - 53);
			}
			r = vec2<u32>(r.x << 1u, (r.y << 1u) | (r.x >> 31u));
			let more = r.y > area.y || (r.y == area.y && r.x >= area.x);
			if (more) {r = vec2<u32>(r.x - area.x, r.y - area.y - u32(r.x < area.x));}
			q = vec2<u32>((q.x << 1u) | u32(more), (q.y << 1u) | (q.x >> 31u));
		}
		inv = d_round(inv.h, inv.l, inv.e, (q.x & 1u) != 0u);
	}
	make[to + 4u] = vec4<u32>(k2.x, inv.h, inv.l, bitcast<u32>(inv.e));

	let z = vec3<u32>(arena[va + 2u], arena[vb + 2u], arena[vd + 2u]);
	let c = vec3<u32>(arena[va + 3u], arena[vb + 3u], arena[vd + 3u]);
	let flat_ = (head & P_GOURAUD) == 0u || (c.x == c.y && c.y == c.z);
	if (flat_) {head |= P_FLAT;}
	make[to + 5u] = vec4<u32>(z, select(c.x, arena[va + 23u], flat_));
	let o = select(4u, 7u, (head & P_UV) != 0u);
	make[to + 6u] = vec4<u32>(c.y, c.z, arena[va + o], arena[va + o + 1u]);
	make[to + 7u] = vec4<u32>(arena[vb + o], arena[vb + o + 1u], arena[vd + o], arena[vd + o + 1u]);
	let fog = vec3<u32>(vec3<f32>(bitcast<f32>(arena[va + 9u]), bitcast<f32>(arena[vb + 9u]), bitcast<f32>(arena[vd + 9u])));
	make[to + 8u] = vec4<u32>(arena[va + 6u], arena[vb + 6u], arena[vd + 6u], fog.x | (fog.y << 8u) | (fog.z << 16u));

	let at = vec2<i32>(i32(h0.z & 0xffffu), i32(h0.z >> 16u));
	make[to + 9u] = vec4<u32>(k0.y, k1.y, k2.y, h0.z);
	if ((head & P_USESZ) == 0u || all(z == vec3<u32>(0u))) {
		head |= P_Z0;
	} else if (z.x == z.y && z.y == z.z) {
		head |= P_ZEXACT; // on whole numbers everywhere
	} else {
		// Depth is z.x plus the others' differences from it times their weights:
		// at the box's first pixel, and what those grow a pixel right and down.
		let less = z.yz < z.xx;
		let dz = select(z.yz - z.xx, z.xx - z.yz, less);
		let wb = add64(shl4(add64(mul64(e1.x, at.y), neg64(mul64(e1.y, at.x)))), k1);
		let wd = add64(shl4(add64(mul64(e2.x, at.y), neg64(mul64(e2.y, at.x)))), k2);
		let p = array<Fixed, 6>(
			part(dz.x, less.x, wb, inv), part(dz.y, less.y, wd, inv),
			part(dz.x, less.x, mul64(e1.y, -16), inv), part(dz.y, less.y, mul64(e2.y, -16), inv),
			part(dz.x, less.x, mul64(e1.x, 16), inv), part(dz.y, less.y, mul64(e2.x, 16), inv),
		);
		let far = vec2<f32>(f32(h0.w & 0xffffu), f32(h0.w >> 16u)) - vec2<f32>(at);
		// Each product is right to 2^-51 of itself, each of these to one unit,
		// and the software GS's own sum to 2^-50 of the depths.
		let size = p[0].size + p[1].size + far.x * (p[2].size + p[3].size) + far.y * (p[4].size + p[5].size);
		let off = size / 262144.0 + 2.0 * (far.x + far.y) + 208.0;
		if (off < 1048576.0 && all(vec3<f32>(max(p[0].size, p[1].size), max(p[2].size, p[3].size), max(p[4].size, p[5].size)) < vec3<f32>(1073741824.0))) {
			let z0 = add64(add64(p[0].v, p[1].v), vec2<u32>(z.x << 24u, z.x >> 8u));
			make[to + 10u] = vec4<u32>(z0, add64(p[2].v, p[3].v));
			make[to + 11u] = vec4<u32>(add64(p[4].v, p[5].v), u32(ceil(off)), 0u);
		} else {
			head |= P_ZEXACT;
		}
	}
	make[to] = vec4<u32>(head, h0.yzw);
}
