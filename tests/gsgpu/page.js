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

// The same file through web/gs-gpu-worker.js: this page is the producer. It
// writes the stream in a small ring, then a READBACK of all of memory and a
// FRAME, and compares the shadow the Worker fills. The Worker starts from
// zeros, so the file's memory goes first, as UPLOADs.
window.throughWorker = async (url, opts) => {
	const f = parse(await load(url));
	const RING = 1 << 18, RING_AT = 4096, SHADOW_AT = RING_AT + RING * 4;
	const sab = new SharedArrayBuffer(SHADOW_AT + VRAM_WORDS * 4);
	const ctl = new Int32Array(sab, 1024, 32);
	const ring = new Uint32Array(sab, RING_AT, RING);
	const shadow = new Uint32Array(sab, SHADOW_AT, VRAM_WORDS);
	ctl.set([0x31525347, 1, RING_AT, RING, 0, 0, 0, 0, SHADOW_AT, VRAM_WORDS, 0, 1, 0, 0, 0, 1024]);
	const worker = new Worker("/web/gs-gpu-worker.js", { type: "module" });
	const got = [];
	let lost = "the consumer is lost";
	const says = (k) => new Promise((ok, no) => {
		worker.addEventListener("message", ({ data }) => {
			got.push(Object.keys(data)[0]);
			if (data[k]) ok(data[k]);
			if (data.failed) {
				lost = data.failed;
				no(new Error(data.failed));
			}
		});
	});
	const ready = says("ready");
	const canvas = opts.noCanvas ? undefined : document.getElementById("c").transferControlToOffscreen();
	worker.postMessage({ start: { memory: sab, control: 1024, canvas, opts } }, canvas ? [canvas] : []);
	await ready;
	const until = async (test) => {
		while (!test()) {
			if (ctl[10] === 2) {
				await new Promise((r) => setTimeout(r, 50)); // its message
				throw new Error(lost);
			};
			await new Promise((r) => setTimeout(r, 1));
		}
	};
	const free = () => RING - ((Atomics.load(ctl, 4) - Atomics.load(ctl, 5)) >>> 0);
	const send = async (rec) => {
		let head = Atomics.load(ctl, 4) >>> 0;
		const at = head & (RING - 1);
		if (at + rec.length > RING) { // records never straddle the end
			await until(() => free() >= RING - at);
			for (let i = at; i < RING; ) {
				const n = Math.min(RING - i, 32768);
				ring[i] = n << 8;
				i += n;
			}
			head = (head + RING - at) >>> 0;
			Atomics.store(ctl, 4, head | 0);
			Atomics.notify(ctl, 4);
		}
		await until(() => free() >= rec.length);
		ring.set(rec, head & (RING - 1));
		Atomics.store(ctl, 4, (head + rec.length) | 0);
		Atomics.notify(ctl, 4);
	};
	const PER = 200;
	for (let b = 0; b < 16384; b += PER) {
		const n = Math.min(PER, 16384 - b);
		const r = new Uint32Array(2 + n * 129).fill(0xffffffff);
		r[0] = OP.UPLOAD | (r.length << 8);
		r[1] = n;
		for (let i = 0; i < n; i++) {
			r[2 + i * 129] = b + i;
			r.set(f.initial.subarray((b + i) * 64, (b + i + 1) * 64), 3 + i * 129);
		}
		await send(r);
	}
	for (let at = 0; at < f.stream.length; ) {
		const n = f.stream[at] >>> 8;
		await send(f.stream.subarray(at, at + n));
		at += n;
	}
	const all = new Uint32Array(18).fill(0xffffffff);
	all[0] = OP.READBACK | (18 << 8);
	all[17] = 77;
	await send(all);
	await until(() => ctl[6] === 77);
	await send(new Uint32Array([OP.FRAME | (2 << 8), 5]));
	await until(() => ctl[7] === 5);
	let bad = 0;
	for (let i = 0; i < VRAM_WORDS; i++) bad += +(shadow[i] !== f.final[i]);
	const stopped = says("stopped");
	Atomics.store(ctl, 11, 0);
	await stopped;
	return { bad, pictures: f.pictures.length, consumer: ctl[10], messages: got };
};

window.bench = async (opts) => {
	const { gsBench } = await import("/web/gs-gpu-bench.js");
	return gsBench(opts);
};
