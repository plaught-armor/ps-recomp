// Draws .gss files (docs/gs-stream.md), gzipped or not, with gs.mjs and
// compares local memory and every picture with the file's, word for word:
//   node tests/gs_stream/gss.mjs <file.gss[.gz]>...
import { readFileSync } from "node:fs";
import { argv, exit } from "node:process";
import { gunzipSync } from "node:zlib";
import { Gs, VRAM_WORDS } from "./gs.mjs";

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

const same = (a, b) => a.length === b.length && Buffer.compare(new Uint8Array(a.buffer, a.byteOffset, a.byteLength), new Uint8Array(b.buffer, b.byteOffset, b.byteLength)) === 0;

let failed = 0;
for (const path of argv.slice(2)) {
	const g = readGss(path);
	const gs = new Gs(g.before.slice());
	gs.run(g.stream);
	const errs = [];
	if (!same(gs.v, g.after)) {
		let n = 0;
		let first = -1;
		for (let i = 0; i < VRAM_WORDS; i++) if (gs.v[i] !== g.after[i] && n++ === 0) first = i;
		errs.push(`${n} words differ, the first ${first.toString(16)}: ${gs.v[first].toString(16)}, want ${g.after[first].toString(16)}`);
	}
	if (gs.pics.length !== g.pics.length) errs.push(`${gs.pics.length} pictures, want ${g.pics.length}`);
	else gs.pics.forEach((q, i) => (q.w !== g.pics[i].w || q.h !== g.pics[i].h || !same(q.px, g.pics[i].px)) && errs.push(`picture ${i} differs`));
	if (errs.length > 0) {
		failed++;
		console.log(`FAIL ${path}: ${errs.join("; ")}`);
	}
}
console.log(`${argv.length - 2 - failed} of ${argv.length - 2} files right`);
exit(failed === 0 ? 0 : 1);
