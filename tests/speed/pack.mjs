// Packs .gss recordings (tests/gs_stream/consumer.mjs, GSS_RECORD) for the
// speed page:
//     node tests/speed/pack.mjs <in.gss.gz | heavy> <out.gsp> [frames] [base.gsp]
// The recording is drawn again with the reference consumer (gs.mjs), which
// must give the software GS's pictures, then once more from memory without
// what the frames overwrite before anything reads it; every picture must
// stay the same. What that leaves in memory is the page's expected result.
import { readFileSync, writeFileSync } from "node:fs";
import { argv } from "node:process";
import { gunzipSync, gzipSync } from "node:zlib";
import { Gs, VRAM_WORDS } from "../gs_stream/gs.mjs";
import { readGss } from "../gs_stream/gss-read.mjs";
import { heavyFrame } from "../../web/gs-gpu-bench.js";
import { BLOCKS, hash, HEAD, MAGIC, NO_BLOCK, unpack, unproject } from "../../web/speed/streams.js";

const [from, to, most = "1000", baseFile] = argv.slice(2);
// "heavy" in place of a recording: web/gs-gpu-bench.js's made-up frame.
function heavy() {
	const h = heavyFrame();
	const gs = new Gs(new Uint32Array(VRAM_WORDS));
	gs.run(h.setup);
	const clut = h.setup.slice(0, h.setup[0] >>> 8);
	const stream = new Uint32Array(clut.length + h.frame.length + 2);
	stream.set(clut);
	stream.set(h.frame, clut.length);
	stream.set([(2 << 8) | 7, 1], stream.length - 2);
	const one = new Gs(gs.v.slice());
	one.run(stream);
	return { before: gs.v, stream, pics: one.pics };
}
const g = from === "heavy" ? heavy() : readGss(from);
const records = [];
for (let i = 0, f = 0; i < g.stream.length && f < +most; i += g.stream[i] >>> 8) {
	const r = g.stream.subarray(i, i + (g.stream[i] >>> 8));
	if ((r[0] & 255) === 0 || (r[0] & 255) === 5) continue; // nobody waits for a readback here
	records.push(r);
	if ((r[0] & 255) === 7) f++;
}
const words = (list) => {
	const w = new Uint32Array(list.reduce((n, r) => n + r.length, 0));
	list.reduce((n, r) => (w.set(r, n), n + r.length), 0);
	return w;
};
const stream = words(records);
const same = (a, b) => a.length === b.length && Buffer.compare(Buffer.from(a.buffer, a.byteOffset, a.byteLength), Buffer.from(b.buffer, b.byteOffset, b.byteLength)) === 0;
let third = 0, ends = 0; // where the third frame ends
while (third < stream.length && ends < 3) {
	if ((stream[third] & 255) === 7) ends++;
	third += stream[third] >>> 8;
}
const play = (before, to = stream.length) => {
	const gs = new Gs(before.slice());
	gs.run(stream.subarray(0, to));
	return gs;
};
const right = (gs, pics) => gs.pics.every((p, i) => p.w === pics[i].w && p.h === pics[i].h && same(p.px, pics[i].px));
const first = play(g.before);
if (!right(first, g.pics)) throw new Error("the reference does not draw the recording's pictures");
if (first.pics.every((p) => same(p.px, first.pics[0].px))) console.error("note: the picture never changes");

// Leave out the pages the recording ends up changing, in halves of them
// where a picture of the first three frames minds; then all are looked at.
const pages = [];
for (let p = 0; p < 512; p++) if (!same(first.v.subarray(p * 2048, p * 2048 + 2048), g.before.subarray(p * 2048, p * 2048 + 2048))) pages.push(p);
let before = g.before;
const tryWithout = (list) => {
	if (list.length < 16) return;
	const b = before.slice();
	for (const p of list) b.fill(0, p * 2048, p * 2048 + 2048);
	if (right(play(b, third), g.pics)) return void (before = b);
	tryWithout(list.slice(0, list.length >> 1));
	tryWithout(list.slice(list.length >> 1));
};
tryWithout(pages);
let end = play(before);
if (!right(end, g.pics)) [before, end] = [g.before, first];

const keep = [], back = [], fresh = [];
for (const r of records) {
	if ((r[0] & 255) !== 3) {
		keep.push(r);
		continue;
	}
	keep.push(r.slice(0, 5));
	for (let v = 5; v < r.length; v += 10) {
		const x = r.subarray(v, v + 10);
		let k = 1;
		while (k <= 6 && !(v - 10 * k >= 5 && x.every((n, i) => n === r[v - 10 * k + i]))) k++;
		back.push(k > 6 ? 0 : k);
		if (k > 6) fresh.push(x);
	}
}
const n = fresh.length;
const column = (c) => Uint32Array.from(fresh, (x) => x[c]);
const q = column(6), qf = new Float32Array(q.buffer);
const over = [4, 5].map((c) => {
	const f = new Float32Array(column(c).buffer);
	return Uint32Array.from(f, (v, i) => Math.max(-0x80000000, Math.min(0x7fffffff, Math.round((v / (qf[i] || 1)) * 65536))) | 0);
});
const none = new Uint32Array(n);
const off = [4, 5].map((c, i) => {
	const got = unproject(over[i], q, none);
	return column(c).map((v, k) => v - got[k]);
});
const planes = [];
const put = (list, whole) => {
	const out = new Uint8Array(4 * n);
	for (let i = 0; i < n; i++) {
		const d = (list[i] - (whole || i === 0 ? 0 : list[i - 1])) | 0;
		for (let b = 0; b < 4; b++) out[b * n + i] = d >>> (8 * b);
	}
	planes.push(out);
};
for (const c of [0, 1, 2, 3, 6, 7, 8, 9]) put(column(c), false);
for (const k of over) put(k, false);
for (const k of off) put(k, true);
if (end.pics.length !== records.filter((r) => (r[0] & 255) === 7).length) throw new Error("not a picture a frame");
const base = baseFile ? unpack(new Uint8Array(gunzipSync(readFileSync(baseFile)))).before : null;
const pic = end.pics.at(-1), kept = words(keep);
const head = new Uint32Array([MAGIC, stream.length, kept.length, back.length, fresh.length, pic.w, pic.h, hash(end.v), end.pics.length, +(base !== null), ...end.pics.map((x) => hash(x.px))]);
if (head.length !== HEAD + end.pics.length) throw new Error("HEAD");
const memory = [before];
if (base) {
	const key = (v, b) => Buffer.from(v.buffer, v.byteOffset + b * 256, 256).toString("latin1");
	const has = new Map();
	for (let b = 0; b < BLOCKS; b++) has.set(key(base, b), b);
	const from = Uint16Array.from({ length: BLOCKS }, (_, b) => has.get(key(before, b)) ?? NO_BLOCK);
	memory.splice(0, 1, from);
	from.forEach((v, b) => v === NO_BLOCK && memory.push(before.subarray(b * 64, b * 64 + 64)));
}
const all = Buffer.concat([head, ...memory, kept, ...planes, Uint8Array.from(back)].map((x) => Buffer.from(x.buffer, x.byteOffset, x.byteLength)));
const out = gzipSync(all, { level: 9 });
const again = gunzipSync(out);
const u = unpack(new Uint8Array(again.buffer.slice(again.byteOffset, again.byteOffset + again.length)), base);
if (!same(u.stream, stream) || !same(u.before, before)) throw new Error("it does not unpack to itself");
writeFileSync(to, out);
console.log(`${to}: ${out.length >> 10} KB, ${u.frames.length} frames, ${Math.round(u.prims)} primitives a frame, ${pic.w}x${pic.h}, ${gzipSync(Buffer.concat(memory.map((x) => Buffer.from(x.buffer, x.byteOffset, x.byteLength)))).length >> 10} KB of it memory`);
