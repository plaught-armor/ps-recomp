// A fixed heavy frame for the WebGPU GS (web/gs-gpu.js), drawn over and
// over: what a device's graphics chip needs a frame. The frame is made up,
// no game's: 640x448 with a depth buffer, a clear, a ground and a crowd of
// lit, textured (256-colour, bilinear), fogged triangles in strips from
// back to front, blended smoke, and a row of sprites for a status bar.
//
//     const r = await gsBench({ frames: 60 });
//     // { ms, method, frameMs, cpuMs, prims, pixels, ... }
//
// ms is the GPU's own time a frame where the device has timestamps
// (method "timestamp"), else what each of a run of frames sent back to back
// takes until the device is done ("throughput"). Reported on a CPU
// emulation (software: true) it says nothing about a graphics chip.
import { GsGpu, OP } from "./gs-gpu.js";

const W = 640, H = 448;
const FBP = 0, ZBP = 140 * 32, TEX = 300 * 32;
const PSMCT32 = 0, PSMT8 = 0x13, PSMZ24 = 0x31;
const IIP = 1, TME = 2, FGE = 4, ABE = 8, FST = 16, ATE = 32, ZTE = 256, COLCLAMP = 1 << 12;
const DST_READ = 1 << 13, Z_READ = 1 << 14, Z_WRITE = 1 << 15, TCC = 1 << 16, BILINEAR = 1 << 17, FLAT = 1 << 18, FB32 = 1 << 21;

// Records in the stream's layout, in a growing array of words.
class Stream {
	constructor() {
		this.w = new Uint32Array(1 << 16);
		this.n = 0;
		this.f = new Float32Array(this.w.buffer);
	}

	need(n) {
		if (this.n + n <= this.w.length) return;
		const w = new Uint32Array(Math.max(this.w.length * 2, this.n + n));
		w.set(this.w.subarray(0, this.n));
		this.w = w;
		this.f = new Float32Array(w.buffer);
	}

	put(...v) {
		this.need(v.length);
		for (const x of v) this.w[this.n++] = x;
	}

	begin(op) {
		this.head = this.n;
		this.put(op);
	}

	end() {
		this.w[this.head] |= (this.n - this.head) << 8;
	}

	state(slot, flags, tex, set = {}) {
		const s = new Uint32Array(64);
		s[0] = flags | FB32 | COLCLAMP;
		s[1] = FBP;
		s[2] = W / 64;
		s[3] = PSMCT32;
		s[6] = ZBP;
		s[7] = PSMZ24;
		s[9] = W - 1;
		s[11] = H - 1;
		s[15] = 2; // GEQUAL
		s.set([0, 1, 0, 1], 16); // (Cs - Cd) * As + Cd
		s[22] = 0x806040;
		s[56] = 0xffffff;
		if (flags & TME) {
			s[24] = PSMT8;
			s[25] = s[26] = 256;
			s[36] = 0x80;
			s[42] = TEX + tex * 256;
			s[49] = 4;
			s[57] = 1;
		}
		for (const i in set) s[i] = set[i];
		this.begin(OP.STATE);
		this.put(slot, ...s);
		this.end();
	}

	// verts: arrays of [x, y, z, rgba, s, t, q, u, v, fog], x and y in pixels.
	draw(kind, state, verts) {
		const most = kind === 3 ? 3000 : 3200;
		for (let i = 0; i < verts.length; i += most) {
			const part = verts.slice(i, i + most);
			this.begin(OP.DRAW);
			this.put(kind, state, 0, part.length);
			this.need(part.length * 10);
			for (const v of part) {
				const o = this.n;
				this.w[o] = Math.round(v[0] * 16);
				this.w[o + 1] = Math.round(v[1] * 16);
				this.w[o + 2] = v[2];
				this.w[o + 3] = v[3];
				for (let k = 4; k < 10; k++) this.f[o + k] = v[k];
				this.n += 10;
			}
			this.end();
		}
	}

	words() {
		return this.w.subarray(0, this.n);
	}
}

const TEXTURES = 8;

// {setup, frame: Uint32Array, prims, pixels}: the textures and the CLUT,
// and one frame. load scales its triangles.
export function heavyFrame(load = 1) {
	let seed = 1234567;
	const rnd = () => (seed = (seed * 48271) % 2147483647) / 2147483647;
	const setup = new Stream();
	setup.begin(OP.CLUT);
	setup.put(0);
	for (let i = 0; i < 512; i++) {
		const v = i & 255;
		setup.put((v | ((v * 3) & 255) << 8 | (255 - v) << 16 | (0x40 + (v >> 2)) << 24) >>> 0);
	}
	setup.end();
	for (let t = 0; t < TEXTURES; t++) {
		for (let b = 0; b < 256; b += 128) {
			setup.begin(OP.UPLOAD);
			setup.put(128);
			for (let k = 0; k < 128; k++) {
				setup.put(TEX + t * 256 + b + k);
				for (let i = 0; i < 64; i++) setup.put((Math.imul(i * 0x01030507 + k * 0x11, t + 3) ^ (rnd() * 0x3f3f3f3f)) >>> 0);
				for (let i = 0; i < 64; i++) setup.put(0xffffffff);
			}
			setup.end();
		}
	}
	const f = new Stream();
	let prims = 0, pixels = 0;
	const lit = (n) => (0x80000000 | (Math.floor(50 + 78 * n) * 0x010101)) >>> 0;
	const sprite = (state, x, y, w, h, z, c, uv = [0, 0]) => {
		f.draw(6, state, [[x, y, z, c, 0, 0, 1, uv[0], uv[1], 0], [x + w, y + h, z, c, 0, 0, 1, uv[0] + w, uv[1] + h, 0]]);
		prims++;
		pixels += w * h;
	};
	const area = (a, b, c) => Math.abs((b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])) / 2;
	const tris = (state, list) => {
		f.draw(3, state, list.flat());
		prims += list.length;
		for (const t of list) pixels += area(...t);
	};
	f.state(0, ZTE | Z_WRITE, 0, { 15: 1 });
	sprite(0, 0, 0, W, H, 0, 0x80402010);
	// The ground: a grid in perspective.
	const solid = ZTE | Z_READ | Z_WRITE | TME | FLAT | BILINEAR | IIP | FGE;
	const point = (u, d) => {
		const q = 1 / (1 + d * 9);
		return [W / 2 + (u - 0.5) * W * 6 * q, H * 0.35 + H * 0.75 * q, Math.floor(q * 0xefffff), lit(0.5 + 0.5 * Math.sin(u * 40 + d * 9)), u * 24 * q, d * 24 * q, q, 0, 0, Math.floor(255 * Math.min(1, q * 4))];
	};
	const inside = (v) => v.some((p) => p[0] > 0) && v.some((p) => p[0] < W) && v.some((p) => p[1] < H);
	const n = Math.round(24 * Math.sqrt(load));
	f.state(1, solid, 0);
	const ground = [];
	for (let i = 0; i < n; i++) {
		for (let j = 0; j < n; j++) {
			const [a, b, c, d] = [point(i / n, j / n), point((i + 1) / n, j / n), point(i / n, (j + 1) / n), point((i + 1) / n, (j + 1) / n)];
			for (const t of [[a, b, c], [b, c, d]]) if (inside(t)) ground.push(t);
		}
	}
	tris(1, ground);
	// The crowd: bodies of revolution, each a state of its own.
	const bodies = Math.round(48 * load);
	for (let k = 0; k < bodies; k++) {
		const q = 0.12 + (0.75 * k) / bodies, cx = rnd() * W, cy = H * 0.3 + H * 0.45 * q, r = 70 * q, tall = 190 * q;
		f.state(2, solid | (k % 5 === 0 ? ATE : 0), 1 + (k % (TEXTURES - 1)), { 12: 5, 13: 0x20, 14: 0 });
		const RINGS = 10, SIDES = 12;
		const at = (i, j) => {
			const a = (j / SIDES) * Math.PI * 2, w = Math.sin((Math.PI * (i + 0.5)) / (RINGS + 1));
			const z = q * (1 + 0.05 * Math.sin(a) * w);
			return [cx + Math.cos(a) * r * w, cy - tall / 2 + (tall * i) / RINGS, Math.floor(z * 0xefffff), lit(0.5 + 0.5 * Math.cos(a + 1)), (j / SIDES) * z, (i / RINGS) * z, z, 0, 0, Math.floor(255 * Math.min(1, z * 2))];
		};
		const body = [];
		for (let i = 0; i < RINGS; i++) {
			for (let j = 0; j < SIDES; j++) {
				const [a, b, c, d] = [at(i, j), at(i, j + 1), at(i + 1, j), at(i + 1, j + 1)];
				body.push([a, b, c], [b, c, d]);
			}
		}
		tris(2, body);
	}
	// Smoke over it, blended, testing depth without writing it.
	f.state(3, ZTE | Z_READ | TME | FLAT | BILINEAR | FST | ABE | TCC | DST_READ | 512, 2);
	for (let k = 0; k < 60 * load; k++) {
		const s = 40 + rnd() * 90;
		sprite(3, Math.floor(rnd() * (W - s)), Math.floor(rnd() * (H - s)), Math.floor(s), Math.floor(s), Math.floor((0.2 + rnd() * 0.7) * 0xefffff), 0x30808080);
	}
	// The status bar: nearest sprites, one texel a pixel.
	f.state(4, TME | FLAT | FST | ABE | TCC | DST_READ, 3);
	for (let k = 0; k < 80; k++) sprite(4, 16 + (k % 40) * 15, 400 + 18 * Math.floor(k / 40), 14, 16, 0, 0x80808080, [(k * 16) & 240, 32]);
	f.begin(OP.SCANOUT);
	f.put(1, PSMCT32, FBP, W / 64, 0, 0, W, H, 0, ...new Array(16).fill(0));
	f.end();
	return { setup: setup.words(), frame: f.words(), prims, pixels: Math.round(pixels) };
}

const median = (a) => [...a].sort((x, y) => x - y)[a.length >> 1];

// opts: frames (measured), load (1: as above), canvas (shown on it as it
// runs), base and shaders as GsGpu.make's, device, onProgress(done, of).
export async function gsBench(opts = {}) {
	const frames = opts.frames ?? 60;
	const g = await GsGpu.make({ timestamps: true, ...opts });
	const h = heavyFrame(opts.load ?? 1);
	g.exec(h.setup);
	g.submit();
	const done = () => g.device.queue.onSubmittedWorkDone();
	// Its pipelines compile over the first frames; then the times count.
	for (let i = 0; i < 6; i++) {
		g.exec(h.frame);
		g.submit();
		await done();
		await g.settled();
	}
	const before = { ...g.stats };
	if (g.times) g.times.ms.length = 0;
	const each = [], cpu = [];
	const AHEAD = 2; // frames on their way, as the player keeps them
	const queue = [];
	const t0 = performance.now();
	let last = t0;
	for (let i = 0; i < frames; i++) {
		const t = performance.now();
		g.exec(h.frame);
		if (opts.canvas) g.present();
		else g.submit();
		cpu.push(performance.now() - t);
		queue.push(done().then(() => {
			const now = performance.now();
			each.push(now - last);
			last = now;
		}));
		if (queue.length >= AHEAD) await queue.shift();
		opts.onProgress?.(i + 1, frames);
	}
	await Promise.all(queue);
	const total = performance.now() - t0;
	await new Promise((r) => setTimeout(r, 50)); // the last timestamps' readback
	if (g.error) throw g.error;
	const stamps = g.times?.ms.filter((x) => x > 0) ?? [];
	const throughput = total / frames;
	const per = (k) => (g.stats[k] - before[k]) / frames;
	const sorted = [...each].sort((a, b) => a - b);
	return {
		ms: stamps.length > 0 ? median(stamps) : throughput,
		method: stamps.length > 0 ? "timestamp" : "throughput",
		frameMs: throughput,
		p95Ms: sorted[Math.floor(sorted.length * 0.95)],
		cpuMs: median(cpu),
		frames,
		prims: h.prims,
		pixels: h.pixels,
		dispatches: per("dispatches"),
		specialised: per("special") / Math.max(per("batches"), 1),
		soft: g.soft,
		software: /swiftshader|llvmpipe|software/i.test(`${g.info?.architecture} ${g.info?.description} ${g.info?.vendor}`),
		adapter: [g.info?.vendor, g.info?.architecture, g.info?.description].filter(Boolean).join(" "),
	};
}
