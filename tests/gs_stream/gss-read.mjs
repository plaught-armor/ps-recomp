// Reads a .gss file (docs/gs-stream.md), gzipped or not.
import { readFileSync } from "node:fs";
import { gunzipSync } from "node:zlib";
import { VRAM_WORDS } from "./gs.mjs";

export function readGss(path) {
	let b = readFileSync(path);
	if (b[0] === 0x1f && b[1] === 0x8b) b = gunzipSync(b);
	const w = new Uint32Array(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));
	if (w[0] !== 0x31535347 || w[1] !== VRAM_WORDS) throw new Error(`${path}: not a .gss file`);
	let p = 2;
	const take = (n) => w.subarray(p, (p += n));
	const before = take(VRAM_WORDS);
	const stream = take(w[p++]);
	const after = take(VRAM_WORDS);
	const pics = [];
	for (let n = w[p++]; n > 0; n--) {
		const [pw, ph] = take(2);
		pics.push({ w: pw, h: ph, px: take(pw * ph) });
	}
	if (p !== w.length) throw new Error(`${path}: ${w.length - p} words left over`);
	return { before, stream, after, pics };
}
