#version 460
// The GS per-pixel pipeline of ../draw.odin `pixel`, run on local memory
// in the fragment's layer: texture mapping, fog, alpha test, destination
// alpha test, depth test, blending and masked frame/depth writes. Pixel
// interlock orders the read-modify-write of each pixel by primitive.
// UNORDERED builds it without the interlock, for add runs (../gpu.odin
// hw_draw), whose frame writes commute and are swapped in atomically.
#extension GL_ARB_fragment_shader_interlock : require
#ifndef LANE_LOCAL_STATE
#extension GL_KHR_shader_subgroup_ballot : require
#endif
#include "common.glsl"
#include "draw.glsl"

#ifndef UNORDERED
layout(pixel_interlock_ordered) in;
#endif
#define SWAP_TRIES (1u << 20)

// Local memory again, without `coherent`, for the reads ahead of the
// interlock that need no coherent load: ZPRE's depth read and the in-place
// texel reads. A coherent load skips the compute unit's first cache; these
// hit it. Every word they read was last written before the barrier ahead of
// the pass (hw_state reads in place only pages no write in the pass
// touches), or is ZPRE's depth, which may be stale only on the safe side.
// Reads inside the interlock stay on Words.
layout(buffer_reference, std430, buffer_reference_align = 4) readonly buffer VramPlain {
	uint w[];
};
#ifdef VRAM_DESCRIPTOR
layout(set = 0, binding = 0, std430) readonly buffer VramPlainWords {
	uint vram_p[];
};
#endif
VramPlain VP;

uint word_plain(uint i) {
#ifdef VRAM_DESCRIPTOR
	return vram_p[LB + i];
#else
	return VP.w[LB + i];
#endif
}

uint load_plain(Pixel p) { return (word_plain(p.i) >> p.sh) & p.m; }

layout(location = 0) noperspective in vec4 i_col;
layout(location = 1) noperspective in vec3 i_stq;
layout(location = 2) noperspective in float i_fog;
layout(location = 3) noperspective in float i_z;
layout(location = 4) flat in uint i_zi;
layout(location = 5) flat in uint i_state;
layout(location = 6) flat in vec4 i_st_range; // see prim.vert

State S;
uint TBP, TBW; // the mipmap level being sampled
uint DEC, DW;  // its decoded rows in pc.dec and their width, DEC 0 for none
uint PK;       // k of a pack replacement, 2^k texels a texel side; 0 for none

// A texture pack is loaded (hw_prim_create): with none, PK stays 0 and the
// pack math folds away, so a run without a pack pays nothing for it.
layout(constant_id = 0) const bool PACK = false;

// A texel coordinate i, of a pack replacement's 2^PK times as many texels
// a side: size, lo and hi are the texture's own, each texel of the texture
// standing for 2^PK of i.
uint wrap_coord(int i, uint mode, uint size, uint lo, uint hi) {
	uint sub = (1u << PK) - 1u;
	switch (mode) {
	case 0u: return uint(i) & ((size << PK) - 1u);
	case 1u: return uint(clamp(i, 0, int(size << PK) - 1));
	case 2u: return uint(clamp(i, int(lo << PK), int((hi << PK) | sub)));
	}
	// region repeat: MINU is the mask, MAXU the fix
	return ((uint(i) >> PK & lo) | hi) << PK | (uint(i) & sub);
}

uint expand16(uint c) { return texel16(c, S.ta, (S.flags & F_AEM) != 0u); }

// The texel of a raw value of the texture's format (pixel()'s shift and
// mask applied) as RGBA8888 (R in the low byte): direct, or through the CLUT.
uint texel_of(uint raw) {
	switch (S.tpsm) {
	case PSMCT32: case PSMCT24: case PSMCT16: case PSMCT16S:
		return texel_direct(S.tpsm, raw, S.ta, (S.flags & F_AEM) != 0u);
	}
	uint e = pc.cluts.w[S.clut + ((S.csa * 16u + raw) & 511u)];
	if (S.cpsm == PSMCT32) return e;
	return expand16(e & 0xffffu);
}

// Texel as RGBA8888 (R in the low byte).
uint fetch(uint x, uint y) {
	if (DEC != 0u) return PACK && (S.flags & F_PACK) != 0u ? pc.pack.w[DEC + y * DW + x] : pc.dec.w[DEC + y * DW + x];
	Pixel p = pixel(S.tpsm, TBP, TBW, x, y);
	return texel_of((S.flags & F_SNAP) != 0u ? (pc.snap.w[LB + p.i] >> p.sh) & p.m : load_plain(p));
}

// pixel() of the four texels of a bilinear footprint under one format branch,
// so their swizzle-table loads share a block and overlap.
void pixel4(uint psm, uint bp, uint bw, uvec4 x, uvec4 y, out uvec4 i, out uvec4 sh, out uint m) {
	i = uvec4(0u);
	sh = uvec4(0u);
	m = 0u;
	switch (psm) {
	case PSMCT32: case PSMZ32: case PSMCT24: case PSMZ24:
		for (int k = 0; k < 4; k++) i[k] = addr32(psm, bp, bw, x[k], y[k]);
		m = (psm == PSMCT24 || psm == PSMZ24) ? 0xffffffu : 0xffffffffu;
		return;
	case PSMCT16: case PSMCT16S: case PSMZ16: case PSMZ16S:
		for (int k = 0; k < 4; k++) {
			uint a = addr16(psm, bp, bw, x[k], y[k]);
			i[k] = a >> 1;
			sh[k] = (a & 1u) * 16u;
		}
		m = 0xffffu;
		return;
	case PSMT8:
		for (int k = 0; k < 4; k++) {
			uint a = addr8(bp, bw, x[k], y[k]);
			i[k] = a >> 2;
			sh[k] = (a & 3u) * 8u;
		}
		m = 0xffu;
		return;
	case PSMT4:
		for (int k = 0; k < 4; k++) {
			uint n = addr4(bp, bw, x[k], y[k]);
			i[k] = n >> 3;
			sh[k] = (n & 7u) * 4u;
		}
		m = 15u;
		return;
	case PSMT8H: case PSMT4HL: case PSMT4HH:
		for (int k = 0; k < 4; k++) i[k] = addr32(PSMCT32, bp, bw, x[k], y[k]);
		sh = uvec4(psm == PSMT4HH ? 28u : 24u);
		m = psm == PSMT8H ? 0xffu : 15u;
		return;
	}
}

// texel_of of four raw values under one format branch: the four CLUT reads
// issue together.
uvec4 texel4(uvec4 raw) {
	switch (S.tpsm) {
	case PSMCT32: case PSMCT24: case PSMCT16: case PSMCT16S: {
		bool aem = (S.flags & F_AEM) != 0u;
		return uvec4(texel_direct(S.tpsm, raw.x, S.ta, aem), texel_direct(S.tpsm, raw.y, S.ta, aem),
			texel_direct(S.tpsm, raw.z, S.ta, aem), texel_direct(S.tpsm, raw.w, S.ta, aem));
	}
	}
	uvec4 o = (S.csa * 16u + raw) & 511u;
	uvec4 e = uvec4(pc.cluts.w[S.clut + o.x], pc.cluts.w[S.clut + o.y], pc.cluts.w[S.clut + o.z], pc.cluts.w[S.clut + o.w]);
	if (S.cpsm == PSMCT32) return e;
	return uvec4(expand16(e.x & 0xffffu), expand16(e.y & 0xffffu), expand16(e.z & 0xffffu), expand16(e.w & 0xffffu));
}

// The four texels of a bilinear footprint, (x0,y0) (x1,y0) (x0,y1) (x1,y1):
// four addresses, then four raw reads, then four texel_of, so the reads of
// the four overlap instead of each waiting on the one before.
uvec4 fetch4(uint x0, uint x1, uint y0, uint y1) {
	if (DEC != 0u) return uvec4(fetch(x0, y0), fetch(x1, y0), fetch(x0, y1), fetch(x1, y1));
	uvec4 i, sh;
	uint m;
	pixel4(S.tpsm, TBP, TBW, uvec4(x0, x1, x0, x1), uvec4(y0, y0, y1, y1), i, sh, m);
	uvec4 wd;
	if ((S.flags & F_SNAP) != 0u) {
		wd = uvec4(pc.snap.w[LB + i.x], pc.snap.w[LB + i.y], pc.snap.w[LB + i.z], pc.snap.w[LB + i.w]);
	} else {
		wd = uvec4(word_plain(i.x), word_plain(i.y), word_plain(i.z), word_plain(i.w));
	}
	return texel4((wd >> sh) & m);
}

ivec4 unpack(uint c) {
	return ivec4(int(c & 0xffu), int((c >> 8) & 0xffu), int((c >> 16) & 0xffu), int(c >> 24));
}

// A sample of level n at level-0 texel coordinates, nearest or bilinear.
ivec4 sample_level(uint n, float u, float v, bool bilinear) {
	TBP = S.tbp;
	TBW = S.tbw;
	if (n > 0u) {
		TBP = S.mtb[n - 1u] & 0xffffu;
		TBW = S.mtb[n - 1u] >> 16;
	}
	u /= float(1u << n);
	v /= float(1u << n);
	uint w = max(S.tw >> n, 1u), h = max(S.th >> n, 1u);
	DEC = S.dec;
	PK = PACK ? (S.flags >> PK_SHIFT) & 3u : 0u;
	DW = w << PK;
	if (DEC != 0u) {
		DEC += (LB / VRAM_WORDS) * S.dec_ls;
		for (uint k = 0u; k < n; k++) DEC += (max(S.tw >> k, 1u) << PK) * (max(S.th >> k, 1u) << PK);
	}
	u *= float(1u << PK);
	v *= float(1u << PK);
	uint wms = S.wrap & 3u, wmt = (S.wrap >> 2) & 3u;
	uint minu = S.umm & 0xffffu, maxu = S.umm >> 16;
	uint minv = S.vmm & 0xffffu, maxv = S.vmm >> 16;
	if (wms == 2u) { minu >>= n; maxu >>= n; }
	if (wmt == 2u) { minv >>= n; maxv >>= n; }
	if (!bilinear) {
		uint x = wrap_coord(int(floor(u)), wms, w, minu, maxu);
		uint y = wrap_coord(int(floor(v)), wmt, h, minv, maxv);
		return unpack(fetch(x, y));
	}
	// Float barycentrics land a hair under exact texel positions (one
	// triangle of a sprite's pair); the GS steps UV in fixed point. Rounding
	// the 1/256 weight, not truncating, keeps exact positions where they are.
	u -= 0.5 - 1.0 / 512.0;
	v -= 0.5 - 1.0 / 512.0;
	float fu = floor(u), fv = floor(v);
	int iu = int(fu), iv = int(fv);
	int au = int((u - fu) * 256.0), av = int((v - fv) * 256.0);
	uint x0 = wrap_coord(iu, wms, w, minu, maxu);
	uint x1 = wrap_coord(iu + 1, wms, w, minu, maxu);
	uint y0 = wrap_coord(iv, wmt, h, minv, maxv);
	uint y1 = wrap_coord(iv + 1, wmt, h, minv, maxv);
	uvec4 t = fetch4(x0, x1, y0, y1);
	ivec4 c00 = unpack(t.x), c10 = unpack(t.y);
	ivec4 c01 = unpack(t.z), c11 = unpack(t.w);
	ivec4 top = c00 + ((c10 - c00) * au) / 256;
	ivec4 bot = c01 + ((c11 - c01) * au) / 256;
	return top + ((bot - top) * av) / 256;
}

// LOD = log2(1/|Q|) * 2^L + K in 1/2^23ths, as ../draw.odin `tex_lod`.
int tex_lod(float q) {
	int x = 0;
	if ((S.mip & 1u) == 0u) {
		x = clamp((127 << 23) - int(floatBitsToUint(abs(q))), -16 << 23, 16 << 23) << ((S.mip >> 7) & 3u);
	}
	return x + ((int(S.mip) >> 16) << 20 >> 20 << 19);
}

// As ../draw.odin `sample`.
ivec4 sample_tex(float u, float v, int lod) {
	if (lod <= 0) return sample_level(0u, u, v, (S.flags & F_BILINEAR) != 0u);
	uint mxl = (S.mip >> 1) & 7u, mmin = (S.mip >> 4) & 7u;
	bool bil = mmin == 1u || mmin >= 4u;
	if (mmin == 2u || mmin == 4u) {
		return sample_level(min(uint((lod + (1 << 22)) >> 23), mxl), u, v, bil);
	}
	if (mmin == 3u || mmin == 5u) {
		uint n = min(uint(lod >> 23), mxl);
		ivec4 c = sample_level(n, u, v, bil);
		if (n == mxl) return c;
		int f = (lod >> 15) & 0xff;
		return c + ((sample_level(n + 1u, u, v, bil) - c) * f) / 256;
	}
	return sample_level(0u, u, v, bil);
}

ivec3 blend_sel(uint n, ivec4 s, ivec4 d) {
	if (n == 0u) return s.rgb;
	if (n == 1u) return d.rgb;
	return ivec3(0);
}

// The frame bits a live fragment of colour src leaves in a pixel holding
// dst_raw (as load reads it): blend, COLCLAMP, FBA and FBMSK, as
// ../draw.odin `pixel`.
uint frame_bits(ivec4 src, uint dst_raw, uint fl, bool fb32, uint fpsm, uint blend, uint fix, uint fbmsk, bool write_alpha) {
	ivec4 dst;
	if (fb32) {
		dst = unpack(dst_raw);
		if (fpsm == PSMCT24 || fpsm == PSMZ24) dst.a = 0x80;
	} else {
		dst = ivec4(int(dst_raw & 0x1fu) << 3, int((dst_raw >> 5) & 0x1fu) << 3,
			int((dst_raw >> 10) & 0x1fu) << 3, (dst_raw & 0x8000u) != 0u ? 0x80 : 0);
	}
	if ((fl & F_ABE) != 0u && !((fl & F_PABE) != 0u && src.a < 0x80)) {
		uint bl = blend;
		ivec3 ca = blend_sel(bl & 3u, src, dst);
		ivec3 cb = blend_sel((bl >> 2) & 3u, src, dst);
		ivec3 cd = blend_sel((bl >> 6) & 3u, src, dst);
		uint cs = (bl >> 4) & 3u;
		int alpha = cs == 0u ? src.a : cs == 1u ? dst.a : int(fix);
		src.rgb = (((ca - cb) * alpha) >> 7) + cd;
	}
	src.rgb = (fl & F_COLCLAMP) != 0u ? clamp(src.rgb, 0, 255) : (src.rgb & 0xff);
	if ((fl & F_FBA) != 0u) src.a |= 0x80;
	if (!write_alpha) src.a = dst.a;

	uint o, msk = fbmsk;
	if (fb32) {
		o = uint(src.r) | uint(src.g) << 8 | uint(src.b) << 16 | uint(src.a & 0xff) << 24;
	} else {
		o = uint(src.r >> 3) | uint(src.g >> 3) << 5 | uint(src.b >> 3) << 10 | ((src.a & 0x80) != 0 ? 0x8000u : 0u);
		dst_raw &= 0xffffu;
		msk = (msk >> 3) & 0x1fu | (msk >> 6) & 0x3e0u | (msk >> 9) & 0x7c00u | (msk >> 16) & 0x8000u;
	}
	return (o & ~msk) | (dst_raw & msk);
}

// The texture function on texel t when tex, then fog and the alpha test,
// on the pixel's colour src, as ../draw.odin `pixel`.
void shade(ivec4 t, bool tex, uint fl, inout ivec4 src, inout bool alive, out bool write_fb, out bool write_z, out bool write_alpha) {
	if (tex) {
		bool tcc = (fl & F_TCC) != 0u;
		switch (S.tfx) {
		case 0u: // MODULATE
			src.rgb = min((t.rgb * src.rgb) >> 7, ivec3(255));
			if (tcc) src.a = min((t.a * src.a) >> 7, 255);
			break;
		case 1u: // DECAL
			src.rgb = t.rgb;
			if (tcc) src.a = t.a;
			break;
		default: // HIGHLIGHT, HIGHLIGHT2
			src.rgb = min(((t.rgb * src.rgb) >> 7) + src.a, ivec3(255));
			if (tcc) src.a = S.tfx == 2u ? min(t.a + src.a, 255) : t.a;
			break;
		}
	}
	if ((fl & F_FGE) != 0u) {
		int f = int(i_fog);
		ivec3 fc = ivec3(int(S.fogcol & 0xffu), int((S.fogcol >> 8) & 0xffu), int((S.fogcol >> 16) & 0xffu));
		src.rgb = (f * src.rgb + (255 - f) * fc) >> 8;
	}

	write_fb = true; write_z = (fl & F_ZMSK) == 0u; write_alpha = true;
	if ((fl & F_ATE) != 0u) {
		uint a = uint(src.a);
		bool pass = false;
		switch (S.atst) {
		case 0u: pass = false; break;
		case 1u: pass = true; break;
		case 2u: pass = a < S.aref; break;
		case 3u: pass = a <= S.aref; break;
		case 4u: pass = a == S.aref; break;
		case 5u: pass = a >= S.aref; break;
		case 6u: pass = a > S.aref; break;
		case 7u: pass = a != S.aref; break;
		}
		if (!pass) {
			switch (S.afail) {
			case 0u: alive = false; break;
			case 1u: write_z = false; break;
			case 2u: write_fb = false; break;
			case 3u: write_z = false; write_alpha = false; break;
			}
		}
	}
}

void main() {
	VR = pc.vram;
	VP = VramPlain(pc.vram);
	uint sc = pc.scale;
	uvec2 hp = uvec2(gl_FragCoord.xy);
	LB = ((hp.y % sc) * sc + hp.x % sc) * VRAM_WORDS;
	uint px = hp.x / sc, py = hp.y / sc;
	uint key = i_state & 0x3fffffffu;
	// The largest float below 2^32, so the conversion stays in range.
	uint z = (i_state & 0x80000000u) != 0u ? i_zi : uint(clamp(i_z, 0.0, 4294967040.0));
	uint fl;
	bool alive, write_fb, write_z, write_alpha;
	uint fpsm, zpsm, ztst, blend, fix, fbmsk;
	Pixel fp, zp;
	ivec4 src;
#ifdef LANE_LOCAL_STATE
	{
		// Keep State lane-local: subgroup-divergent control flow around this
		// phase is not reliable with the interlocked descriptor VRAM path.
		S = pc.states.s[key];
#else
	// A wave can hold pixels of several primitives. Each pass of this loop
	// runs the phase before the interlock for the lanes of one State index,
	// so S is wave-uniform there and its fields load into scalar registers.
	// The interlock cannot sit inside control flow, so it follows the loop.
	// The fields and addresses it needs leave the loop in registers, so the
	// interlocked section starts with its two loads and no State reload.
	for (;;) {
		uint first = subgroupBroadcastFirst(key);
		if (first != key) continue;
		S = pc.states.s[first];
#endif
		fl = S.flags;
		alive = px >= S.sx0 && px <= S.sx1 && py >= S.sy0 && py <= S.sy1;
		if ((fl & F_SCAN) != 0u && (py & 1u) == ((fl & F_SCAN_ODD) != 0u ? 1u : 0u)) alive = false;
		// ZPRE (../gpu.odin hw_draw): the depth word can only have gone up
		// since any write this read can miss, so a GEQUAL or GREATER test
		// failing here fails inside the interlock too, ahead of the texel
		// fetch. The test runs again there.
		if (alive && (i_state & 0x40000000u) != 0u) {
			uint zmax = S.zpsm == PSMZ24 ? 0xffffffu : (S.zpsm == PSMZ16 || S.zpsm == PSMZ16S) ? 0xffffu : 0xffffffffu;
			uint zz = min(z, zmax);
			uint dz = load_plain(pixel(S.zpsm, S.zbp, S.fbw, px, py));
			if ((S.ztst == 2u && zz < dz) || (S.ztst == 3u && zz <= dz)) alive = false;
		}

		// Bias for float interpolation error; see pixel() in draw.odin.
		src = ivec4(i_col + 1.0 / 256.0);
		// An OWN texel is read inside the interlock, and the steps that
		// depend on it wait for it there.
		bool own = (fl & F_OWN) != 0u;
		ivec4 t = ivec4(0);
		bool tex = alive && (fl & F_TME) != 0u && !own;
		if (tex) {
			float u = i_stq.x, v = i_stq.y;
			int lod = tex_lod(1.0);
			if ((fl & F_FST) == 0u) {
				lod = tex_lod(i_stq.z);
				float q = i_stq.z == 0.0 ? 1.0 : i_stq.z;
				u = i_stq.x / q * float(S.tw);
				v = i_stq.y / q * float(S.th);
			}
			// Upscaled edges stay off the texels beyond them (uv_clamp).
			u = clamp(u, i_st_range.x, i_st_range.z);
			v = clamp(v, i_st_range.y, i_st_range.w);
			t = sample_tex(u, v, lod);
		}
		if (!own) shade(t, tex, fl, src, alive, write_fb, write_z, write_alpha);
		fpsm = S.fpsm; zpsm = S.zpsm; ztst = S.ztst; blend = S.blend; fix = S.fix; fbmsk = S.fbmsk;
		fp = pixel(S.fpsm, S.fbp, S.fbw, px, py);
		zp = pixel(S.zpsm, S.zbp, S.fbw, px, py);
#ifndef LANE_LOCAL_STATE
		break;
#endif
	}
	// Only an OWN fragment reads more of State inside the interlock.
	if ((fl & F_OWN) != 0u) S = pc.states.s[key];
	if (!alive && (i_state & 0x40000000u) != 0u) discard;

#ifndef UNORDERED
	beginInvocationInterlockARB();
#endif
	// The texture is the frame, each pixel sampling its own position (see
	// ../gpu.odin own_pixel): its texel is the pixel as earlier primitives
	// left it, read in primitive order as the pixel to blend is, in the
	// fragment's own layer.
	if ((fl & F_OWN) != 0u) {
		ivec4 t = ivec4(0);
		if (alive) t = unpack(texel_of(read_raw(S.tpsm, S.tbp, S.tbw, px, py)));
		shade(t, alive, fl, src, alive, write_fb, write_z, write_alpha);
	}
	// Both raw reads issue together: the depth word is read whenever the
	// fragment is alive before DATE, a read only, so a DATE failure costs
	// nothing but the load. The tests then run on the two values.
	bool fb32 = fpsm == PSMCT32 || fpsm == PSMCT24 || fpsm == PSMZ32 || fpsm == PSMZ24;
	bool zte = (fl & F_ZTE) != 0u;
	uint dst_raw = 0u, dz = 0u;
	if (alive) {
		dst_raw = load(fp);
		if (zte) dz = load(zp);
		if ((fl & F_DATE) != 0u) {
			bool bit = fb32 ? (dst_raw & 0x80000000u) != 0u : (dst_raw & 0x8000u) != 0u;
			if (bit != ((fl & F_DATM) != 0u)) alive = false;
		}
	}
	if (alive && zte) {
		uint zmax = 0xffffffffu;
		if (zpsm == PSMZ24) zmax = 0xffffffu;
		else if (zpsm == PSMZ16 || zpsm == PSMZ16S) zmax = 0xffffu;
		z = min(z, zmax);
		if ((ztst == 2u && z < dz) || (ztst == 3u && z <= dz)) alive = false;
	}
	// dz and dst_raw are the pixel's bits as of this section, so a store
	// flips only the bits that change (store_old). The depth store comes
	// first, so dz is current; with the frame and depth buffers on shared
	// pages (F_ZFB) it can change the frame bits dst_raw holds, and the frame
	// store reads them again.
	bool zfb = (fl & F_ZFB) != 0u;
	if (alive && write_z && zte) store_old(zp, dz, z);
#ifdef UNORDERED
	// An add run (../gpu.odin hw_draw): no interlock, so the frame word is
	// swapped in whole, each try blending on the word as the last swap
	// found it. Add runs draw PSMCT32 and PSMCT24 only (fp.sh 0); a 24-bit
	// frame's first try fails when its top byte is set, as load drops it,
	// and the next has the whole word. A try fails only where another
	// fragment's swap landed in between, and each fragment's lands once, so
	// no fragment fails as often as there are fragments in flight on the
	// GPU at once (about 2^17 on a 7900 XTX), under SWAP_TRIES.
	if (alive && write_fb) {
		uint cur = dst_raw;
		for (uint k = 0u; k < SWAP_TRIES; k++) {
			uint v = frame_bits(src, cur & fp.m, fl, fb32, fpsm, blend, fix, fbmsk, write_alpha);
			uint got = swap_word(fp.i, cur, (cur & ~fp.m) | (v & fp.m));
			if (got == cur) break;
			cur = got;
		}
	}
#else
	if (alive && write_fb) store_old(fp, zfb ? load(fp) : dst_raw, frame_bits(src, dst_raw, fl, fb32, fpsm, blend, fix, fbmsk, write_alpha));
	endInvocationInterlockARB();
#endif
}
