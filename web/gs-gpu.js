// The GS on WebGPU: runs the command stream ps2/gs writes (STATE, CLUT,
// DRAW, UPLOAD, COPY, READBACK, SCANOUT) with local memory in a storage
// buffer, every word as the software GS leaves it (ps2/gs/draw.odin).
//
// How a frame runs, for a GPU that draws in tiles and starts slowly:
// - Primitives gather in a batch, across state changes, while none reads or
//   writes a word another of the batch writes other than at its own pixel
//   (Batch, `hazards` below). A batch is one compute dispatch.
// - The CPU bins a batch to 16x16 tiles, each a workgroup that loads its
//   pixels, runs its primitives in order and stores the pixels once
//   (gs-gpu-raster.wgsl).
// - Uploads that miss the open batch's pages run ahead of it, so a texture
//   streamed between draws does not end the batch.
// - A batch's pipeline has every field its states agree on compiled in
//   (SPEC); it is compiled in the background while the generic pipeline
//   draws, with the same result.
// - Everything goes to the GPU in one submit a frame, or before a readback.
//
// Core WebGPU at its default limits: 5 bindings, 4 storage buffers.

export const OP = { PAD: 0, STATE: 1, CLUT: 2, DRAW: 3, UPLOAD: 4, READBACK: 5, SCANOUT: 6, FRAME: 7, COPY: 8 };
export const VRAM_WORDS = 1 << 20;
export const SCREEN_W = 640;
export const SCREEN_H = 512;
const PAGES = 512;
const STATE_WORDS = 64;
const TILE = 16;

const SHADERS = ["core", "pixel", "raster", "serial", "ordered", "mem", "probe", "show"];

// The state's fields a pipeline may have compiled in: word (0: gA, 1: gB),
// shift and width. gs-gpu-pixel.wgsl reads each as F_<name>().
const SPEC = {
	FPSM: [0, 0, 3], // 0 32-bit, 1 24, 2 16, 3 16S; + 4 for a Z format
	ZPSM: [0, 3, 3], // 0 Z32, 1 Z24, 2 Z16, 3 Z16S, 4 none
	ZTST: [0, 6, 2], // 0 no test, 1 GEQUAL, 2 GREATER
	ZWR: [0, 8, 1],
	ATE: [0, 9, 1],
	ATST: [0, 10, 3],
	AFAIL: [0, 13, 2],
	DATE: [0, 15, 1],
	DATM: [0, 16, 1],
	ABE: [0, 17, 1],
	PABE: [0, 18, 1],
	FBA: [0, 19, 1],
	CLAMP: [0, 20, 1],
	FMSK: [0, 21, 1],
	BA: [0, 22, 2],
	BB: [0, 24, 2],
	BC: [0, 26, 2],
	BD: [0, 28, 2],
	TME: [1, 0, 1],
	TPSM: [1, 1, 4], // CT32 CT24 CT16 CT16S T8 T4 T8H T4HL T4HH, 9 others
	TFX: [1, 5, 2],
	TCC: [1, 7, 1],
	CPSM: [1, 8, 1],
	AEM: [1, 9, 1],
	WMS: [1, 10, 2],
	WMT: [1, 12, 2],
	FST: [1, 14, 1],
	FLAT: [1, 15, 1],
	BILINEAR: [1, 16, 1],
	MMIN: [1, 17, 3],
	LCM: [1, 20, 1],
	FGE: [1, 21, 1],
	SCAN: [1, 22, 2],
};
const ZPSM_SHIFT = 3;
const Z_NONE = 4;
const TPSM_CLASS = { 0x00: 0, 0x01: 1, 0x02: 2, 0x0a: 3, 0x13: 4, 0x14: 5, 0x1b: 6, 0x24: 7, 0x2c: 8 };
const FPSM_CLASS = { 0x00: 0, 0x01: 1, 0x02: 2, 0x0a: 3, 0x30: 4, 0x31: 5, 0x32: 6, 0x3a: 7 };
const ZPSM_CLASS = { 0x30: 0, 0x31: 1, 0x32: 2, 0x3a: 3 };

// STATE words (S[i]) and flags this file reads by name.
const F_IIP = 1, F_TME = 2, F_FGE = 4, F_ABE = 8, F_FST = 16, F_ATE = 32, F_DATE = 64, F_DATM = 128;
const F_PABE = 1 << 10, F_FBA = 1 << 11, F_COLCLAMP = 1 << 12, F_DST_READ = 1 << 13, F_Z_READ = 1 << 14, F_Z_WRITE = 1 << 15;
const F_TCC = 1 << 16, F_BILINEAR = 1 << 17, F_FLAT = 1 << 18, F_AEM = 1 << 19, F_LCM = 1 << 20;

// The largest sprite whose texels are followed one by one (wordFits).
const WORD_PIXELS = 4096;

const P_TRI = 1, P_SPRITE = 2, P_FLAT = 4, P_Z0 = 8;
const TRI_WORDS = 40, SPRITE_WORDS = 20, POINT_WORDS = 12;

// The bits of a 32-bit word a format holds: 1 the low 24, 2 the high 8.
// A T8H texture in a 24-bit buffer's spare byte is no hazard.
const LOW = 1, HIGH = 2;
function channels(psm) {
	if (psm === 0x1b || psm === 0x24 || psm === 0x2c) return HIGH;
	if (psm === 0x01 || psm === 0x31) return LOW;
	return LOW | HIGH;
}

// ---------------------------------------------------- blocks of a rectangle

const bit = (v, i, j) => ((v >> i) & 1) << j;

// A format's block size in pixels (log2), pages across per bw unit, and a
// block's number in its page from its place there.
function layout(psm) {
	const z = (psm & 0x30) === 0x30 ? 24 : 0;
	switch (psm) {
		case 0x02: case 0x32:
			return { bx: 4, by: 3, px: 6, py: 6, half: 0, num: (x, y) => (bit(y, 0, 0) | bit(x, 0, 1) | bit(y, 1, 2) | bit(x, 1, 3) | bit(y, 2, 4)) ^ z };
		case 0x0a: case 0x3a:
			return { bx: 4, by: 3, px: 6, py: 6, half: 0, num: (x, y) => (bit(y, 0, 0) | bit(x, 0, 1) | bit(y, 2, 2) | bit(y, 1, 3) | bit(x, 1, 4)) ^ z };
		case 0x13:
			return { bx: 4, by: 4, px: 7, py: 6, half: 1, num: (x, y) => bit(x, 0, 0) | bit(y, 0, 1) | bit(x, 1, 2) | bit(y, 1, 3) | bit(x, 2, 4) };
		case 0x14:
			return { bx: 5, by: 4, px: 7, py: 7, half: 1, num: (x, y) => bit(y, 0, 0) | bit(x, 0, 1) | bit(y, 1, 2) | bit(x, 1, 3) | bit(y, 2, 4) };
	}
	return { bx: 3, by: 3, px: 6, py: 5, half: 0, num: (x, y) => (bit(x, 0, 0) | bit(y, 0, 1) | bit(x, 1, 2) | bit(y, 1, 3) | bit(x, 2, 4)) ^ z };
}
const LAYOUTS = new Map([0x00, 0x01, 0x02, 0x0a, 0x13, 0x14, 0x1b, 0x24, 0x2c, 0x30, 0x31, 0x32, 0x3a].map((p) => [p, layout(p)]));

// Sets the bits (a word a page) of the blocks holding pixels x0..x1, y0..y1
// inclusive of a buffer. Blocks past local memory's end wrap.
function rectBlocks(bits, psm, bp, bw, x0, y0, x1, y1) {
	const l = LAYOUTS.get(psm);
	if (!l) return;
	const cx = (1 << (l.px - l.bx)) - 1, cy = (1 << (l.py - l.by)) - 1;
	const w = bw >> l.half;
	for (let y = y0 >> l.by; y <= y1 >> l.by; y++) {
		const row = bp + (y >> (l.py - l.by)) * w * 32;
		for (let x = x0 >> l.bx; x <= x1 >> l.bx; x++) {
			const b = (row + (x >> (l.px - l.bx)) * 32 + l.num(x & cx, y & cy)) & 16383;
			bits[b >> 5] |= 1 << (b & 31);
		}
	}
}

// Where each pixel of a format's page lies in it, for the word tracking:
// units of 4 << `up` to a word (`up` 0 words, 1 halves, 2 bytes, 3 nibbles),
// as gs-gpu-core.wgsl's addr32, addr16, addr8 and addr4 place them.
const PLACES = new Map();
function places(psm) {
	let t = PLACES.get(psm);
	if (t) return t;
	const l = LAYOUTS.get(psm);
	const high = channels(psm) === HIGH;
	const up = psm === 0x13 ? 2 : psm === 0x14 ? 3 : l.by === 3 && l.bx === 4 ? 1 : 0;
	const col = [
		(x, y) => bit(x, 0, 0) | bit(y, 0, 1) | bit(x, 1, 2) | bit(x, 2, 3) | bit(y, 1, 4) | bit(y, 2, 5),
		(x, y) => bit(x, 3, 0) | bit(x, 0, 1) | bit(y, 0, 2) | bit(x, 1, 3) | bit(x, 2, 4) | bit(y, 1, 5) | bit(y, 2, 6),
		(x, y) => bit(y, 1, 0) | bit(x, 3, 1) | bit(x, 0, 2) | bit(y, 0, 3) | bit(x, 1, 4) | bit((x >> 2) ^ (y >> 1) ^ (y >> 2), 0, 5) | ((y & 12) << 4),
		(x, y) => bit(y, 1, 0) | bit(x, 3, 1) | bit(x, 4, 2) | bit(x, 0, 3) | bit(y, 0, 4) | bit(x, 1, 5) | bit((x >> 2) ^ (y >> 1) ^ (y >> 2), 0, 6) | ((y & 12) << 5),
	][up];
	const w = 1 << l.px, h = 1 << l.py;
	const word = new Uint16Array(w * h), bytes = new Uint8Array(w * h);
	for (let y = 0; y < h; y++) {
		for (let x = 0; x < w; x++) {
			const u = (l.num((x >> l.bx), (y >> l.by)) << (6 + up)) + col(x, y);
			word[(y << l.px) | x] = u >> up;
			bytes[(y << l.px) | x] = high ? 8 : up === 0 ? (channels(psm) === LOW ? 7 : 15) : up === 1 ? 3 << ((u & 1) * 2) : 1 << (up === 2 ? u & 3 : (u & 7) >> 1);
		}
	}
	t = { word, bytes, px: l.px, py: l.py, half: l.half };
	PLACES.set(psm, t);
	return t;
}

// The texels an axis's wrap can reach from lo..hi (before the wrap) at
// level n, as [first, last]: gs-gpu-pixel.wgsl's wrap.
function wrapSpan(mode, size, mn, mx, n, lo, hi) {
	const s = Math.max(size >> n, 1);
	switch (mode) {
		case 0: return lo >= 0 && hi < s ? [lo, hi] : [0, s - 1];
		case 1: return [Math.min(Math.max(lo, 0), s - 1), Math.min(Math.max(hi, 0), s - 1)];
		case 2: {
			const a = mn >> n, b = mx >> n;
			return [Math.min(Math.max(lo, a), b), Math.min(Math.max(hi, a), b)];
		}
	}
	return [mx, mx | mn];
}

// One texel coordinate at level 0: gs-gpu-pixel.wgsl's wrap.
function wrapOne(i, mode, size, mn, mx) {
	switch (mode) {
		case 0: return i & (Math.max(size, 1) - 1);
		case 1: return Math.min(Math.max(i, 0), Math.max(size, 1) - 1);
		case 2: return Math.min(Math.max(i, mn), mx);
	}
	return (i & mn) | mx;
}

// Which filters a state's samples of level 0 may take: MMAG's, or MMIN's.
function filters(st) {
	const mmin = st.s[39];
	const flat = (st.flags & F_FLAT) !== 0;
	const down = !flat && (mmin === 1 || mmin >= 4);
	return {
		near: (st.flags & F_BILINEAR) === 0 || (!flat && !down),
		bil: (st.flags & F_BILINEAR) !== 0 || down,
	};
}

// ------------------------------------------------------------------- state

const f64 = new Float64Array(1);
const f64w = new Uint32Array(f64.buffer);
const f32 = new Float32Array(4);
const f32w = new Uint32Array(f32.buffer);
const fround = Math.fround;

// A STATE slot: the producer's words with the packed fields in words 62 and
// 63, and what the batching asks of it.
class State {
	constructor() {
		this.s = new Uint32Array(STATE_WORDS);
		this.i = new Int32Array(this.s.buffer);
		this.epoch = -1; // the submission whose arena holds it, at `at`
		this.at = 0;
		this.batch = -1; // the batch its texture is registered in
	}

	// The state as it is, whatever its slot is set to later.
	kept() {
		return (this.copy ??= Object.assign(Object.create(State.prototype), this, { s: this.s.slice() }));
	}

	set(words, at) {
		const s = this.s;
		s.set(words.subarray(at, at + STATE_WORDS));
		this.epoch = -1;
		this.batch = -1;
		this.copy = null;
		const f = s[0];
		this.flags = f;
		this.fbp = s[1];
		this.fbw = s[2];
		this.zbp = s[6];
		const fc = FPSM_CLASS[s[3]];
		const fb24 = fc === 1 || fc === 5;
		const zte = (f & 256) !== 0;
		const ztst = zte && s[15] >= 2 ? s[15] - 1 : 0;
		const zwr = zte && (f & F_Z_WRITE) !== 0;
		const zc = ztst !== 0 || zwr ? ZPSM_CLASS[s[7]] ?? Z_NONE : Z_NONE;
		this.usesZ = ztst !== 0 || zwr;
		this.zWrite = zwr && zc !== Z_NONE;
		this.odd = fc === undefined || (this.usesZ && zc === Z_NONE) || (s[1] & 31) !== 0 || (s[6] & 31) !== 0;
		const fmsk = fb24 ? s[5] & 0xffffff : (fc & 2) !== 0 ? s[5] & 0xffff : s[5];
		const ate = (f & F_ATE) !== 0 && s[12] !== 1;
		const sel = (v) => Math.min(v, 2);
		let abe = (f & F_ABE) !== 0;
		const [ba, bb, bc, bd] = [sel(s[16]), sel(s[17]), sel(s[18]), sel(s[19])];
		if (ba === bb && bd === 0) abe = false; // Cs as it is
		const v = {
			FPSM: fc ?? 2,
			ZPSM: zc,
			ZTST: ztst,
			ZWR: +zwr,
			ATE: +ate,
			ATST: ate ? s[12] : 0,
			AFAIL: ate ? s[14] : 0,
			DATE: +((f & F_DATE) !== 0),
			DATM: +((f & F_DATE) !== 0 && (f & F_DATM) !== 0),
			ABE: +abe,
			PABE: +(abe && (f & F_PABE) !== 0),
			FBA: +((f & F_FBA) !== 0 && !fb24),
			CLAMP: +(!abe || (f & F_COLCLAMP) !== 0),
			FMSK: +(fmsk !== 0),
			BA: abe ? ba : 0,
			BB: abe ? bb : 0,
			BC: abe ? bc : 0,
			BD: abe ? bd : 0,
			FGE: +((f & F_FGE) !== 0),
			SCAN: s[21] >= 2 ? s[21] : 0,
		};
		this.tme = (f & F_TME) !== 0;
		this.needF = fb24 || v.FMSK !== 0 || (f & F_DST_READ) !== 0;
		// The channels a frame write changes.
		this.fchan = fb24 ? LOW : fc === 0 || fc === 4 ? (s[5] >>> 24 !== 0xff ? HIGH : 0) | ((s[5] & 0xffffff) !== 0xffffff ? LOW : 0) : LOW | HIGH;
		this.zchan = !this.zWrite ? 0 : zc === 1 ? LOW : LOW | HIGH;
		this.fine = this.tme && s[61] !== 0;
		// The bytes of a pixel's word a frame write changes, for wordFits.
		this.fbytes = (fc & 2) !== 0 ? 15 : [0, 8, 16, 24].reduce((m, b, i) => m | (((s[5] >>> b) & 255) !== 255 ? 1 << i : 0), 0) & (fb24 ? 7 : 15);
		if (this.tme) {
			const tc = TPSM_CLASS[s[24]] ?? 9;
			const c16 = tc >= 4 && s[28] !== 0;
			const flat = (f & F_FLAT) !== 0;
			this.indexed = tc >= 4;
			this.levels = flat || s[39] < 2 || s[39] > 5 ? 0 : s[38];
			this.tchan = channels(s[24]);
			this.texKey = undefined;
			Object.assign(v, {
				TME: 1,
				TPSM: tc,
				TFX: s[27],
				TCC: +((f & F_TCC) !== 0),
				CPSM: +c16,
				AEM: +((f & F_AEM) !== 0 && (c16 || (tc >= 1 && tc <= 3))),
				WMS: s[30],
				WMT: s[31],
				FST: +((f & F_FST) !== 0),
				FLAT: +flat,
				BILINEAR: +((f & F_BILINEAR) !== 0),
				MMIN: flat ? 0 : s[39],
				LCM: +(!flat && (f & F_LCM) !== 0),
			});
		}
		const w = [0, 0];
		for (const k in v) w[SPEC[k][0]] |= v[k] << SPEC[k][1];
		s[62] = w[0];
		s[63] = w[1];
		this.a = w[0];
		this.b = w[1];
	}
}

// ---------------------------------------------------------------- pipelines

// The WGSL prelude of a batch's fields: `diff` has the bits its states
// disagree on. A field that differs is read from the state.
function prelude(k) {
	const out = [
		`const SOFT = ${k.soft};`,
		`const BIGTRI = ${k.big};`,
		`const HAS_TRI = ${k.tri};`,
		`const SNAP = ${k.snap};`,
		`const ORDERED = ${k.ordered ?? false};`,
	];
	for (const name in SPEC) {
		const [w, sh, n] = SPEC[name];
		const m = (1 << n) - 1;
		const batchwide = name === "FPSM" || name === "ZPSM";
		const src = batchwide ? "U.a" : w ? "gB" : "gA";
		const v = [k.a, k.b][w], d = [k.da, k.db][w];
		const e = k.generic || ((d >> sh) & m) !== 0 ? `(${src} >> ${sh}u) & ${m}u` : `${(v >> sh) & m}u`;
		out.push(`fn F_${name}() -> u32 {return ${e};}`);
	}
	out.push(`fn F_FB32() -> u32 {return u32((F_FPSM() & 2u) == 0u);}`);
	out.push(`fn F_FB24() -> u32 {return u32((F_FPSM() & 3u) == 1u);}`);
	out.push(`fn NEEDF() -> bool {return ${k.generic ? "(U.b & 1u) != 0u" : k.needF};}`);
	out.push(`fn NEEDZ() -> bool {return ${k.generic ? "(U.b & 2u) != 0u" : k.needZ};}`);
	return out.join("\n") + "\n";
}

const GENERIC = { generic: true, big: true, tri: true };

// The GPU's time in each submission's compute passes, where the device has
// timestamps: `ms` holds the last ones read back, one a submission. A
// submission of more than MAX_PASSES passes, or one made while every
// readback buffer is in use, is not timed.
const MAX_PASSES = 32;
class PassTimes {
	constructor(device) {
		this.device = device;
		this.set = device.createQuerySet({ type: "timestamp", count: MAX_PASSES * 2 });
		this.out = device.createBuffer({ size: MAX_PASSES * 16, usage: GPUBufferUsage.QUERY_RESOLVE | GPUBufferUsage.COPY_SRC });
		this.free = Array.from({ length: 4 }, () => device.createBuffer({ size: MAX_PASSES * 16, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST }));
		this.ms = [];
	}

	start() {
		this.n = 0;
		this.back = this.free.pop();
		return this.back ? this : undefined;
	}

	next() {
		const i = this.n++;
		if (i >= MAX_PASSES) return undefined;
		return { timestampWrites: { querySet: this.set, beginningOfPassWriteIndex: 2 * i, endOfPassWriteIndex: 2 * i + 1 } };
	}

	end(enc) {
		if (this.n === 0 || this.n > MAX_PASSES) return;
		enc.resolveQuerySet(this.set, 0, 2 * this.n, this.out, 0);
		enc.copyBufferToBuffer(this.out, 0, this.back, 0, 16 * this.n);
	}

	collect() {
		const { back, n } = this;
		if (n === 0 || n > MAX_PASSES) return void this.free.push(back);
		back.mapAsync(GPUMapMode.READ).then(() => {
			const t = new BigInt64Array(back.getMappedRange());
			let ns = 0n;
			for (let i = 0; i < n; i++) ns += t[2 * i + 1] - t[2 * i];
			back.unmap();
			this.free.push(back);
			this.ms.push(Number(ns) / 1e6);
			if (this.ms.length > 1024) this.ms.shift();
		}, () => {});
	}
}

// ------------------------------------------------------------------- GsGpu

const ARENA_WORDS = 1 << 22; // 16 MiB: a submission's records, at most
// Pixels ordered() schedules at once, two words each.
const ORDER_PIXELS = 1 << 17;
const ARENA_SLACK = (1 << 17) + 2 * ORDER_PIXELS; // room a primitive and a flush can take
const MAX_TARGETS = 8;
const UNIFORM_STEP = 256;
const UNIFORMS = 4096; // dispatches a submission, at most
// Pixels a serial dispatch draws, at most, so none runs long.
const SERIAL_PIXELS = 1 << 14;
// A pipeline is compiled once its key has drawn this many batches.
const WARM = 3;
const MAX_PIPELINES = 256;
const MAX_COMPILING = 2;

export class GsGpu {
	// opts: device (else one is requested), base (where the .wgsl files lie,
	// a URL) or shaders ({name: text}), canvas (an OffscreenCanvas to show
	// SCANOUTs on), specialize ("async", "sync" or "off"), soft (true:
	// integer f32 arithmetic whatever the probe says), feedback ("exact", or
	// "fast": a primitive of more than fastPixels pixels that would run
	// serially runs in parallel, and what it samples of its own writes is
	// what they replaced; one whose frame overlaps its own depth buffer may
	// leave either's words), onError.
	static async make(opts = {}) {
		let device = opts.device;
		let info = opts.info;
		if (!device) {
			const adapter = await globalThis.navigator?.gpu?.requestAdapter({ powerPreference: "high-performance" });
			if (!adapter) throw new Error("WebGPU is not available");
			info = adapter.info;
			const timestamps = opts.timestamps && adapter.features.has("timestamp-query");
			device = await adapter.requestDevice({ requiredFeatures: timestamps ? ["timestamp-query"] : [] });
		}
		const l = device.limits;
		if (l.maxComputeInvocationsPerWorkgroup < 256 || l.maxComputeWorkgroupSizeX < 64 || l.maxStorageBuffersPerShaderStage < 4) {
			throw new Error("WebGPU: this device's limits are below the GS's needs");
		}
		const shaders = opts.shaders ?? Object.fromEntries(await Promise.all(SHADERS.map(async (n) => {
			const r = await fetch(new URL(`gs-gpu-${n}.wgsl`, opts.base ?? import.meta.url));
			if (!r.ok) throw new Error(`gs-gpu-${n}.wgsl: HTTP ${r.status}`);
			return [n, await r.text()];
		})));
		const g = new GsGpu(device, shaders, opts);
		g.info = info;
		await g.init();
		return g;
	}

	constructor(device, shaders, opts) {
		this.device = device;
		this.shaders = shaders;
		this.opts = opts;
		this.fastPixels = opts.fastPixels ?? 2048;
		this.lost = false;
		this.error = null;
		const die = (e) => {
			this.error ??= e;
			opts.onError?.(e);
		};
		device.lost.then((i) => {
			this.lost = true;
			if (i.reason !== "destroyed") die(new Error(`WebGPU device lost: ${i.message}`));
		});
		device.addEventListener("uncapturederror", (e) => die(new Error(`WebGPU: ${e.error.message}`)));

		// The arena: every record of a submission, written whole at submit.
		this.words = new Uint32Array(ARENA_WORDS);
		this.ints = new Int32Array(this.words.buffer);
		this.floats = new Float32Array(this.words.buffer);
		this.at = 0;
		this.epoch = 0;
		this.uniforms = new Uint32Array((UNIFORMS * UNIFORM_STEP) / 4);
		this.nUniform = 0;
		this.cmds = [];

		this.states = Array.from({ length: 64 }, () => new State());
		this.cluts = Array.from({ length: 16 }, () => ({ w: new Uint32Array(512), epoch: -1, at: 0 }));
		this.v = new Int32Array(30); // a primitive's vertices, as the stream's words
		this.vf = new Float32Array(this.v.buffer);
		this.vu = new Uint32Array(this.v.buffer);

		// The open batch.
		this.batchNo = 0;
		this.pageId = new Int32Array(PAGES); // who draws in a page (pageIds)
		this.pageW = new Uint8Array(PAGES); // channels written
		this.readBits = new Uint32Array(PAGES); // blocks sampled, a word a page
		this.readChan = new Uint8Array(PAGES);
		this.fineBits = new Uint32Array(PAGES);
		// For wordFits: the batch that last wrote each word << 4 | the bytes.
		this.stamps = new Uint32Array(VRAM_WORDS);
		this.us = new Int32Array(3 * 2048);
		this.vs = new Int32Array(3 * 2048);
		this.targets = [];
		this.nPrims = 0;
		this.pairs = new Uint32Array(1 << 16); // tile, primitive
		this.nPairs = 0;
		this.tileCount = new Int32Array(MAX_TARGETS << 14);
		this.tilesUsed = new Uint32Array(MAX_TARGETS << 14);
		this.uploads = []; // the arena offsets of blocks to store ahead of it
		this.uploadGroups = [];
		this.uploadBits = new Uint32Array(PAGES);
		this.serialList = [];
		this.serialPixels = 0;
		this.batchReset();

		this.texSets = new Map();
		this.pipes = new Map();
		this.compiling = 0;
		this.screenAt = 0; // which half of `screen` holds the last picture
		this.shown = null;
		this.unknownOps = new Set();
		this.stats = { batches: 0, prims: 0, pairs: 0, dispatches: 0, serial: 0, ordered: 0, steps: 0, snaps: 0, uploads: 0, submits: 0, special: 0, own: 0 };
	}

	async init() {
		const d = this.device;
		const S = GPUBufferUsage.STORAGE, D = GPUBufferUsage.COPY_DST, C = GPUBufferUsage.COPY_SRC;
		this.vram = d.createBuffer({ size: VRAM_WORDS * 4, usage: S | D | C });
		this.snap = d.createBuffer({ size: VRAM_WORDS * 4, usage: S | D });
		this.arena = d.createBuffer({ size: ARENA_WORDS * 4, usage: S | D });
		this.uniform = d.createBuffer({ size: this.uniforms.byteLength, usage: GPUBufferUsage.UNIFORM | D });
		this.screen = d.createBuffer({ size: SCREEN_W * SCREEN_H * 4 * 2, usage: S | D | C });
		const entry = (binding, type, extra) => ({ binding, visibility: GPUShaderStage.COMPUTE, buffer: { type, ...extra } });
		this.layout = d.createBindGroupLayout({
			entries: [
				entry(0, "storage"), entry(1, "read-only-storage"), entry(2, "uniform", { hasDynamicOffset: true, minBindingSize: 96 }),
				entry(3, "storage"), entry(4, "read-only-storage"),
			],
		});
		this.pipeLayout = d.createPipelineLayout({ bindGroupLayouts: [this.layout] });
		this.group = d.createBindGroup({
			layout: this.layout,
			entries: [
				{ binding: 0, resource: { buffer: this.vram } },
				{ binding: 1, resource: { buffer: this.arena } },
				{ binding: 2, resource: { buffer: this.uniform, size: 96 } },
				{ binding: 3, resource: { buffer: this.screen } },
				{ binding: 4, resource: { buffer: this.snap } },
			],
		});
		this.soft = false;
		await this.probe();
		if (this.opts.soft) this.soft = true;
		const mem = this.module(`const SOFT = false;\n${this.shaders.core}${this.shaders.mem}`);
		const [upload, copy, scanout, raster, snap, serial, ordered] = await Promise.all([
			this.pipeline(mem, "upload"), this.pipeline(mem, "copy"), this.pipeline(mem, "scanout"),
			this.compile({ ...GENERIC, soft: this.soft, snap: false }, "raster"),
			this.compile({ ...GENERIC, soft: this.soft, snap: true }, "raster"),
			this.compile({ ...GENERIC, soft: this.soft, snap: false }, "serial"),
			this.compile({ ...GENERIC, soft: this.soft, snap: true, ordered: true }, "ordered"),
		]);
		this.fixed = { upload, copy, scanout, raster, snap, serial, ordered };
		if (this.opts.canvas) await this.attach(this.opts.canvas);
		if (this.opts.timestamps && d.features.has("timestamp-query")) this.times = new PassTimes(d);
	}

	// Resolves once no pipeline is being compiled.
	async settled() {
		while (this.compiling > 0) await new Promise((r) => setTimeout(r, 5));
	}

	module(code) {
		return this.device.createShaderModule({ code });
	}

	pipeline(module, entryPoint) {
		return this.device.createComputePipelineAsync({ layout: this.pipeLayout, compute: { module, entryPoint } });
	}

	compile(key, entry) {
		const s = this.shaders;
		return this.pipeline(this.module(prelude(key) + s.core + s.pixel + s[entry]), entry);
	}

	// Checks the device's f32 products, sums and the corrected quotient
	// against JavaScript's, which round as the software GS's do. Any
	// difference turns the integer versions on; those failing too is an
	// error, as nothing then draws what the software GS does.
	async probe() {
		const n = 4096;
		const w = this.words, f = this.floats;
		let seed = 0x12345678;
		const rnd = () => {
			seed ^= seed << 13;
			seed ^= seed >>> 17;
			seed ^= seed << 5;
			return seed >>> 0;
		};
		for (let i = 0; i < n * 3; i++) {
			// Magnitudes from 2^-16 to 2^15, a quarter of them few-bit numbers.
			w[i] = (rnd() & 0x807fffff) | ((111 + (rnd() % 32)) << 23);
			if (rnd() % 4 === 0) w[i] &= 0xfff80000;
		}
		const want = new Float32Array(n * 8);
		for (let i = 0; i < n; i++) {
			const a = f[i * 3], b = f[i * 3 + 1], c = f[i * 3 + 2];
			const p = fround(a * b);
			want.set([p, a + c, a / b, p + c, p, a + c, Math.floor(fround(a - b)), p + c], i * 8);
		}
		const pipe = await this.pipeline(this.module(`const SOFT = false;\n${this.shaders.core}${this.shaders.probe}`), "probe");
		this.at = n * 3;
		this.dispatch(pipe, n / 64, 0, n);
		const got = await this.read(this.screen, 0, n * 32, () => this.submit());
		const g = new Uint32Array(got), x = new Uint32Array(want.buffer);
		const bad = new Array(8).fill(0);
		for (let i = 0; i < g.length; i++) bad[i & 7] += +(g[i] !== x[i]);
		this.probed = { pairs: n, mul: bad[0], add: bad[1], div: bad[2], muladd: bad[3], softMul: bad[4], softAdd: bad[5], floor: bad[6], softMulAdd: bad[7] };
		this.soft = bad[0] + bad[1] + bad[3] !== 0;
		if (bad[2] + bad[6] + (this.soft ? bad[4] + bad[5] + bad[7] : 0) !== 0) {
			throw new Error(`WebGPU: this device's arithmetic is not the GS's: ${JSON.stringify(this.probed)}`);
		}
	}

	// ------------------------------------------------------------- recording

	// Records a dispatch of n workgroups: U.first, U.count, U.a, U.b, and v.
	dispatch(pipe, n, first, count, a = 0, b = 0, y0 = 0, y1 = 0, v = null, ny = 1) {
		if (this.nUniform === UNIFORMS) this.send();
		const o = (this.nUniform * UNIFORM_STEP) / 4;
		const u = this.uniforms;
		u[o] = first;
		u[o + 1] = count;
		u[o + 2] = 0;
		u[o + 3] = y0;
		u[o + 4] = y1;
		u[o + 5] = a;
		u[o + 6] = b;
		if (v) u.set(v, o + 8);
		this.cmds.push(pipe, n, ny, this.nUniform * UNIFORM_STEP);
		this.nUniform++;
		this.stats.dispatches++;
	}

	// Sends everything recorded to the GPU. extra(encoder): commands to
	// follow it.
	submit(extra) {
		this.flush();
		if (this.cmds.length === 0 && !extra) return;
		this.send(extra);
		this.at = 0;
		this.epoch++;
	}

	// The same, but the arena's records stay for what follows.
	send(extra) {
		const d = this.device;
		const q = d.queue;
		if (this.at > 0) q.writeBuffer(this.arena, 0, this.words, 0, this.at);
		if (this.nUniform > 0) q.writeBuffer(this.uniform, 0, this.uniforms, 0, (this.nUniform * UNIFORM_STEP) / 4);
		const enc = d.createCommandEncoder();
		const times = this.times?.start();
		let pass = null;
		let last = null;
		const c = this.cmds;
		for (let i = 0; i < c.length; i += 4) {
			if (c[i] === null) { // pages to the snapshot
				pass?.end();
				pass = last = null;
				for (const [from, n] of c[i + 1]) enc.copyBufferToBuffer(this.vram, from * 8192, this.snap, from * 8192, n * 8192);
				continue;
			}
			pass ??= enc.beginComputePass(times?.next());
			if (c[i] !== last) pass.setPipeline((last = c[i]));
			pass.setBindGroup(0, this.group, [c[i + 3]]);
			pass.dispatchWorkgroups(c[i + 1], c[i + 2]);
		}
		pass?.end();
		extra?.(enc);
		times?.end(enc);
		q.submit([enc.finish()]);
		times?.collect();
		this.stats.submits++;
		this.cmds.length = 0;
		this.nUniform = 0;
	}

	// The room one more primitive or record needs, plus the lists of a flush.
	room(words) {
		if (this.at + this.nPairs * 5 + this.uploads.length + words + ARENA_SLACK > ARENA_WORDS || this.nUniform > UNIFORMS - 256) this.submit();
	}

	batchReset() {
		this.batchNo++;
		this.pageId.fill(0);
		this.pageW.fill(0);
		this.readBits.fill(0);
		this.readChan.fill(0);
		this.targets.length = 0;
		this.nPrims = 0;
		this.nPairs = 0;
		this.a = this.b = this.da = this.db = 0;
		this.fclass = this.zclass = -1;
		this.needF = this.needZ = this.big = this.tri = false;
		this.useSnap = false;
		this.wordy = false;
	}

	// Ends the open batch: its uploads, then its primitives, each tile's in
	// their order.
	flushBefore() {
		if (this.uploads.length > 0) {
			this.uploadGroups.push(this.uploads.length);
			let from = 0;
			for (const to of this.uploadGroups) {
				const first = this.at;
				for (let i = from; i < to; i++) this.words[this.at++] = this.uploads[i];
				if (to > from) this.dispatch(this.fixed.upload, to - from, first, to - from);
				from = to;
			}
			this.uploads.length = this.uploadGroups.length = 0;
			this.uploadBits.fill(0);
		}
		this.flushSerial();
	}

	flush() {
		this.flushBefore();
		if (this.nPrims === 0) return;
		const { words: w, tileCount: count, tilesUsed: used, pairs } = this;
		const np = this.nPairs;
		let n = 0;
		for (let i = 0; i < np; i += 2) {
			const t = pairs[i];
			if (count[t]++ === 0) used[n++] = t;
		}
		const first = this.at;
		let list = first + n * 4;
		for (let i = 0; i < n; i++) {
			const t = used[i];
			const r = first + i * 4;
			const g = this.targets[t >> 14];
			w[r] = (t & 127) | (((t >> 7) & 127) << 16);
			w[r + 1] = list;
			w[r + 2] = count[t];
			w[r + 3] = (g.fbp >> 5) | ((Math.max(g.zbp, 0) >> 5) << 9) | (g.fbw << 18);
			const c = count[t];
			count[t] = list; // where its next primitive goes
			list += c;
		}
		for (let i = 0; i < np; i += 2) w[count[pairs[i]]++] = pairs[i + 1];
		for (let i = 0; i < n; i++) count[used[i]] = 0;
		this.at = list;
		if (n === 0) return this.batchReset(); // triangles between the pixels
		if (this.wordy) {
			this.useSnap = true;
			this.snapPages(this.readBits);
		}
		if (this.useSnap) this.needF = true; // for the pixel's own word
		const zc = this.zclass < 0 ? Z_NONE : this.zclass;
		const a = (this.a & ~(7 << ZPSM_SHIFT)) | (zc << ZPSM_SHIFT);
		const key = {
			generic: false, a, b: this.b, da: this.da & ~0x3f, db: this.db,
			big: this.big, tri: this.tri, snap: this.useSnap, soft: this.soft, needF: this.needF, needZ: this.needZ,
		};
		this.dispatch(this.pick(key), n, first, n, a, +this.needF | (+this.needZ << 1));
		this.stats.batches++;
		this.stats.prims += this.nPrims;
		this.stats.pairs += np / 2;
		this.batchReset();
	}

	// The batch's pipeline: its own when compiled, else the generic one.
	pick(k) {
		const fallback = k.snap ? this.fixed.snap : this.fixed.raster;
		const mode = this.opts.specialize ?? "async";
		if (mode === "off") return fallback;
		const s = [k.a & ~k.da, k.b & ~k.db, k.da, k.db, +k.big | (+k.tri << 1) | (+k.snap << 2) | (+k.needF << 3) | (+k.needZ << 4)].join();
		let e = this.pipes.get(s);
		if (!e) {
			if (this.pipes.size >= MAX_PIPELINES * 4) this.pipes.clear();
			this.pipes.set(s, (e = { uses: 0, pipe: null, state: 0 }));
		}
		e.uses++;
		if (e.pipe) {
			this.stats.special++;
			return e.pipe;
		}
		if (mode === "sync") {
			const m = this.shaders;
			e.pipe = this.device.createComputePipeline({
				layout: this.pipeLayout,
				compute: { module: this.module(prelude(k) + m.core + m.pixel + m.raster), entryPoint: "raster" },
			});
			this.stats.special++;
			return e.pipe;
		}
		if (e.state === 0 && e.uses >= WARM && this.compiling < MAX_COMPILING) {
			e.state = 1;
			this.compiling++;
			this.compile(k, "raster").then((p) => (e.pipe = p), () => (e.state = 2)).finally(() => this.compiling--);
		}
		return fallback;
	}

	// Draws the listed primitives, whose pixels may reach each other's words,
	// as if one pixel after another: ordered() where the CPU can tell which
	// words each pixel touches, else one invocation.
	flushSerial() {
		const l = this.serialList;
		if (l.length === 0) return;
		this.serialList = [];
		this.serialPixels = 0;
		for (let i = 0; i < l.length; ) {
			let n = i;
			while (n < l.length && l[n].known) n++;
			if (n > i) this.ordered(l.slice(i, n));
			for (i = n; i < l.length && !l[i].known; i++) this.serially(l[i]);
		}
	}

	serially({ p, st, x0, x1, y0, y1 }) {
		const first = this.at;
		this.words[this.at++] = p;
		this.stats.serial += (x1 - x0 + 1) * (y1 - y0 + 1);
		const rows = Math.max(1, Math.floor(SERIAL_PIXELS / (x1 - x0 + 1)));
		for (let y = y0; y <= y1; y += rows) this.dispatch(this.fixed.serial, 1, first, 1, st.a, 0, y, Math.min(y + rows - 1, y1));
	}

	// Draws primitives pixel by pixel in the GS's order, as many pixels at once as
	// do not wait for each other. A pixel that touches a word an earlier one
	// writes goes in a later step than it; a texel nobody earlier wrote comes
	// from a copy of memory made first, so what overwrites it later need not
	// wait. Each step is a dispatch over its pixels: gs-gpu-ordered.wgsl.
	ordered(list) {
		this.order ??= { wrote: new Uint32Array(VRAM_WORDS), read: new Uint32Array(VRAM_WORDS), serial: 0, prim: new Uint32Array(ORDER_PIXELS), at: new Uint32Array(ORDER_PIXELS), step: new Uint16Array(ORDER_PIXELS), tex: new Int32Array(8), pages: new Uint32Array(PAGES) };
		const o = this.order;
		const { wrote, read, tex, pages } = o;
		const M = VRAM_WORDS - 1;
		const top = this.at;
		let n = 0, steps = 0, tag = 0;
		const begin = () => {
			// A word's step is its low 12 bits, with the run's number above.
			if (++o.serial === 1 << 20) {
				wrote.fill(0);
				read.fill(0);
				o.serial = 1;
			}
			tag = o.serial * 4096;
			n = steps = 0;
			pages.fill(0);
		};
		const end = () => {
			if (n === 0) return;
			if (this.at + 2 * n > ARENA_WORDS) {
				this.send(); // the lists after `top` are done with
				this.at = top;
			}
			this.snapPages(pages);
			const count = new Uint32Array(steps + 2), w = this.words;
			for (let i = 0; i < n; i++) count[o.step[i] + 1]++;
			for (let i = 1; i <= steps + 1; i++) count[i] += count[i - 1];
			const from = count.slice(), base = this.at;
			for (let i = 0; i < n; i++) {
				const k = base + 2 * count[o.step[i]]++;
				w[k] = o.prim[i];
				w[k + 1] = o.at[i];
			}
			this.at += 2 * n;
			for (let k = 1; k <= steps; k++) this.dispatch(this.fixed.ordered, Math.ceil((from[k + 1] - from[k]) / 64), base + 2 * from[k], from[k + 1] - from[k], list[0].st.a);
			this.stats.ordered += n;
			this.stats.steps += steps;
		};
		begin();
		for (const { p, st, kind, x0, y0, x1, y1 } of list) {
			const s = st.s;
			const F = places(s[3]), Z = st.usesZ ? places(s[7]) : null, T = st.tme ? places(s[24]) : null;
			const texels = this.texelsOf(st, p, kind, x0, y0);
			const scan = s[21] >= 2 ? s[21] - 2 : -1;
			for (let y = y0; y <= y1; y++) {
				if ((y & 1) === scan) continue;
				for (let x = x0; x <= x1; x++) {
					const taps = texels(x, y, tex);
					if (taps < 0) continue;
					if (n === ORDER_PIXELS || steps > 4000) {
						end();
						begin();
					}
					const f = (st.fbp * 64 + ((y >> F.py) * st.fbw + (x >> F.px)) * 2048 + F.word[((y & ((1 << F.py) - 1)) << F.px) | (x & 63)]) & M;
					const z = Z === null ? -1 : (st.zbp * 64 + ((y >> Z.py) * st.fbw + (x >> Z.px)) * 2048 + Z.word[((y & ((1 << Z.py) - 1)) << Z.px) | (x & 63)]) & M;
					let step = Math.max(wrote[f] - tag, read[f] - tag, 0);
					if (z >= 0) step = Math.max(step, wrote[z] - tag, read[z] - tag);
					let live = 0;
					for (let k = 0; k < taps; k++) {
						const u = tex[2 * k], v = tex[2 * k + 1];
						const t = (tex[2 * k] = (s[42] * 64 + ((v >> T.py) * (s[49] >> T.half) + (u >> T.px)) * 2048 + T.word[((v & ((1 << T.py) - 1)) << T.px) | (u & ((1 << T.px) - 1))]) & M);
						if (wrote[t] > tag) {
							live |= 1 << k;
							step = Math.max(step, wrote[t] - tag);
						} else pages[t >> 11] = 1;
					}
					const at = tag + ++step;
					for (let k = 0; k < taps; k++) if ((live & (1 << k)) !== 0 && read[tex[2 * k]] < at) read[tex[2 * k]] = at;
					wrote[f] = at;
					if (z >= 0) wrote[z] = at;
					if (step > steps) steps = step;
					o.prim[n] = p;
					o.at[n] = x | (y << 11) | (live << 22);
					o.step[n++] = step;
				}
			}
		}
		end();
	}

	// (x, y, out) => how many texels the primitive at p samples at a pixel of
	// its box, their coordinates in out in the shader's order; 0 without a
	// texture, -1 where it does not draw. The shader's arithmetic, in JS.
	texelsOf(st, p, kind, x0, y0) {
		const { words: w, ints: iw, floats: f } = this;
		const s = st.s, fst = (st.flags & F_FST) !== 0;
		const flat = (st.flags & F_FLAT) !== 0, mmin = s[39];
		const put = (out, u, v, q) => {
			let bil = (st.flags & F_BILINEAR) !== 0;
			if (!flat) {
				let lod = s[41] << 19;
				if ((st.flags & F_LCM) === 0) {
					f32[3] = q;
					lod = (lod + (Math.min(Math.max((127 << 23) - (f32w[3] & 0x7fffffff), -(16 << 23)), 16 << 23) << s[40])) | 0;
				}
				if (lod > 0) bil = mmin === 1 || mmin >= 4;
			}
			const wx = (i) => wrapOne(i, s[30], s[25], s[32], s[33]), wy = (i) => wrapOne(i, s[31], s[26], s[34], s[35]);
			if (!bil) {
				out[0] = wx(Math.floor(u) | 0);
				out[1] = wy(Math.floor(v) | 0);
				return 1;
			}
			const a = Math.floor(fround(fround(u - 0.5) + 0.001953125)) | 0, b = Math.floor(fround(fround(v - 0.5) + 0.001953125)) | 0;
			out[0] = out[4] = wx(a);
			out[2] = out[6] = wx(a + 1);
			out[1] = out[3] = wy(b);
			out[5] = out[7] = wy(b + 1);
			return 4;
		};
		if (kind !== 3) {
			if (!st.tme) return () => 0;
			const q = kind === 1 ? f[p + 10] : f[p + 16];
			const scale = (t, size) => (fst ? t : fround(fround(t / (q || 1)) * size));
			if (kind === 1) return (x, y, out) => put(out, scale(f[p + 8], s[25]), scale(f[p + 9], s[26]), fst ? 1 : q || 1);
			const at = (i, k) => fround(f[p + 12 + k] + fround(f[p + 13 + k] * fround(fround(i - f[p + 8 + k]) / f[p + 9 + k])));
			return (x, y, out) => put(out, scale(at(x, 0), s[25]), scale(at(y, 2), s[26]), fst ? 1 : q || 1);
		}
		const e = [0, 1, 2].map((i) => ({ x: -iw[p + 9 + 2 * i], y: iw[p + 8 + 2 * i], from: iw[p + 5 + i], k: iw[p + 36 + i] * 4294967296 + w[p + 14 + i] }));
		const inv = (w[p + 17] * 4294967296 + w[p + 18]) * 2 ** iw[p + 19];
		const l = [0, 0, 0];
		return (x, y, out) => {
			for (let i = 0; i < 3; i++) {
				const at = e[i].x * x + e[i].y * y;
				if (at < e[i].from) return -1;
				l[i] = fround((at * 16 + e[i].k) * inv);
			}
			if (!st.tme) return 0;
			const sum = (o, d) => fround(fround(fround(f[p + o] * l[0]) + fround(f[p + o + d] * l[1])) + fround(f[p + o + 2 * d] * l[2]));
			const u = sum(26, 2), v = sum(27, 2);
			if (fst) return put(out, u, v, 1);
			const q = sum(32, 1) || 1;
			return put(out, fround(fround(u / q) * s[25]), fround(fround(v / q) * s[26]), q);
		};
	}

	stateAt(st) {
		if (st.epoch !== this.epoch) {
			st.epoch = this.epoch;
			st.at = this.at;
			this.words.set(st.s, this.at);
			this.at += STATE_WORDS;
		}
		return st.at;
	}

	clutAt(c) {
		if (c.epoch !== this.epoch) {
			c.epoch = this.epoch;
			c.at = this.at;
			this.words.set(c.w, this.at);
			this.at += 512;
		}
		return c.at;
	}

	// ------------------------------------------------------------ the stream

	// Runs records w[from, to). Stops after a record of a kind in `stop`
	// (a Set of ops) and returns where it stopped.
	exec(w, from = 0, to = w.length, stop = null) {
		let at = from;
		while (at < to) {
			const h = w[at];
			const op = h & 255, n = h >>> 8;
			this.lastAt = at; // the record run last
			if (n === 0 || at + n > to) throw new Error(`gs stream: record of ${n} words at ${at}`);
			switch (op) {
				case OP.PAD: break;
				case OP.STATE: this.states[w[at + 1] & 63].set(w, at + 2); break;
				case OP.CLUT: {
					const c = this.cluts[w[at + 1] & 15];
					c.w.set(w.subarray(at + 2, at + 514));
					c.epoch = -1;
					break;
				}
				case OP.DRAW: this.draw(w, at); break;
				case OP.UPLOAD: this.upload(w, at); break;
				case OP.COPY: this.copy(w, at); break;
				case OP.SCANOUT: this.scanout(w, at); break;
				case OP.READBACK: case OP.FRAME: break; // the caller's, through `stop`
				default:
					if (!this.unknownOps.has(op)) {
						this.unknownOps.add(op);
						console.warn(`gs stream: unknown op ${op}`);
					}
			}
			at += n;
			if (stop?.has(op)) break;
		}
		return at;
	}

	upload(w, at) {
		const n = w[at + 1];
		this.room(n * 130);
		let r = at + 2;
		for (let i = 0; i < n; i++, r += 129) {
			const b = w[r] & 16383;
			const p = b >> 5, m = 1 << (b & 31);
			// It runs ahead of the open batch, unless that draws in the block's
			// page or samples the block.
			if (this.pageId[p] !== 0 || (this.readBits[p] & m) !== 0 || this.serialList.length > 0) this.flush();
			if ((this.uploadBits[p] & m) !== 0) {
				this.uploadGroups.push(this.uploads.length);
				this.uploadBits.fill(0);
			}
			this.uploadBits[p] |= m;
			this.uploads.push(this.at);
			this.words.set(w.subarray(r, r + 129), this.at);
			this.at += 129;
		}
		this.stats.uploads += n;
	}

	copy(w, at) {
		this.flush();
		this.room(0);
		const [sbp, sbw, spsm, dbp, dbw, dpsm, sx, sy, dx, dy, cw, ch] = w.subarray(at + 1, at + 13);
		const l = LAYOUTS.get(dpsm);
		if (!l || cw === 0 || ch === 0) return;
		const bw = 1 << l.bx, bh = 1 << l.by;
		const nx = Math.min(Math.ceil(((dx % bw) + cw) / bw), 2048 / bw);
		const ny = Math.min(Math.ceil(((dy % bh) + ch) / bh), 2048 / bh);
		this.dispatch(this.fixed.copy, nx, 0, 0, 0, 0, 0, 0,
			[sbp, sbw, spsm, sx | (sy << 16), dbp, dbw, dpsm, dx | (dy << 16), cw, ch, bw, bh], ny);
	}

	scanout(w, at) {
		this.flush();
		this.room(0);
		const flags = w[at + 1];
		if ((flags & 1) === 0) {
			this.shown = null;
			return;
		}
		const wd = Math.min(w[at + 7], SCREEN_W), h = Math.min(w[at + 8], SCREEN_H);
		this.screenAt ^= 1;
		const same = this.shown && this.shown.w === wd && this.shown.h === h;
		this.shown = { w: wd, h, blend: (flags & 2) !== 0 && same, frame: w[at + 9] };
		if (wd === 0 || h === 0) return;
		this.dispatch(this.fixed.scanout, Math.ceil(wd / 8), 0, 0, this.screenAt * SCREEN_W * SCREEN_H, 0, 0, 0,
			[w[at + 2], w[at + 3], w[at + 4], 0, w[at + 5], w[at + 6], wd, h], Math.ceil(h / 8));
	}

	// ------------------------------------------------------------ primitives

	draw(w, at) {
		const kind = w[at + 1];
		const st = this.states[w[at + 2] & 63];
		const clut = st.tme && st.indexed ? this.cluts[w[at + 3] & 15] : null;
		const n = w[at + 4];
		const per = kind === 0 ? 1 : kind === 3 ? 3 : 2;
		const v = this.v;
		let r = at + 5;
		const copy = kind !== 3 || st.fine; // a triangle reads its record's words
		for (let i = 0; i + per <= n; i += per, r += per * 10) {
			if (copy) for (let k = 0; k < per * 10; k++) v[k] = w[r + k];
			if (kind === 1) {
				this.line(st, clut);
				continue;
			}
			this.room(0);
			const s = st.epoch === this.epoch ? st.at : this.stateAt(st);
			const c = clut === null ? 0 : clut.epoch === this.epoch ? clut.at : this.clutAt(clut);
			if (kind === 3) this.triangle(st, s, c, w, r);
			else if (kind === 6) this.sprite(st, s, c);
			else this.point(st, s, c, v[0] >> 4, v[1] >> 4);
		}
	}

	// The triangle whose vertices are the words v[r, r + 30).
	triangle(st, s, c, v, r) {
		const w = this.words, iw = this.ints, p = this.at;
		const ax = v[r] | 0, ay = v[r + 1] | 0;
		let b = r + 10, d = r + 20;
		let bx = v[b] | 0, by = v[b + 1] | 0, dx = v[d] | 0, dy = v[d + 1] | 0;
		const S = st.s;
		// Its box first: most of what a game sends off screen ends here.
		const x0 = Math.max((Math.min(ax, bx, dx) + 15) >> 4, S[8]), x1 = Math.min(Math.max(ax, bx, dx) >> 4, S[9]);
		const y0 = Math.max((Math.min(ay, by, dy) + 15) >> 4, S[10]), y1 = Math.min(Math.max(ay, by, dy) >> 4, S[11]);
		if (x0 > x1 || y0 > y1) return;
		let area = (bx - ax) * (dy - ay) - (by - ay) * (dx - ax);
		if (area === 0) return;
		if (area < 0) {
			b = r + 20;
			d = r + 10;
			area = -area;
			let t = bx;
			bx = dx;
			dx = t;
			t = by;
			by = dy;
			dy = t;
		}
		w[p + 1] = s;
		w[p + 2] = x0 | (y0 << 16);
		w[p + 3] = x1 | (y1 << 16);
		w[p + 4] = c;
		// The edge from (px, py) to (qx, qy): 16 (ex y - ey x) + k at pixel
		// (x, y), inside from 0, or from 1 unless it is a top or left edge.
		this.edge(0, p, bx, by, dx, dy);
		this.edge(1, p, dx, dy, ax, ay);
		this.edge(2, p, ax, ay, bx, by);
		f64[0] = 256 / area;
		w[p + 17] = (f64w[1] & 0xfffff) | 0x100000;
		w[p + 18] = f64w[0];
		iw[p + 19] = ((f64w[1] >>> 20) & 0x7ff) - 1075 - 8;
		const za = v[r + 2], zb = v[b + 2], zd = v[d + 2];
		const z0 = !st.usesZ || (za | zb | zd) === 0;
		w[p + 20] = za;
		w[p + 21] = zb;
		w[p + 22] = zd;
		const ca = v[r + 3], cb = v[b + 3], cd = v[d + 3];
		const flat = (st.flags & F_IIP) === 0 || (ca === cb && cb === cd);
		w[p + 23] = flat ? v[r + 23] : ca;
		w[p + 24] = cb;
		w[p + 25] = cd;
		if (st.tme) {
			const o = (st.flags & F_FST) !== 0 ? 7 : 4;
			w[p + 26] = v[r + o];
			w[p + 27] = v[r + o + 1];
			w[p + 28] = v[b + o];
			w[p + 29] = v[b + o + 1];
			w[p + 30] = v[d + o];
			w[p + 31] = v[d + o + 1];
			w[p + 32] = v[r + 6];
			w[p + 33] = v[b + 6];
			w[p + 34] = v[d + 6];
		} else if ((st.flags & F_FGE) !== 0) {
			w.fill(0, p + 26, p + 35); // only the fog beside them is used
		}
		if ((st.flags & F_FGE) !== 0) {
			f32w[0] = v[r + 9];
			f32w[1] = v[b + 9];
			f32w[2] = v[d + 9];
			w[p + 35] = f32[0] | (f32[1] << 8) | (f32[2] << 16);
		}
		w[p] = P_TRI | (flat ? P_FLAT : 0) | (z0 ? P_Z0 : 0);
		this.at = p + TRI_WORDS;
		if (this.add(st, p, x0, y0, x1, y1, 3) && area >= 4294967296) this.big = true;
	}

	edge(i, p, px, py, qx, qy) {
		const w = this.ints;
		const ex = qx - px, ey = qy - py;
		const k = ey * px - ex * py;
		const own = ey < 0 || (ey === 0 && ex > 0) ? 0 : 1;
		w[p + 5 + i] = Math.ceil((own - k) / 16);
		w[p + 8 + 2 * i] = ex;
		w[p + 9 + 2 * i] = ey;
		this.words[p + 14 + i] = k >>> 0;
		w[p + 36 + i] = Math.floor(k / 4294967296);
	}

	sprite(st, s, c) {
		const { v, vf, words: w, floats: f, at: p } = this;
		const S = st.s;
		const lx = Math.min(v[0], v[10]), hx = Math.max(v[0], v[10]);
		const ly = Math.min(v[1], v[11]), hy = Math.max(v[1], v[11]);
		if (hx <= lx || hy <= ly) return;
		const x0 = Math.max((lx + 15) >> 4, S[8]), x1 = Math.min(((hx + 15) >> 4) - 1, S[9]);
		const y0 = Math.max((ly + 15) >> 4, S[10]), y1 = Math.min(((hy + 15) >> 4) - 1, S[11]);
		if (x0 > x1 || y0 > y1) return;
		w[p] = P_SPRITE;
		w[p + 1] = s;
		w[p + 2] = x0 | (y0 << 16);
		w[p + 3] = x1 | (y1 << 16);
		w[p + 4] = c;
		w[p + 5] = v[12];
		w[p + 6] = v[13];
		w[p + 7] = vf[19];
		f[p + 8] = lx / 16;
		f[p + 9] = (hx - lx) / 16;
		f[p + 10] = ly / 16;
		f[p + 11] = (hy - ly) / 16;
		const o = (st.flags & F_FST) !== 0 ? 7 : 4;
		let ua = vf[o], ub = vf[o + 10], va = vf[o + 1], vb = vf[o + 11];
		if (v[0] > v[10]) [ua, ub] = [ub, ua];
		if (v[1] > v[11]) [va, vb] = [vb, va];
		f[p + 12] = ua;
		f[p + 13] = ub - ua;
		f[p + 14] = va;
		f[p + 15] = vb - va;
		w[p + 16] = v[16];
		this.at = p + SPRITE_WORDS;
		this.add(st, p, x0, y0, x1, y1, 2);
	}

	// v holds the point's attributes; its colour is integral.
	point(st, s, c, x, y) {
		const S = st.s;
		if (x < S[8] || x > S[9] || y < S[10] || y > S[11] || x < 0 || y < 0) return;
		const { v, vf, words: w, at: p } = this;
		const o = (st.flags & F_FST) !== 0 ? 7 : 4;
		w[p] = 0;
		w[p + 1] = s;
		w[p + 2] = w[p + 3] = x | (y << 16);
		w[p + 4] = c;
		w[p + 5] = v[2];
		w[p + 6] = v[3];
		w[p + 7] = vf[9];
		w[p + 8] = v[o];
		w[p + 9] = v[o + 1];
		w[p + 10] = v[6];
		this.at = p + POINT_WORDS;
		this.add(st, p, x, y, x, y, 1);
	}

	// A line is its pixels, each a point: draw_line's arithmetic.
	line(st, clut) {
		const { v, vf, vu } = this;
		const a = vf.slice(0, 10), b = vf.slice(10, 20);
		const ax = v[0] / 16, ay = v[1] / 16;
		const dx = v[10] / 16 - ax, dy = v[11] / 16 - ay;
		const za = vu[2], dz = vu[12] - za;
		const ca = [0, 8, 16, 24].map((i) => (v[3] >>> i) & 255), cb = [0, 8, 16, 24].map((i) => (v[13] >>> i) & 255);
		const flat = (st.flags & F_IIP) === 0;
		const cflat = v[13];
		const n = Math.trunc(Math.max(Math.abs(dx), Math.abs(dy)));
		const lerp = (p, q, f) => fround(p + fround(fround(q - p) * f));
		for (let i = 0; i < n; i++) {
			const f = fround(i / n);
			const x = Math.floor(lerp(ax, ax + dx, f)), y = Math.floor(lerp(ay, ay + dy, f));
			vu[2] = Math.min(za + dz * f, 4294967295);
			let c = cflat;
			if (!flat) {
				c = 0;
				for (let k = 0; k < 4; k++) c |= Math.trunc(fround(lerp(ca[k], cb[k], f) + 0.00390625)) << (8 * k);
			}
			v[3] = c;
			for (let k = 4; k < 10; k++) vf[k] = lerp(a[k], b[k], f);
			vf[9] = Math.trunc(vf[9]);
			this.room(0);
			this.point(st, this.stateAt(st), clut ? this.clutAt(clut) : 0, x, y);
		}
	}

	// --------------------------------------------------------------- hazards

	// Puts the primitive at p, whose pixels lie in x0..x1, y0..y1, in the
	// open batch, or in one of its own after it. False when it was drawn
	// serially.
	add(st, p, x0, y0, x1, y1, kind) {
		const words = kind === 2 && st.fine && !st.odd && st.levels === 0 && LAYOUTS.has(st.s[24]) && (x1 - x0 + 1) * (y1 - y0 + 1) <= WORD_PIXELS;
		if (this.wordy) {
			if (words && this.wordFits(st, p, x0, y0, x1, y1)) {
				this.enter(st, p, x0, y0, x1, y1, kind);
				return true;
			}
			this.flush();
		}
		if (!st.odd && this.fits(st, p, x0, y0, x1, y1, kind)) {
			if (this.serialList.length > 0) this.flush(); // no batch is open: the uploads before them, then they
			this.enter(st, p, x0, y0, x1, y1, kind);
			return true;
		}
		if (words && this.conflict === "texture") {
			if (this.nPrims > 0) this.flush();
			this.batchReset();
			if (this.wordFits(st, p, x0, y0, x1, y1)) {
				if (this.serialList.length > 0) this.flushBefore();
				this.enter(st, p, x0, y0, x1, y1, kind);
				return true;
			}
			this.batchReset();
			if (this.fits(st, p, x0, y0, x1, y1, kind)) { // it met another's pages, not its own
				if (this.serialList.length > 0) this.flushBefore();
				this.enter(st, p, x0, y0, x1, y1, kind);
				return true;
			}
		}
		if (this.nPrims > 0) {
			this.flush();
			if (!st.odd && this.fits(st, p, x0, y0, x1, y1, kind)) {
				this.enter(st, p, x0, y0, x1, y1, kind);
				return true;
			}
		}
		// It samples pages it draws in, or its own buffers overlap.
		let how = "serial";
		if (!st.odd) {
			const texture = this.conflict === "texture";
			this.batchReset();
			const apart = this.ownPages(st, x0, y0, x1, y1);
			if (texture && apart) how = this.feedback(st, p, x0, y0, x1, y1, kind);
			else if (this.stripsKeepOrder(st, p, x0, y0, x1, y1, kind)) {
				this.strips(st, p, x0, y0, x1, y1, kind);
				return false;
			} else if (this.opts.feedback === "fast" && (x1 - x0 + 1) * (y1 - y0 + 1) > this.fastPixels) how = "live";
			this.batchReset();
		}
		if (how !== "serial") {
			this.flush(); // the uploads and serial primitives before it
			if (how === "snap") this.snapshot(st, p, x0, y0, x1, y1, kind);
			this.t = 0;
			this.targets.push({ fbp: st.fbp, fbw: st.fbw, zbp: st.usesZ ? st.zbp : -1 });
			this.enter(st, p, x0, y0, x1, y1, kind);
			this.big = kind === 3;
			this.useSnap = how === "snap";
			this.flush();
			return false;
		}
		const px = (x1 - x0 + 1) * (y1 - y0 + 1);
		const l = this.serialList;
		// A dispatch of either kind has one frame class.
		if (l.length > 0 && (this.serialPixels + px > ORDER_PIXELS || l.length >= 1024 || ((l[0].st.a ^ st.a) & 7) !== 0)) this.flush();
		const known = FPSM_CLASS[st.s[3]] !== undefined && (!st.usesZ || ZPSM_CLASS[st.s[7]] !== undefined) && (!st.tme || (st.levels === 0 && LAYOUTS.has(st.s[24])));
		this.serialList.push({ p, st: st.kept(), kind, known, x0, y0, x1, y1 });
		this.serialPixels += px;
		return false;
	}

	// Whether each word the primitive draws in is one pixel's, in one buffer.
	ownPages(st, x0, y0, x1, y1) {
		return this.pagesFit(st.fbp, st.fbw, (st.a & 2) !== 0, 0, st.fchan, x0, y0, x1, y1) &&
			(!st.usesZ || this.pagesFit(st.zbp, st.fbw, ((st.a >> ZPSM_SHIFT) & 7) >= 2, 1, st.zchan, x0, y0, x1, y1));
	}

	// Draws a primitive wider than its buffer as strips of the buffer's
	// width, the rightmost first: pixel (x + width, y) is the pixel a page
	// lower at x, and the GS, going down row by row, draws it before that.
	strips(st, p, x0, y0, x1, y1, kind) {
		const w = this.words;
		const wide = st.fbw * 64;
		for (let k = Math.floor(x1 / wide); k >= Math.floor(x0 / wide); k--) {
			const a = Math.max(x0, k * wide), b = Math.min(x1, (k + 1) * wide - 1);
			const q = this.at;
			w.copyWithin(q, p, p + TRI_WORDS);
			this.at += TRI_WORDS;
			w[q + 2] = a | (y0 << 16);
			w[q + 3] = b | (y1 << 16);
			if (this.add(st, q, a, y0, b, y1, kind) && kind === 3) this.big = true;
		}
	}

	// Whether strips() draws the same: the primitive crosses its buffer's
	// width, and no word is reached but as that explains, so not round the
	// end of memory, nor as frame and depth both, nor as its texture.
	stripsKeepOrder(st, p, x0, y0, x1, y1, kind) {
		const bw = st.fbw;
		if (bw === 0 || Math.floor(x0 / (bw * 64)) === Math.floor(x1 / (bw * 64))) return false;
		const seen = new Uint8Array(PAGES);
		const mark = (bp, tall, role) => {
			const sh = tall ? 6 : 5;
			const first = (y0 >> sh) * bw + (x0 >> 6), last = (y1 >> sh) * bw + (x1 >> 6);
			if (last - first >= PAGES) return false;
			for (let i = first; i <= last; i++) {
				const q = ((bp >> 5) + i) & (PAGES - 1);
				if (seen[q] !== 0 && seen[q] !== role) return false;
				seen[q] = role;
			}
			return true;
		};
		if (!mark(st.fbp, (st.a & 2) !== 0, 1)) return false;
		if (st.usesZ && !mark(st.zbp, ((st.a >> ZPSM_SHIFT) & 7) >= 2, 2)) return false;
		if (st.tme) {
			const bits = this.fineBits;
			bits.fill(0);
			this.sampled(st, bits, kind, p, x0, y0, x1, y1);
			for (let q = 0; q < PAGES; q++) if (bits[q] !== 0 && seen[q] !== 0) return false;
		}
		return true;
	}

	// The target for st's buffers in the open batch, or -1: a new one.
	target(st) {
		for (let i = 0; i < this.targets.length; i++) {
			const t = this.targets[i];
			if (t.fbp === st.fbp && t.fbw === st.fbw && (!st.usesZ || t.zbp < 0 || t.zbp === st.zbp)) return i;
		}
		return -1;
	}

	// Whether the primitive may join the open batch: the batch's formats are
	// its own; each page it draws in is the same page of the same buffer to
	// every other primitive drawing there, so that a word is one pixel's; it
	// writes no page the batch samples; and it samples no page the batch or
	// itself writes. Registers what it samples either way: a primitive that
	// does not fit ends the batch.
	fits(st, p, x0, y0, x1, y1, kind) {
		const t = this.joins(st);
		if (t < 0) return false;
		const { pageW, pageId, readBits, readChan } = this;
		if (st.tme) {
			if (!st.fine) {
				if (st.batch !== this.batchNo) {
					const set = this.texSet(st);
					for (let i = 0; i < set.pages.length; i++) {
						const p = set.pages[i];
						if ((pageW[p] & st.tchan) !== 0) {
							this.conflict = "texture";
							return false;
						}
						readBits[p] |= set.bits[i];
						readChan[p] |= st.tchan;
					}
					st.batch = this.batchNo;
				}
			} else {
				const bits = this.fineBits;
				bits.fill(0);
				this.sampled(st, bits, kind, p, x0, y0, x1, y1);
				for (let p = 0; p < PAGES; p++) {
					if (bits[p] === 0) continue;
					if ((pageW[p] & st.tchan) !== 0) {
						this.conflict = "texture";
						return false;
					}
					readBits[p] |= bits[p];
					readChan[p] |= st.tchan;
				}
			}
		}
		return this.takes(st, t, x0, y0, x1, y1);
	}

	// The target the open batch would draw st's primitives in, or -1.
	joins(st) {
		this.conflict = "";
		if (this.fclass >= 0 && this.fclass !== (st.a & 7)) return -1;
		if (st.usesZ && this.zclass >= 0 && this.zclass !== ((st.a >> ZPSM_SHIFT) & 7)) return -1;
		const t = this.target(st);
		return t >= 0 ? t : this.targets.length === MAX_TARGETS ? -1 : this.targets.length;
	}

	takes(st, t, x0, y0, x1, y1) {
		if (!this.pagesFit(st.fbp, st.fbw, (st.a & 2) !== 0, t * 2, st.fchan, x0, y0, x1, y1)) return false;
		if (st.usesZ && !this.pagesFit(st.zbp, st.fbw, ((st.a >> ZPSM_SHIFT) & 7) >= 2, t * 2 + 1, st.zchan, x0, y0, x1, y1)) return false;
		if (t === this.targets.length) this.targets.push({ fbp: st.fbp, fbw: st.fbw, zbp: st.usesZ ? st.zbp : -1 });
		else if (st.usesZ) this.targets[t].zbp = st.zbp;
		this.t = t;
		return true;
	}

	// fits for a sprite that samples pages the batch draws in: whether no
	// pixel samples a byte that a primitive of the batch, or an earlier pixel
	// of its own, writes. Texels come from a snapshot taken before the batch,
	// so writing what another sampled is no hazard; nor is a texel in the
	// pixel's own word of a 32-bit frame, which the shader has at hand. This
	// is what a channel shuffle, thousands of small sprites on their own
	// frame's bytes, needs to be a few batches.
	wordFits(st, p, x0, y0, x1, y1) {
		const t = this.joins(st);
		if (t < 0) return false;
		this.wordy = true;
		if (!this.takes(st, t, x0, y0, x1, y1)) return false;
		const s = st.s;
		const taps = this.spriteTexels(st, p, x0, y0, x1, y1);
		if (taps === 0) return false;
		const { us, vs, stamps, readBits } = this;
		const stamp = (this.batchNo << 4) >>> 0;
		const F = places(s[3]), T = places(s[24]);
		const wide = (st.a & 2) === 0, fbytes = st.fbytes;
		const fx = (1 << F.px) - 1, fy = (1 << F.py) - 1, tx = (1 << T.px) - 1, ty = (1 << T.py) - 1;
		const Z = st.zWrite ? places(s[7]) : null;
		const tbw = s[49] >> T.half, M = VRAM_WORDS - 1;
		const w = x1 - x0 + 1;
		for (let y = y0, j = 0; y <= y1; y++, j += taps) {
			const frow = st.fbp * 64 + (y >> F.py) * st.fbw * 2048, fin = (y & fy) << F.px;
			for (let i = 0, x = x0; i < w; i++, x++) {
				const at = fin | (x & fx);
				const own = (frow + (x >> F.px) * 2048 + F.word[at]) & M;
				for (let b = j, end = j + taps; b < end; b++) {
					const v = vs[b];
					const trow = s[42] * 64 + (v >> T.py) * tbw * 2048, tin = (v & ty) << T.px;
					for (let a = i * taps; a < (i + 1) * taps; a++) {
						const u = us[a], k = tin | (u & tx);
						const r = (trow + (u >> T.px) * 2048 + T.word[k]) & M;
						if (r === own && wide) continue;
						const e = stamps[r] ^ stamp;
						if (e >>> 0 < 16 && (e & T.bytes[k]) !== 0) return false;
						readBits[r >> 11] |= 1 << ((r >> 6) & 31);
					}
				}
				const e = stamps[own] ^ stamp;
				stamps[own] = stamp | (e >>> 0 < 16 ? e : 0) | (F.bytes[at] & fbytes);
				if (Z !== null) {
					const k = ((y & ((1 << Z.py) - 1)) << Z.px) | (x & 63);
					const z = (st.zbp * 64 + ((y >> Z.py) * st.fbw + (x >> Z.px)) * 2048 + Z.word[k]) & M;
					stamps[z] = stamp | 15;
				}
			}
		}
		return true;
	}

	// The texels of each column (this.us) and row (this.vs) of a sprite's
	// pixels, as the shader finds them, wrapped: how many a pixel has on each
	// axis, 0 when an axis leaves i32.
	spriteTexels(st, p, x0, y0, x1, y1) {
		const f = this.floats, s = st.s;
		const fst = (st.flags & F_FST) !== 0;
		const q = f[p + 16] || 1;
		const { near, bil } = filters(st);
		const taps = +near + 2 * +bil;
		const axis = (out, from, to, o, a, da, size, mode, mn, mx) => {
			const left = f[p + o], width = f[p + o + 1];
			let n = 0;
			// A texel a pixel from whole coordinates on, as shuffles are: the
			// quotient is exact when the width is a power of 2.
			if (fst && !bil && width === da && Number.isInteger(a) && Number.isInteger(left) && Math.abs(a) < 1e6 && (width & (width - 1)) === 0 && Number.isInteger(width)) {
				for (let i = from, u = a + from - left; i <= to; i++, u++) out[n++] = mode === 3 ? (u & mn) | mx : wrapOne(u, mode, size, mn, mx);
				return true;
			}
			for (let i = from; i <= to; i++) {
				let u = fround(a + fround(da * fround(fround(i - left) / width)));
				if (!fst) u = fround(fround(u / q) * size);
				if (!(u > -1e9 && u < 1e9)) return false;
				if (near) out[n++] = wrapOne(Math.floor(u), mode, size, mn, mx);
				if (bil) {
					const b = Math.floor(fround(fround(u - 0.5) + 0.001953125));
					out[n++] = wrapOne(b, mode, size, mn, mx);
					out[n++] = wrapOne(b + 1, mode, size, mn, mx);
				}
			}
			return true;
		};
		return axis(this.us, x0, x1, 8, f[p + 12], f[p + 13], s[25], s[30], s[32], s[33]) &&
			axis(this.vs, y0, y1, 10, f[p + 14], f[p + 15], s[26], s[31], s[34], s[35]) ? taps : 0;
	}

	// The first and last texel, before the wrap, that a sprite's pixels
	// i0..i1 of an axis (0 x, 1 y) find: those of the two at its ends, each
	// step from pixel to texel being monotonic. Null past i32.
	spriteSpan(st, p, axis, i0, i1) {
		const f = this.floats, o = p + 2 * axis;
		const { near, bil } = filters(st);
		let lo = Infinity, hi = -Infinity;
		for (const i of [i0, i1]) {
			let u = fround(f[o + 12] + fround(f[o + 13] * fround(fround(i - f[o + 8]) / f[o + 9])));
			if ((st.flags & F_FST) === 0) u = fround(fround(u / (f[p + 16] || 1)) * st.s[25 + axis]);
			if (!(u > -1e9 && u < 1e9)) return null;
			if (near) {
				lo = Math.min(lo, Math.floor(u));
				hi = Math.max(hi, Math.floor(u));
			}
			if (bil) {
				const b = Math.floor(fround(fround(u - 0.5) + 0.001953125));
				lo = Math.min(lo, b);
				hi = Math.max(hi, b + 1);
			}
		}
		return { lo, hi };
	}

	// Marks the pages of a buffer's pixels as drawn in by `role`, or finds
	// one drawn in as another page, or sampled.
	pagesFit(bp, bw, tall, role, chan, x0, y0, x1, y1) {
		const { pageW, pageId, readBits, readChan } = this;
		const sh = tall ? 6 : 5;
		for (let py = y0 >> sh; py <= y1 >> sh; py++) {
			let p = (bp >> 5) + py * bw + (x0 >> 6);
			for (let px = x0 >> 6; px <= x1 >> 6; px++, p++) {
				const q = p & (PAGES - 1);
				const id = ((role << 12) | (py << 6) | px) + 1;
				if (pageId[q] === id) {
					if ((pageW[q] & chan) === chan) continue;
				} else if (pageId[q] !== 0) {
					this.conflict = "pages";
					return false;
				}
				if (!this.wordy && readBits[q] !== 0 && (readChan[q] & chan) !== 0) {
					this.conflict = "texture";
					return false;
				}
				pageId[q] = id;
				pageW[q] |= chan;
			}
		}
		return true;
	}

	// Adds a primitive that fits to the batch, on each tile it can reach.
	enter(st, p, x0, y0, x1, y1, kind) {
		if (this.nPrims++ === 0) {
			this.a = st.a;
			this.b = st.b;
		}
		this.da |= this.a ^ st.a;
		this.db |= this.b ^ st.b;
		this.fclass = st.a & 7;
		if (st.usesZ) this.zclass = (st.a >> ZPSM_SHIFT) & 7;
		this.needF ||= st.needF;
		this.needZ ||= st.usesZ;
		this.tri ||= kind === 3;
		const tx0 = x0 >> 4, tx1 = x1 >> 4, ty0 = y0 >> 4, ty1 = y1 >> 4;
		const most = (tx1 - tx0 + 1) * (ty1 - ty0 + 1) * 2;
		if (this.nPairs + most > this.pairs.length) {
			const g = new Uint32Array(Math.max(this.pairs.length * 2, this.nPairs + most));
			g.set(this.pairs.subarray(0, this.nPairs));
			this.pairs = g;
		}
		const pairs = this.pairs;
		let n = this.nPairs;
		const base = (this.t ?? 0) << 14;
		if (kind !== 3 || most <= 6) {
			for (let ty = ty0; ty <= ty1; ty++) {
				for (let tx = tx0; tx <= tx1; tx++) {
					pairs[n++] = base | (ty << 7) | tx;
					pairs[n++] = p;
				}
			}
		} else {
			// A large triangle: only the tiles no edge leaves outside, each
			// edge tried at the tile's corner furthest inside it.
			const w = this.ints;
			const e = p + 8;
			const ex0 = w[e], ey0 = w[e + 1], ex1 = w[e + 2], ey1 = w[e + 3], ex2 = w[e + 4], ey2 = w[e + 5];
			const l0 = w[p + 5] - (ex0 > 0 ? ex0 * 15 : 0) + (ey0 < 0 ? ey0 * 15 : 0);
			const l1 = w[p + 6] - (ex1 > 0 ? ex1 * 15 : 0) + (ey1 < 0 ? ey1 * 15 : 0);
			const l2 = w[p + 7] - (ex2 > 0 ? ex2 * 15 : 0) + (ey2 < 0 ? ey2 * 15 : 0);
			for (let ty = ty0; ty <= ty1; ty++) {
				const y = ty * TILE;
				for (let tx = tx0; tx <= tx1; tx++) {
					const x = tx * TILE;
					if (ex0 * y - ey0 * x < l0 || ex1 * y - ey1 * x < l1 || ex2 * y - ey2 * x < l2) continue;
					pairs[n++] = base | (ty << 7) | tx;
					pairs[n++] = p;
				}
			}
		}
		this.nPairs = n;
	}

	// The blocks a state's texture can be sampled from, whatever the
	// coordinates: {pages, bits}, a word of blocks a page.
	texSet(st) {
		const s = st.s;
		st.texKey ??= [s[24], s[25], s[26], st.levels, s[30], s[31],
			...(s[30] >= 2 ? [s[32], s[33]] : [0, 0]), ...(s[31] >= 2 ? [s[34], s[35]] : [0, 0]),
			...s.subarray(42, 43 + st.levels), ...s.subarray(49, 50 + st.levels)].join();
		let set = this.texSets.get(st.texKey);
		if (!set) {
			const bits = new Uint32Array(PAGES);
			this.levelBlocks(st, bits, -Infinity, -Infinity, Infinity, Infinity);
			const pages = [];
			for (let p = 0; p < PAGES; p++) if (bits[p] !== 0) pages.push(p);
			set = { pages, bits: pages.map((p) => bits[p]) };
			if (this.texSets.size > 4096) this.texSets.clear();
			this.texSets.set(st.texKey, set);
		}
		return set;
	}

	// The blocks of every level a sample at texels u0..u1, v0..v1 of level
	// 0 can reach.
	levelBlocks(st, bits, u0, v0, u1, v1) {
		const s = st.s;
		for (let n = 0; n <= st.levels; n++) {
			const k = 1 / (1 << n);
			const [a, b] = wrapSpan(s[30], s[25], s[32], s[33], n, Math.floor(u0 * k) - 1, Math.floor(u1 * k) + 1);
			const [c, d] = wrapSpan(s[31], s[26], s[34], s[35], n, Math.floor(v0 * k) - 1, Math.floor(v1 * k) + 1);
			rectBlocks(bits, s[24], s[42 + n], s[49 + n], a, c, b, d);
		}
	}

	// The blocks the primitive in v, of n vertices, samples: a sprite's from
	// its corner pixels' texels, which the others lie between, any other's
	// from its vertices' texel coordinates; every texel its texture has when
	// Q changes sign over it.
	sampled(st, bits, n, p, x0, y0, x1, y1) {
		if (n === 2 && st.levels === 0) {
			const u = this.spriteSpan(st, p, 0, x0, x1), v = this.spriteSpan(st, p, 1, y0, y1);
			if (u && v) {
				const s = st.s;
				const [a, b] = wrapSpan(s[30], s[25], s[32], s[33], 0, u.lo, u.hi);
				const [c, d] = wrapSpan(s[31], s[26], s[34], s[35], 0, v.lo, v.hi);
				rectBlocks(bits, s[24], s[42], s[49], a, c, b, d);
				return;
			}
		}
		// draw() leaves such a triangle's vertices in its record.
		if (n === 3 && !st.fine) return this.levelBlocks(st, bits, -Infinity, -Infinity, Infinity, Infinity);
		const vf = this.vf;
		let u0 = Infinity, v0 = Infinity, u1 = -Infinity, v1 = -Infinity;
		const fst = (st.flags & F_FST) !== 0;
		let sign = 0;
		for (let i = 0; i < n; i++) {
			let u = vf[i * 10 + 7], w = vf[i * 10 + 8];
			if (!fst) {
				const q = vf[(n === 2 ? 1 : i) * 10 + 6];
				if (q === 0 && n !== 3) {
					u = vf[i * 10 + 4] * st.s[25];
					w = vf[i * 10 + 5] * st.s[26];
				} else {
					const sg = Math.sign(q);
					if (sg === 0 || (sign !== 0 && sg !== sign)) return this.levelBlocks(st, bits, -Infinity, -Infinity, Infinity, Infinity);
					sign = sg;
					u = (vf[i * 10 + 4] / q) * st.s[25];
					w = (vf[i * 10 + 5] / q) * st.s[26];
				}
			}
			u0 = Math.min(u0, u);
			u1 = Math.max(u1, u);
			v0 = Math.min(v0, w);
			v1 = Math.max(v1, w);
		}
		this.levelBlocks(st, bits, u0, v0, u1, v1);
	}

	// How to draw a primitive that samples pages it draws in: "live" when no
	// pixel samples a word another writes, "snap" when none samples a word an
	// earlier one writes, so that memory as it was serves; else "serial", or
	// "snap" all the same for a large one under opts.feedback "fast".
	feedback(st, p, x0, y0, x1, y1, kind) {
		const tex = new Uint32Array(PAGES), out = new Uint32Array(PAGES);
		this.sampled(st, tex, kind, p, x0, y0, x1, y1);
		rectBlocks(out, st.s[3], st.fbp, st.fbw, x0, y0, x1, y1);
		if (st.zWrite) rectBlocks(out, st.s[7], st.zbp, st.fbw, x0, y0, x1, y1);
		let meet = false;
		for (let i = 0; i < PAGES && !meet; i++) meet = (tex[i] & out[i]) !== 0;
		if (!meet) {
			this.stats.own++;
			return "live";
		}
		const s = st.s;
		const px = (x1 - x0 + 1) * (y1 - y0 + 1);
		if (kind === 1) return "live"; // it reads before it writes
		const zMeets = () => {
			const z = new Uint32Array(PAGES);
			if (st.zWrite) rectBlocks(z, s[7], st.zbp, st.fbw, x0, y0, x1, y1);
			return z.some((b, i) => (b & tex[i]) !== 0);
		};
		if (kind === 2 && s[42] === st.fbp && s[49] === st.fbw && s[24] === s[3] && st.levels === 0 && !zMeets()) {
			const how = this.spriteOrder(st, p, x0, y0, x1, y1);
			if (how) return how;
		}
		if (this.opts.feedback === "fast" && px > this.fastPixels) return "snap";
		return "serial";
	}

	// feedback for a sprite sampling its own frame, texel for pixel: its
	// columns' and rows' texels each found as the shader finds them.
	spriteOrder(st, p, x0, y0, x1, y1) {
		const n = this.spriteTexels(st, p, x0, y0, x1, y1);
		if (n === 0) return null;
		// The first and last texel of each pixel of one axis.
		const ends = (t, count) => {
			const lo = [], hi = [];
			for (let i = 0; i < count * n; i += n) {
				const e = t.subarray(i, i + n);
				lo.push(Math.min(...e));
				hi.push(Math.max(...e));
			}
			return { lo, hi };
		};
		const us = ends(this.us, x1 - x0 + 1), vs = ends(this.vs, y1 - y0 + 1);
		if (Math.max(...us.hi) >= st.fbw * 64) return null; // texels past a row's end are others
		const own = (t, from) => t.lo.every((l, i) => l === from + i && t.hi[i] === l);
		if (own(us, x0) && own(vs, y0)) {
			this.stats.own++;
			return "live";
		}
		// A pixel's texels lie below it, or on its row from itself on, or off
		// the rows and columns the sprite draws.
		const right = us.lo.every((l, i) => l >= x0 + i || us.hi[i] < x0) ;
		const ok = vs.lo.every((l, i) => {
			const y = y0 + i;
			if (l > y || vs.hi[i] < y0) return true;
			return l === y && right;
		});
		if (ok || us.lo.every((l, i) => l > x1 || us.hi[i] < x0)) return "snap";
		return null;
	}

	// Copies the pages the primitive samples to the snapshot.
	snapshot(st, p, x0, y0, x1, y1, kind) {
		const bits = new Uint32Array(PAGES);
		this.sampled(st, bits, kind, p, x0, y0, x1, y1);
		this.snapPages(bits);
	}

	snapPages(bits) {
		const runs = [];
		for (let i = 0; i < PAGES; i++) {
			if (bits[i] === 0) continue;
			const l = runs[runs.length - 1];
			if (l && l[0] + l[1] === i) l[1]++;
			else runs.push([i, 1]);
		}
		this.cmds.push(null, runs, 0, 0);
		this.stats.snaps++;
	}

	// ------------------------------------------------------------ in and out

	writeVram(words) {
		this.submit();
		this.device.queue.writeBuffer(this.vram, 0, words);
	}

	// Bytes [from, from + size) of a buffer once `before` has submitted.
	async read(buffer, from, size, before = () => this.submit()) {
		before();
		const b = this.device.createBuffer({ size, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
		const enc = this.device.createCommandEncoder();
		enc.copyBufferToBuffer(buffer, from, b, 0, size);
		this.device.queue.submit([enc.finish()]);
		await b.mapAsync(GPUMapMode.READ);
		const out = b.getMappedRange().slice(0);
		b.destroy();
		return out;
	}

	async readVram() {
		return new Uint32Array(await this.read(this.vram, 0, VRAM_WORDS * 4));
	}

	// The pages of a READBACK's bitmap into `shadow`, a Uint32Array over the
	// producer's copy of local memory. Resolves when they are there.
	async readPages(bitmap, shadow) {
		const runs = [];
		let n = 0;
		for (let p = 0; p < PAGES; p++) {
			if (((bitmap[p >> 5] >>> (p & 31)) & 1) === 0) continue;
			const l = runs[runs.length - 1];
			if (l && l.p + l.n === p) l.n++;
			else runs.push({ p, n: 1, at: n });
			n++;
		}
		if (n === 0) {
			this.submit();
			return;
		}
		const size = n * 8192;
		// One buffer kept between readbacks, unless one is still mapped.
		let b = this.back;
		this.back = null;
		if (!b || b.size < size) {
			b?.destroy();
			b = this.device.createBuffer({ size: Math.max(size, 1 << 18), usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
		}
		this.submit((enc) => {
			for (const r of runs) enc.copyBufferToBuffer(this.vram, r.p * 8192, b, r.at * 8192, r.n * 8192);
		});
		await b.mapAsync(GPUMapMode.READ, 0, size);
		const got = new Uint32Array(b.getMappedRange(0, size));
		for (const r of runs) shadow.set(got.subarray(r.at * 2048, (r.at + r.n) * 2048), r.p * 2048);
		b.unmap();
		if (this.back) b.destroy();
		else this.back = b;
	}

	// The last SCANOUT's picture, {w, h, data: Uint32Array}.
	async readScreen() {
		const s = this.shown;
		if (!s) return { w: 0, h: 0, data: new Uint32Array(0) };
		const all = new Uint32Array(await this.read(this.screen, this.screenAt * SCREEN_W * SCREEN_H * 4, SCREEN_W * SCREEN_H * 4));
		const data = new Uint32Array(s.w * s.h);
		for (let y = 0; y < s.h; y++) data.set(all.subarray(y * SCREEN_W, y * SCREEN_W + s.w), y * s.w);
		return { w: s.w, h: s.h, data };
	}

	// ---------------------------------------------------------------- canvas

	async attach(canvas) {
		const d = this.device;
		const ctx = canvas.getContext("webgpu");
		if (!ctx) throw new Error("WebGPU: no canvas context");
		const format = navigator.gpu.getPreferredCanvasFormat();
		ctx.configure({ device: d, format, alphaMode: "opaque" });
		const module = this.module(this.shaders.show);
		const uniform = d.createBuffer({ size: 48, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
		const pipe = await d.createRenderPipelineAsync({
			layout: "auto",
			vertex: { module, entryPoint: "vs" },
			fragment: { module, entryPoint: "fs", targets: [{ format }] },
			primitive: { topology: "triangle-list" },
		});
		const group = d.createBindGroup({
			layout: pipe.getBindGroupLayout(0),
			entries: [{ binding: 0, resource: { buffer: this.screen } }, { binding: 1, resource: { buffer: uniform } }],
		});
		this.view = { canvas, ctx, uniform, pipe, group, aspect: this.opts.aspect ?? 4 / 3, filter: this.opts.filter ?? 1 };
	}

	// Shows the last SCANOUT and submits. The picture keeps view.aspect
	// (width / height; 0 fills the canvas).
	present() {
		const v = this.view;
		if (!v) return this.submit();
		const W = v.canvas.width, H = v.canvas.height;
		let w = W, h = H;
		if (v.aspect > 0) {
			if (W > H * v.aspect) w = Math.round(H * v.aspect);
			else h = Math.round(W / v.aspect);
		}
		const u = new ArrayBuffer(48);
		new Float32Array(u, 0, 4).set([(W - w) >> 1, (H - h) >> 1, w, h]);
		const s = this.shown;
		const half = SCREEN_W * SCREEN_H;
		new Uint32Array(u, 16, 6).set([s?.w ?? 0, s?.h ?? 0, this.screenAt * half, (this.screenAt ^ 1) * half, +(s?.blend ?? false), v.filter]);
		this.device.queue.writeBuffer(v.uniform, 0, u);
		this.submit((enc) => {
			const pass = enc.beginRenderPass({
				colorAttachments: [{ view: v.ctx.getCurrentTexture().createView(), loadOp: "clear", storeOp: "store", clearValue: [0, 0, 0, 1] }],
			});
			pass.setPipeline(v.pipe);
			pass.setBindGroup(0, v.group);
			pass.draw(3);
			pass.end();
		});
	}
}
