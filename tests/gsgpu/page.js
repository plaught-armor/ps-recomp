// The browser half of tests/gsgpu/run.mjs: replays .gss files on web/gs-gpu.js
// and compares local memory and pictures with what the file holds.
import { GsGpu, OP, VRAM_WORDS } from "/web/gs-gpu.js";

async function load(url) {
	const r = await fetch(url);
	if (!r.ok) throw new Error(`${url}: HTTP ${r.status}`);
	const body = url.endsWith(".gz") ? r.body.pipeThrough(new DecompressionStream("gzip")) : r.body;
	return new Uint32Array(await new Response(body).arrayBuffer());
}

// {initial, stream, final, pictures: [{w, h, data}]}
function parse(f) {
	if (f[0] !== 0x31535347 || f[1] !== VRAM_WORDS) throw new Error("not a .gss file");
	let at = 2;
	const take = (n) => f.subarray(at, (at += n));
	const initial = take(VRAM_WORDS);
	const stream = take(f[at++]);
	const final = take(VRAM_WORDS);
	const n = f[at++] ?? 0;
	const pictures = [];
	for (let i = 0; i < n; i++) {
		const w = f[at++], h = f[at++];
		pictures.push({ w, h, data: take(w * h) });
	}
	return { initial, stream, final, pictures };
}

let g = null;
window.start = async (opts) => {
	g = await GsGpu.make({ base: new URL("/web/", location.href), ...opts });
	return { probed: g.probed, soft: g.soft, vendor: g.info?.vendor, arch: g.info?.architecture, desc: g.info?.description };
};

window.replay = async (url) => {
	const f = parse(await load(url));
	const before = { ...g.stats };
	const t = performance.now();
	g.writeVram(f.initial);
	const stop = new Set([OP.SCANOUT]);
	let at = 0, nPic = 0, badPics = 0, badPicPixels = 0;
	while (at < f.stream.length) {
		at = g.exec(f.stream, at, f.stream.length, stop);
		if (g.shown && f.pictures[nPic] && !g.shown.checked) {
			g.shown.checked = true;
			const got = await g.readScreen();
			const want = f.pictures[nPic++];
			let bad = got.w !== want.w || got.h !== want.h ? want.data.length : 0;
			if (!bad) for (let i = 0; i < want.data.length; i++) bad += +(got.data[i] !== want.data[i]);
			badPics += +(bad > 0);
			badPicPixels += bad;
		}
	}
	const got = await g.readVram();
	const ms = performance.now() - t;
	if (g.error) throw g.error;
	let bad = 0, first = -1, changed = 0, maxDiff = 0;
	const samples = [];
	for (let i = 0; i < VRAM_WORDS; i++) {
		const a = got[i], b = f.final[i];
		if (b !== f.initial[i]) changed++;
		if (a === b) continue;
		if (first < 0) first = i;
		if (samples.length < 6) samples.push([i, f.initial[i], b, a]);
		bad++;
		for (let s = 0; s < 32; s += 8) maxDiff = Math.max(maxDiff, Math.abs(((a >>> s) & 255) - ((b >>> s) & 255)));
	}
	const stats = {};
	for (const k in g.stats) stats[k] = g.stats[k] - before[k];
	return { bad, first, changed, maxDiff, samples, pictures: f.pictures.length, badPics, badPicPixels, ms, stats };
};
