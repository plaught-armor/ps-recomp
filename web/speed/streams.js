// The speed page's packed GS streams (tests/speed/pack.mjs makes them from
// .gss recordings): a few frames of a free disc's drawing, docs/gs-stream.md's
// records, small enough for a web page. Gzipped, then little-endian words:
//
//     "GSP1", stream words, words kept, vertices, new vertices,
//     pictures' w and h, local memory's hash at the end, frames,
//     1 when local memory below borrows blocks of BASE's,
//     a hash of each frame's picture as the software GS draws it,
//     local memory at the start: 1 << 20 words, or, borrowing, a half word
//     for each of its 16384 blocks of 256 bytes, the block of BASE's that is
//     the same or 0xffff, and the blocks with none in order,
//     the words kept: the stream without its DRAWs' vertices,
//     new vertices as twelve columns, each split into four byte planes:
//     x y z rgba q u v fog, s / q and t / q in 65536ths (texels lie on
//     round numbers there), each a difference to the vertex before, then
//     what s and t are off by from those times q, in their last bits,
//     a byte a vertex: 0 a new one, else how many back the same one was.
//
// A strip's vertices come three times in a DRAW, which is why.
export const MAGIC = 0x31505347;
export const VRAM_WORDS = 1 << 20;
export const HEAD = 10;
export const BLOCKS = VRAM_WORDS / 64;
export const NO_BLOCK = 0xffff;
export const BASE = "ct16"; // its textures are most scenes'

// Two sums over words, enough to tell two pictures apart.
export function hash(w) {
	let a = 0x811c9dc5, b = w.length;
	for (let i = 0; i < w.length; i++) {
		a = Math.imul(a ^ w[i], 0x01000193);
		a ^= a >>> 15;
		b = (Math.imul(b, 31) + w[i]) | 0;
	}
	return (a ^ Math.imul(b, 0x9e3779b1)) >>> 0;
}

// s or t from s / q in 65536ths, plus off in the last bits.
export function unproject(k, q, off) {
	const out = new Uint32Array(k.length), f = new Float32Array(out.buffer);
	const n = new Int32Array(k.buffer), by = new Float32Array(q.buffer);
	for (let i = 0; i < k.length; i++) {
		f[i] = (n[i] / 65536) * by[i];
		out[i] += off[i];
	}
	return out;
}

// {before, stream, frames: [[from, to]...] in words, prims, w, h, pictures,
// memory}: a hash a picture, and one of memory.
export function unpack(bytes, base = null) {
	const u = new Uint32Array(bytes.buffer, bytes.byteOffset, bytes.byteLength >> 2);
	if (u[0] !== MAGIC) throw new Error("not a packed stream");
	const [, total, kept, vertices, fresh, w, h, memory, count, borrows] = u;
	const at0 = HEAD + count;
	const pictures = u.slice(HEAD, at0);
	let at1 = at0 + VRAM_WORDS, before;
	if (borrows) {
		const from = new Uint16Array(u.buffer, u.byteOffset + at0 * 4, BLOCKS);
		at1 = at0 + BLOCKS / 2;
		before = new Uint32Array(VRAM_WORDS);
		for (let b = 0; b < BLOCKS; b++) {
			if (from[b] !== NO_BLOCK) before.set(base.subarray(from[b] * 64, from[b] * 64 + 64), b * 64);
			else before.set(u.subarray(at1, (at1 += 64)), b * 64);
		}
	} else before = u.slice(at0, at1);
	const keep = u.subarray(at1, at1 + kept);
	let p = (at1 + kept) * 4;
	const column = (whole) => {
		const out = new Uint32Array(fresh);
		let last = 0;
		for (let i = 0; i < fresh; i++) {
			const d = bytes[p + i] | (bytes[p + fresh + i] << 8) | (bytes[p + 2 * fresh + i] << 16) | (bytes[p + 3 * fresh + i] << 24);
			out[i] = last = ((whole ? 0 : last) + d) | 0;
		}
		p += 4 * fresh;
		return out;
	};
	const [x, y, z, rgba, q, tu, tv, fog] = Array.from({ length: 8 }, () => column(false));
	const over = [column(false), column(false)], off = [column(true), column(true)];
	const [s, t] = over.map((k, i) => unproject(k, q, off[i]));
	const columns = [x, y, z, rgba, s, t, q, tu, tv, fog];
	const back = bytes.subarray(p, p + vertices);
	const stream = new Uint32Array(total), frames = [];
	const of = new Uint32Array(vertices); // which new vertex each is
	let to = 0, v = 0, n = 0, from = 0, prims = 0;
	for (let i = 0; i < kept; ) {
		const op = keep[i] & 255, words = op === 3 ? 5 : keep[i] >>> 8;
		stream.set(keep.subarray(i, i + words), to);
		to += words;
		if (op === 3) {
			prims += keep[i + 4] / [1, 2, 0, 3, 0, 0, 2][keep[i + 1]];
			for (let k = keep[i + 4]; k > 0; k--, v++) {
				const at = (of[v] = back[v] === 0 ? n++ : of[v - back[v]]);
				for (let c = 0; c < 10; c++) stream[to++] = columns[c][at];
			}
		} else if (op === 7) {
			frames.push([from, to]);
			from = to;
		}
		i += words;
	}
	if (to !== total || v !== vertices || n !== fresh || frames.length !== count) throw new Error("a packed stream of the wrong length");
	return { before, stream, frames, prims: prims / frames.length, w, h, pictures, memory };
}

export async function fetchStream(url, base) {
	const r = await fetch(url);
	if (!r.ok) throw new Error(`${url}: HTTP ${r.status}`);
	const bytes = new Uint8Array(await r.arrayBuffer());
	// A host may have unzipped it on the way.
	if (bytes[0] !== 0x1f || bytes[1] !== 0x8b) return unpack(bytes, base);
	const plain = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"));
	return unpack(new Uint8Array(await new Response(plain).arrayBuffer()), base);
}
