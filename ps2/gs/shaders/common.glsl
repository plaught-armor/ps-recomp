// GS local memory on the GPU: the addressing of ../mem.odin over a buffer
// holding one 4 MiB copy of local memory per subsample (scale^2 layers).
// Layer (sx, sy) is the image sampled at offset (sx, sy) / scale inside each
// GS pixel; layer 0 is the native-resolution image.
#extension GL_EXT_buffer_reference : require

// coherent: fragments of overlapping primitives may run on different compute
// units, and pixel interlock only orders them; without it a read can hit a
// stale line in the reading unit's cache.
layout(buffer_reference, std430, buffer_reference_align = 4) coherent buffer Words {
	uint w[];
};
#ifdef VRAM_DESCRIPTOR
layout(set = 0, binding = 0, std430) coherent buffer VramWords {
	uint vram_w[];
};
#endif

#define PSMCT32 0x00u
#define PSMCT24 0x01u
#define PSMCT16 0x02u
#define PSMCT16S 0x0au
#define PSMT8 0x13u
#define PSMT4 0x14u
#define PSMT8H 0x1bu
#define PSMT4HL 0x24u
#define PSMT4HH 0x2cu
#define PSMZ32 0x30u
#define PSMZ24 0x31u
#define PSMZ16 0x32u
#define PSMZ16S 0x3au

#define VRAM_WORDS (1u << 20)

Words VR; // local memory, all layers
uint LB;  // word offset of the current layer

bool is_z(uint psm) { return (psm & 0x30u) == 0x30u; }

// The swizzle tables of ../mem.odin as bit formulas (each output bit one
// bit of x or y, col8/col4's bit 5/6 an XOR), proved equal to the tables at
// every index by tests/gs_swizzle. Each reads only the bits its table
// indexes by, so callers pass x and y unmasked.
uint sw_block32(uint x, uint y) { return (x & 1u) | (y & 1u) << 1 | (x & 2u) << 1 | (y & 2u) << 2 | (x & 4u) << 2; }
uint sw_block16(uint x, uint y) { return (y & 1u) | (x & 1u) << 1 | (y & 2u) << 1 | (x & 2u) << 2 | (y & 4u) << 2; }
uint sw_block16s(uint x, uint y) { return (y & 1u) | (x & 1u) << 1 | (y & 4u) | (y & 2u) << 2 | (x & 2u) << 3; }
uint sw_col32(uint x, uint y) { return (x & 1u) | (y & 1u) << 1 | (x & 6u) << 1 | (y & 6u) << 3; }
uint sw_col16(uint x, uint y) { return (x >> 3 & 1u) | (x & 1u) << 1 | (y & 1u) << 2 | (x & 6u) << 2 | (y & 6u) << 4; }
uint sw_col8(uint x, uint y) { return (y >> 1 & 1u) | (x >> 2 & 2u) | (x & 1u) << 2 | (y & 1u) << 3 | (x & 2u) << 3 | ((x >> 2 ^ y >> 1 ^ y >> 2) & 1u) << 5 | (y & 12u) << 4; }
uint sw_col4(uint x, uint y) { return (y >> 1 & 1u) | (x >> 2 & 6u) | (x & 1u) << 3 | (y & 1u) << 4 | (x & 2u) << 4 | ((x >> 2 ^ y >> 1 ^ y >> 2) & 1u) << 6 | (y & 12u) << 5; }

uint addr32(uint psm, uint bp, uint bw, uint x, uint y) {
	uint b = sw_block32(x >> 3, y >> 3);
	if (is_z(psm)) b ^= 24u;
	uint blk = bp + ((y >> 5) * bw + (x >> 6)) * 32u + b;
	return ((blk << 6) + sw_col32(x, y)) & (VRAM_WORDS - 1u);
}

uint addr16(uint psm, uint bp, uint bw, uint x, uint y) {
	uint b = (psm == PSMCT16S || psm == PSMZ16S) ? sw_block16s(x >> 4, y >> 3) : sw_block16(x >> 4, y >> 3);
	if (is_z(psm)) b ^= 24u;
	uint blk = bp + ((y >> 6) * bw + (x >> 6)) * 32u + b;
	return ((blk << 7) + sw_col16(x, y)) & (2u * VRAM_WORDS - 1u);
}

uint addr8(uint bp, uint bw, uint x, uint y) {
	uint blk = bp + ((y >> 6) * (bw >> 1) + (x >> 7)) * 32u + sw_block32(x >> 4, y >> 4);
	return ((blk << 8) + sw_col8(x, y)) & (4u * VRAM_WORDS - 1u);
}

uint addr4(uint bp, uint bw, uint x, uint y) {
	uint blk = bp + ((y >> 7) * (bw >> 1) + (x >> 7)) * 32u + sw_block16(x >> 5, y >> 4);
	return ((blk << 9) + sw_col4(x, y)) & (8u * VRAM_WORDS - 1u);
}

uint word(uint i) {
#ifdef VRAM_DESCRIPTOR
	return vram_w[LB + i];
#else
	return VR.w[LB + i];
#endif
}

// Where a pixel lives: bits (w >> sh) & m of word i in each layer. Layers share
// the layout, so a caller touching every layer computes this once. m is 0 for a
// format with no pixels.
struct Pixel { uint i; uint sh; uint m; };

Pixel pixel(uint psm, uint bp, uint bw, uint x, uint y) {
	switch (psm) {
	case PSMCT32: case PSMZ32: return Pixel(addr32(psm, bp, bw, x, y), 0u, 0xffffffffu);
	case PSMCT24: case PSMZ24: return Pixel(addr32(psm, bp, bw, x, y), 0u, 0xffffffu);
	case PSMCT16: case PSMCT16S: case PSMZ16: case PSMZ16S: {
		uint a = addr16(psm, bp, bw, x, y);
		return Pixel(a >> 1, (a & 1u) * 16u, 0xffffu);
	}
	case PSMT8: {
		uint a = addr8(bp, bw, x, y);
		return Pixel(a >> 2, (a & 3u) * 8u, 0xffu);
	}
	case PSMT4: {
		uint n = addr4(bp, bw, x, y);
		return Pixel(n >> 3, (n & 7u) * 4u, 15u);
	}
	case PSMT8H: return Pixel(addr32(PSMCT32, bp, bw, x, y), 24u, 0xffu);
	case PSMT4HL: return Pixel(addr32(PSMCT32, bp, bw, x, y), 24u, 15u);
	case PSMT4HH: return Pixel(addr32(PSMCT32, bp, bw, x, y), 28u, 15u);
	}
	return Pixel(0u, 0u, 0u);
}

uint load(Pixel p) { return (word(p.i) >> p.sh) & p.m; }

// Store `v` in the bits `m` of word i. Neighbouring pixels of a sub-word
// format share words, and different fragments run concurrently, so partial
// stores are atomic.
void store_bits(uint i, uint m, uint v) {
#ifdef VRAM_DESCRIPTOR
	atomicAnd(vram_w[LB + i], ~m);
	atomicOr(vram_w[LB + i], v & m);
#else
	atomicAnd(VR.w[LB + i], ~m);
	atomicOr(VR.w[LB + i], v & m);
#endif
}

void store(Pixel p, uint v) {
	if (p.m == 0xffffffffu) {
#ifdef VRAM_DESCRIPTOR
		vram_w[LB + p.i] = v;
#else
		VR.w[LB + p.i] = v;
#endif
	}
	else if (p.m != 0u) store_bits(p.i, p.m << p.sh, v << p.sh);
}

// store, for a pixel whose bits hold `old` (as load reads them) until this
// store: inside prim.frag's interlock, which orders every write of the
// pixel's bits. A partial store flips the bits that change in one atomic
// (store_bits takes two), leaving the neighbours' bits of the word as they
// stand, and a store that changes nothing touches no memory.
void store_old(Pixel p, uint old, uint v) {
	if (p.m == 0xffffffffu) {
		store(p, v);
		return;
	}
	uint x = (old ^ v) & p.m;
	if (x == 0u) return;
#ifdef VRAM_DESCRIPTOR
	atomicXor(vram_w[LB + p.i], x << p.sh);
#else
	atomicXor(VR.w[LB + p.i], x << p.sh);
#endif
}

// Word i becomes v if it holds old; returns what it held.
uint swap_word(uint i, uint old, uint v) {
#ifdef VRAM_DESCRIPTOR
	return atomicCompSwap(vram_w[LB + i], old, v);
#else
	return atomicCompSwap(VR.w[LB + i], old, v);
#endif
}

uint read_raw(uint psm, uint bp, uint bw, uint x, uint y) { return load(pixel(psm, bp, bw, x, y)); }

void write_raw(uint psm, uint bp, uint bw, uint x, uint y, uint v) { store(pixel(psm, bp, bw, x, y), v); }

// A 16-bit texel or CLUT entry as RGBA8888 (R in the low byte): TA0 | TA1 << 8
// supplies alpha, AEM makes black transparent.
uint texel16(uint c, uint ta, bool aem) {
	uint rgb = (c & 0x1fu) << 3 | (c & 0x3e0u) << 6 | (c & 0x7c00u) << 9;
	uint a = 0u;
	if ((c & 0x8000u) != 0u) {
		a = ta >> 8;
	} else if (!aem || (c & 0x7fffu) != 0u) {
		a = ta & 0xffu;
	}
	return rgb | a << 24;
}

// A texel of a direct-colour format, `raw` as read_raw returns it, as RGBA8888.
uint texel_direct(uint psm, uint raw, uint ta, bool aem) {
	switch (psm) {
	case PSMCT24: return raw | ((aem && raw == 0u) ? 0u : (ta & 0xffu)) << 24;
	case PSMCT16: case PSMCT16S: return texel16(raw, ta, aem);
	}
	return raw;
}
