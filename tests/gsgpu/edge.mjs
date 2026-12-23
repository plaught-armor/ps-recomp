// Writes .gss files of the cases web/gs-gpu.js treats apart, for run.mjs:
// what decides how a primitive is drawn (its own words, its texture's, the
// buffer's width, a submission's end), which random scenes seldom reach. The
// memory each must end with comes from tests/gs_stream/gs.mjs, the stream's
// reference consumer, which shares no code with the WebGPU GS.
//
//     node tests/gsgpu/edge.mjs <out dir> [seeds] [path of gs.mjs]
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const [out, seeds = "2", ref = path.join(path.dirname(new URL(import.meta.url).pathname), "../gs_stream/gs.mjs")] = process.argv.slice(2);
const { Gs } = await import(pathToFileURL(path.resolve(ref)));
const VRAM_WORDS = 1 << 20;

let seed = 1;
const rnd = () => {
	seed ^= seed << 13;
	seed ^= seed >>> 17;
	seed ^= seed << 5;
	return (seed >>> 0) / 4294967296;
};
const int = (a, b) => a + Math.floor(rnd() * (b - a + 1));
const pick = (...a) => a[int(0, a.length - 1)];
const colour = () => (int(0, 0xffffff) | (int(0, 255) << 24)) >>> 0;

const F = {
	IIP: 1, TME: 2, FGE: 4, ABE: 8, FST: 16, ATE: 32, DATE: 64, DATM: 128, ZTE: 256, ZMSK: 512, PABE: 1 << 10, FBA: 1 << 11,
	COLCLAMP: 1 << 12, DST_READ: 1 << 13, Z_READ: 1 << 14, Z_WRITE: 1 << 15, TCC: 1 << 16, BILINEAR: 1 << 17, FLAT: 1 << 18, AEM: 1 << 19, LCM: 1 << 20, FB32: 1 << 21,
};
const Z = F.ZTE | F.Z_READ | F.Z_WRITE;

let w;
const rec = (op, ...body) => {
	w.push(((op | ((body.length + 1) << 8)) >>> 0), ...body);
};
const f32 = new Float32Array(1), f32u = new Uint32Array(f32.buffer);
const bits = (v) => ((f32[0] = v), f32u[0]);

function state(slot, o) {
	const s = new Array(64).fill(0);
	const fpsm = o.fpsm ?? 0, zpsm = o.zpsm ?? 0x30;
	const wide = [0, 1, 0x30, 0x31].includes(fpsm);
	s[0] = (o.flags | F.DST_READ | (wide ? F.FB32 : 0)) >>> 0; // DST_READ is always allowed
	s[1] = o.fbp ?? 0;
	s[2] = o.fbw ?? 8;
	s[3] = fpsm;
	s[4] = o.fbmsk ?? 0;
	s[5] = wide ? s[4] : ((s[4] >>> 3) & 0x1f) | ((s[4] >>> 6) & 0x3e0) | ((s[4] >>> 9) & 0x7c00) | ((s[4] >>> 16) & 0x8000);
	s[6] = o.zbp ?? 8192;
	s[7] = zpsm;
	s[8] = o.sx0 ?? 0;
	s[9] = o.sx1 ?? 511;
	s[10] = o.sy0 ?? 0;
	s[11] = o.sy1 ?? 447;
	s[12] = 1;
	s[15] = o.ztst ?? (o.flags & F.ZTE ? 2 : 0);
	[s[16], s[17], s[18], s[19]] = o.blend ?? [0, 1, 0, 1];
	s[20] = 0x60;
	s[22] = 0x204080;
	s[56] = zpsm === 0x30 ? 0xffffffff : zpsm === 0x31 ? 0xffffff : 0xffff;
	if (o.flags & F.TME) {
		s[24] = o.tpsm ?? 0;
		s[25] = o.tw ?? 256;
		s[26] = o.th ?? 256;
		s[27] = o.tfx ?? 1;
		s[30] = o.wms ?? 0;
		s[31] = o.wmt ?? 0;
		[s[32], s[33], s[34], s[35]] = o.region ?? [0, 0, 0, 0];
		s[36] = 0x40;
		s[37] = 0x80;
		s[42] = o.tbp ?? 12288;
		s[49] = o.tbw ?? 4;
		s[57] = +(s[24] >= 0x13);
		s[61] = o.self ?? 1;
	}
	rec(1, slot, ...s);
}

const vert = (x, y, z, c, t = {}) => [Math.round(x * 16) >>> 0, Math.round(y * 16) >>> 0, z >>> 0, c,
	bits(t.s ?? 0), bits(t.t ?? 0), bits(t.q ?? 1), bits(t.u ?? 0), bits(t.v ?? 0), bits(t.fog ?? 0)];
const draw = (kind, slot, vs) => {
	const per = kind === 0 ? 1 : kind === 3 ? 3 : 2;
	const most = Math.floor(3270 / per) * per;
	for (let i = 0; i < vs.length; i += most) {
		const p = vs.slice(i, i + most);
		rec(3, kind, slot, 0, p.length, ...p.flat());
	}
};
const texAt = () => {
	const q = 0.2 + rnd() * 2;
	return { s: (rnd() * 3 - 1) * q, t: (rnd() * 3 - 1) * q, q, u: int(-2000, 6000) / 16, v: int(-2000, 6000) / 16, fog: int(0, 255) };
};
const upload = (blocks) => rec(4, blocks.length, ...blocks.flatMap((b) => [b, ...Array.from({ length: 64 }, () => Math.floor(rnd() * 4294967296)),
	...Array.from({ length: 64 }, () => pick(0xffffffff, 0xffffffff, 0xff00ff00, 0))]));

const CASES = {
	// Primitives past their buffer's width, whose words are those a page row
	// lower: strips. Constant, blended and depth tested.
	wide() {
		for (let i = 0; i < 6; i++) {
			const fpsm = pick(0, 1, 2, 0x0a, 0x30), fbw = pick(1, 2, 3, 5);
			const zpsm = pick(0x30, 0x31, 0x32, 0x3a);
			state(i, { flags: F.IIP | F.COLCLAMP | pick(0, F.ABE) | pick(0, Z), fpsm, zpsm, fbw, sx1: int(200, 700), sy1: 150, fbp: 32 * int(0, 100) });
			const v = () => vert(int(-50, 800), int(-20, 200), Math.floor(rnd() * 2 ** 32), colour());
			draw(3, i, [v(), v(), v(), v(), v(), v()]);
			draw(6, i, [v(), v()]);
		}
	},
	// The same where strips would draw in the wrong order: the frame its own
	// texture, the depth buffer on the frame's pages, round memory's end.
	widelap() {
		for (let i = 0; i < 9; i++) {
			const fpsm = pick(0, 2), fbw = pick(1, 2, 3), how = i % 3;
			const zbp = 32 * int(1, 9), fbp = how === 2 ? 500 * 32 : 0;
			state(i, { flags: F.IIP | F.COLCLAMP | (how === 0 ? F.TME | F.FST | F.FLAT : how === 1 ? Z : F.ABE), fpsm, tpsm: fpsm, zpsm: 0x30, zbp, tbp: 32 * int(0, 6), tbw: pick(fbw, 4), tw: 256, th: 256,
				fbw, fbp, sx1: int(200, 700), sy1: how === 2 ? 900 : 150, ztst: pick(2, 3) });
			const y = how === 2 ? 900 : 150;
			const v = () => vert(int(0, 700), int(0, y), Math.floor(rnd() * 2 ** 32), colour(), { u: int(0, 4000) / 16, v: int(0, 4000) / 16 });
			draw(3, i, [v(), v(), v()]);
			draw(6, i, [v(), v()]);
		}
	},
	// Triangles of 2^32 units of 1/256 pixel^2 and up, and just under.
	big() {
		for (let i = 0; i < 6; i++) {
			const far = i < 3 ? 4000 : 2047;
			state(i, { flags: F.IIP | F.COLCLAMP | Z | F.TME | F.FGE | pick(0, F.FST) | F.FLAT | F.BILINEAR, tpsm: pick(0, 2), tfx: 0, sx1: 200, sy1: 120, ztst: pick(1, 2, 3) });
			const v = (x, y) => vert(x + int(-90, 90) + int(0, 15) / 16, y + int(-90, 90), Math.floor(rnd() * 2 ** 32), colour(), texAt());
			const t = [v(-far, -far), v(far, -far + int(0, 900)), v(int(-900, 900), far)];
			draw(3, i, rnd() < 0.5 ? t : [t[1], t[0], t[2]]);
		}
	},
	// Depths on whole numbers, a hair off them, steep and flat, which decide
	// whether a pixel's depth comes from the triangle's plane or the long way.
	planes() {
		for (let i = 0; i < 24; i++) {
			const zpsm = pick(0x30, 0x31, 0x32, 0x3a);
			const top = zpsm === 0x30 ? 2 ** 32 - 1 : zpsm === 0x31 ? 2 ** 24 - 1 : 65535;
			state(i, { flags: F.IIP | F.COLCLAMP | Z | pick(0, F.ABE), zpsm, sx1: 300, sy1: 200, ztst: pick(2, 3) });
			for (let k = 0; k < 6; k++) {
				const base = Math.floor(rnd() * top), x = int(0, 200), y = int(0, 150), n = 16 << int(0, 3), slope = pick(0, 0, 1, 2, 3, 1000, top / n / 4);
				const at = (dx, dy) => vert(x + dx, y + dy, Math.min(top, Math.max(0, Math.floor(base + (dx + dy * pick(0, 1, 2)) * slope))), colour());
				draw(3, i, [at(0, 0), at(n, 0), at(0, n), at(n, 0), at(0, n), at(n, n), at(-n, int(0, 9)), at(n * 2 + 1, 3), at(int(0, 9), n)]);
			}
		}
	},
	// Half a screen each on their own frame, as a full-screen pass of two
	// triangles: the texel under a pixel, ones beside it either way, scaled.
	selftri() {
		for (let i = 0; i < 8; i++) {
			const fpsm = pick(0, 0, 1, 2), st = rnd() < 0.4;
			state(i, { flags: F.TME | F.FLAT | F.COLCLAMP | F.TCC | pick(0, F.BILINEAR) | (st ? 0 : F.FST) | pick(0, F.ABE), fpsm, tpsm: fpsm, tfx: 1, tw: 512, th: 512, tbw: 8, sx1: 300, sy1: 200, wms: pick(0, 1, 2), wmt: pick(0, 1, 2), region: [int(0, 20), int(200, 400), 0, int(150, 300)], tbp: 0, self: 1 });
			const [x, y, w_, h] = [int(0, 40), int(0, 40), int(100, 250), int(70, 150)];
			const [du, dv] = pick([0, 0], [0.5, 0.5], [0.5, 0.5], [1.5, 0.5], [0, 1], [-1, 0.5], [0.5, -1], [-3.5, 2.5]);
			const k = pick(1, 1, 1, 0.5);
			const c = (px, py) => vert(px, py, 0, colour(), { u: x + (px - x) * k + du, v: y + (py - y) * k + dv, s: (x + (px - x) * k + du) / 512, t: (y + (py - y) * k + dv) / 512, q: 1 });
			draw(3, i, [c(x, y), c(x + w_, y), c(x, y + h), c(x + w_, y), c(x, y + h), c(x + w_, y + h)]);
		}
	},
	// A sprite on its own frame: itself, texels below and right, above and
	// left (each pixel then sees earlier ones), scaled, beside itself.
	self() {
		const at = [[0, 0], [1, 0], [0, 1], [3, 2], [-1, 0], [0, -1], [-2, 3], [40, 0], [0, 40]];
		let n = 0;
		for (const [du, dv] of at) {
			const fpsm = pick(0, 1, 2, 0x0a);
			const bil = pick(0, F.BILINEAR);
			state(n, { flags: F.TME | F.FST | F.FLAT | F.COLCLAMP | bil | pick(0, F.ABE), fpsm, tpsm: fpsm, tbp: 0, tbw: 8, tw: 512, th: 512, blend: [0, 1, 2, 1], wms: pick(0, 1), wmt: pick(0, 1) });
			const x = int(8, 60), y = int(8, 60), e = pick(0, 0, 7.5);
			const W = int(5, 60), H = int(5, 40);
			draw(6, n, [vert(x, y, 0, colour(), { u: x + du, v: y + dv }), vert(x + W, y + H, 0, colour(), { u: x + du + W + e, v: y + dv + H + e })]);
			n = (n + 1) % 16;
		}
		// The frame's bytes as an indexed texture, column by column.
		state(20, { flags: F.TME | F.FST | F.FLAT | F.COLCLAMP, tpsm: 0x13, tbp: 0, tbw: 16, tw: 1024, th: 1024 });
		for (let i = 0; i < 8; i++) draw(6, 20, [vert(i * 8, 0, 0, colour(), { u: i * 8 + 64, v: 0 }), vert(i * 8 + 8, 32, 0, colour(), { u: i * 8 + 72, v: 32 })]);
		// Triangles on it, and one sampling past the width while it draws there.
		state(21, { flags: F.TME | F.FST | F.FLAT | F.COLCLAMP | F.BILINEAR, tbp: 0, tbw: 1, fbw: 1, tw: 128, th: 128 });
		const v = () => vert(int(0, 150), int(0, 100), 0, colour(), { u: int(0, 2000) / 16, v: int(0, 2000) / 16 });
		draw(3, 21, [v(), v(), v(), v(), v(), v()]);
	},
	// Channel shuffles: small sprites on the frame's own bytes, read as
	// PSMT8 through a CLUT and region repeat, as one real game draws about
	// 8,000 a frame. Whether a sprite reads what an earlier one, or its own
	// earlier pixels, wrote is up to chance.
	shuffle() {
		for (let i = 0; i < 10; i++) {
			const fpsm = pick(0, 0, 1, 2, 0x30), tpsm = pick(0x13, 0x13, 0x14, 0x1b, 0x2c, 0x24, 0, 1, 2);
			const region = pick(0, 1);
			state(i, { flags: F.TME | F.FST | F.FLAT | F.COLCLAMP | F.TCC | pick(0, 0, F.BILINEAR) | pick(0, 0, F.ABE) | pick(0, 0, Z), fpsm, tpsm, fbp: 64, fbw: 4, zbp: 32 * pick(4, 40), zpsm: fpsm === 2 ? 0x32 : 0x30,
				tbp: pick(64, 64, 65, 96), tbw: pick(2, 4), tw: 256, th: 256, wms: region * 3, wmt: region * 3, region: region ? [0xf7, pick(0, 8), 0xfd, pick(0, 2)] : undefined,
				fbmsk: pick(0, 0xffffff, 0xff, 0xff00ff00, 0x00f000ff), blend: [0, 1, 2, 1] });
			const n = int(5, 60), W = pick(2, 8, 16), H = pick(1, 2, 4), dx = pick(0, 0, 8, -8, 64), dy = pick(0, 0, 2, 32, -2);
			for (let k = 0; k < n; k++) {
				const x = (k * W) % 96, y = Math.floor((k * W) / 96) * H, c = colour();
				draw(6, i, [vert(x, y, 9, c, { u: Math.max(x + dx, 0), v: Math.max(y + dy, 0) }), vert(x + W, y + H, 9, c, { u: Math.max(x + dx, 0) + W, v: Math.max(y + dy, 0) + H })]);
			}
		}
	},
	// 8,192 of them, 16 x 2, in 16 passes over a 256 x 256 frame: the
	// green byte put in the alpha byte and back, in place, then 8 passes from
	// one half's words to the other's and back.
	shuffle8000() {
		const T8 = F.TME | F.FST | F.FLAT | F.COLCLAMP | F.TCC;
		for (let k = 0; k < 16; k++) {
			// Of a column's PSMT8 texels those with y bit 1 set are its greens
			// where x bit 3 is clear and its alphas where it is set; region
			// repeat picks which.
			const place = k < 8;
			state(k, { flags: T8, fbp: 8192, fbw: 4, tpsm: 0x13, tbp: 8192, tbw: 2, tw: 1024, th: 1024, fbmsk: place ? (k & 1 ? 0xffff00ff : 0x00ffffff) : 0, sx1: 255, sy1: 255,
				wms: 3, wmt: 3, region: [0x3f7, place && k & 1 ? 8 : 0, 0x3fd, 2] });
			for (let i = 0; i < 512; i++) {
				const half = (k & 1) * 128;
				const x = place ? (i & 15) * 16 : half + (i & 7) * 16, y = place ? (i >> 4) * 2 + 64 * ((k >> 1) & 1) : (i >> 3) * 2;
				const from = place ? x : x ^ 128; // the CT32 pixel the bytes are of
				const page = (y >> 5) * 4 + (from >> 6);
				const u = ((from & 63) * 2) & 127, v = page * 64 + (y & 31) * 2;
				draw(6, k, [vert(x, y, 0, 0x80808080, { u, v }), vert(x + 16, y + 2, 0, 0x80808080, { u: u + 16, v: v + 2 })]);
			}
		}
	},
	// Depth and frame on the same pages, or some of them.
	overlap() {
		for (let i = 0; i < 6; i++) {
			const zbp = pick(0, 32, 64, 320, 32 * 16);
			state(i, { flags: F.IIP | F.COLCLAMP | pick(F.ZTE | F.Z_READ | F.ZMSK, Z), fbw: 4, zbp, zpsm: pick(0x30, 0x31, 0x32), fpsm: pick(0, 2, 1), sx1: 255, sy1: 120, ztst: pick(2, 3) });
			const v = () => vert(int(0, 256), int(0, 128), Math.floor(rnd() * 2 ** 32), colour());
			draw(3, i, [v(), v(), v()]);
			draw(6, i, [v(), v()]);
		}
	},
	// Uploads between draws: over a texture sampled before and after, over
	// the frame, a block twice, and off both.
	hoist() {
		for (let k = 0; k < 24; k++) {
			state(k % 3, { flags: F.TME | F.FST | F.FLAT | F.COLCLAMP | pick(0, F.ABE), tpsm: pick(0, 1, 2), tfx: 1, self: 0, tw: 64, th: 64, tbw: 1, tbp: 12288 + 64 * (k % 3) });
			draw(6, k % 3, [vert(k * 7, k * 3, 0, colour(), { u: 0, v: 0 }), vert(k * 7 + 64, k * 3 + 64, 0, colour(), { u: 64, v: 64 })]);
			const a = pick(12288, 12288 + 64, 12288 + 128, int(0, 200), 9000) + int(0, 40);
			upload([a, a + 1, a + 7]);
			if (rnd() < 0.5) upload([a + 1]);
		}
	},
	// More than one submission holds (its arena is 4M words), with states
	// and a CLUT sent once and drawn with in each, or replaced while in use.
	full() {
		const tex = { flags: F.TME | F.FST | F.FLAT | F.COLCLAMP | F.ABE, tpsm: 0x13, tbw: 2, tw: 128, th: 128, self: 0, blend: [0, 1, 2, 1] };
		state(1, tex);
		state(2, { flags: F.IIP | F.COLCLAMP | Z, zpsm: 0x31 });
		for (let k = 0; k < 140; k++) {
			upload(Array.from({ length: 254 }, (_, i) => (8000 + k * 131 + i) & 16383));
			state(0, { flags: F.IIP | F.COLCLAMP | (k & 1 ? F.ABE : 0) });
			const x = int(0, 200), y = int(0, 100);
			draw(6, 1, [vert(x, y, 0, colour(), { u: 0, v: 0 }), vert(x + 30, y + 20, 0, colour(), { u: 60, v: 40 })]);
			for (const st of [0, 2]) draw(3, st, [vert(x, y, int(0, 1 << 24), colour()), vert(x + 50, y + 9, int(0, 1 << 24), colour()), vert(x + 9, y + 40, int(0, 1 << 24), colour())]);
		}
	},
	// No width: every page column is one page.
	narrow() {
		state(0, { flags: F.IIP | F.COLCLAMP | F.ABE, fbw: 0, sx1: 130, sy1: 80 });
		const v = () => vert(int(0, 130), int(0, 80), 0, colour());
		draw(3, 0, [v(), v(), v()]);
		draw(6, 0, [v(), v()]);
		// Past local memory's end, round to its start.
		state(1, { flags: F.IIP | F.COLCLAMP | Z, fbp: 500 * 32, zbp: 200 * 32, fbw: 4 });
		draw(6, 1, [v(), v()]);
		draw(3, 1, [vert(0, 0, 5, colour()), vert(250, 10, 900000, colour()), vert(30, 300, 77, colour())]);
	},
	copies() {
		const same = [[0, 0x30, 0], [1, 0x31, 1], [2, 0x0a, 0x32, 0x3a], [0x13, 0x1b, 0x13], [0x14, 0x24, 0x2c, 0x14]];
		for (let k = 0; k < 14; k++) {
			const f = pick(...same);
			const cw = pick(int(1, 100), 128, 300), ch = int(1, 90);
			rec(8, 32 * int(0, 3), pick(6, 8, 10), pick(...f), 8192 + 32 * int(0, 9) + (f[0] === 0 ? int(0, 31) : 0), pick(6, 8, 10), pick(...f),
				int(0, 60), int(0, 60), int(0, 60), int(0, 60), cw, ch);
			if (k % 4 === 0) rec(6, 1, pick(0, 1, 2, 0x0a, 0x12), 8192, 8, int(0, 9), int(0, 9), int(1, 512), int(1, 200), k, ...new Array(16).fill(0));
		}
	},
	// Equal depths, whose weights' sum the f64s round low, and the largest.
	depth() {
		for (let i = 0; i < 8; i++) {
			const z = pick(0xffffffff, 0x80000000, 0xffffff, 0x12345678, 1, 65535);
			state(i, { flags: F.IIP | F.COLCLAMP | Z, zpsm: pick(0x30, 0x31, 0x32), ztst: pick(1, 2, 3), sx1: 160, sy1: 100 });
			const v = () => vert(int(-160, 2600) / 16, int(-160, 1700) / 16, rnd() < 0.7 ? z : z >>> 1, colour());
			draw(3, i, [v(), v(), v(), v(), v(), v()]);
		}
	},
};

fs.mkdirSync(out, { recursive: true });
for (const name in CASES) {
	if (process.env.CASES && !process.env.CASES.split(",").includes(name)) continue;
	for (let k = 0; k < (name === "full" || name === "shuffle8000" ? 1 : +seeds); k++) {
		seed = 7919 * (k + 1) + name.length * 104729 + name.charCodeAt(0);
		const initial = new Uint32Array(VRAM_WORDS);
		for (let i = 0; i < VRAM_WORDS; i++) initial[i] = Math.floor(rnd() * 4294967296);
		w = [];
		const clut = Array.from({ length: 512 }, () => Math.floor(rnd() * 4294967296));
		rec(2, 0, ...clut);
		CASES[name]();
		const stream = Uint32Array.from(w);
		const g = new Gs(initial.slice());
		g.run(stream);
		const parts = [Uint32Array.of(0x31535347, VRAM_WORDS), initial, Uint32Array.of(stream.length), stream, g.v, Uint32Array.of(g.pics.length)];
		for (const p of g.pics) parts.push(Uint32Array.of(p.w, p.h), p.px);
		fs.writeFileSync(path.join(out, `edge_${name}_${k}.gss`), Buffer.concat(parts.map((p) => Buffer.from(p.buffer, p.byteOffset, p.byteLength))));
		console.log(`edge_${name}_${k}: ${stream.length} words`);
	}
}
