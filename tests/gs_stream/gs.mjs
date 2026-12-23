// The GS stream's reference consumer in JavaScript, written from
// docs/gs-stream.md alone: every record drawn on a 4 MiB local memory of
// its own, one pixel at a time and with the software GS's rounding (f32 by
// Math.fround). Slow; it checks streams, producers and other consumers.

const f = Math.fround;
export const VRAM_WORDS = 1 << 20;
const M32 = VRAM_WORDS - 1;

// Swizzles: a pixel's place in a block and a block's in a page, from the
// bits of its coordinates (docs/gs-stream.md).
const table = (h, w, fn) => Array.from({ length: h }, (_, y) => Uint16Array.from({ length: w }, (_, x) => fn(x, y)));
// Interleaved bits: x0 y0 x1 y1 x2 y2 and so on, as [axis, bit].
const mix = (order) => (x, y) => order.reduce((a, [ax, b], i) => a | ((((ax ? y : x) >> b) & 1) << i), 0);
const X = (b) => [0, b];
const Y = (b) => [1, b];
const BLOCK32 = table(4, 8, mix([X(0), Y(0), X(1), Y(1), X(2)]));
const BLOCK16 = table(8, 4, mix([Y(0), X(0), Y(1), X(1), Y(2)]));
const BLOCK16S = table(8, 4, mix([Y(0), X(0), Y(2), Y(1), X(1)]));
const COL32 = table(8, 8, mix([X(0), Y(0), X(1), X(2), Y(1), Y(2)]));
const COL16 = table(8, 16, mix([X(3), X(0), Y(0), X(1), X(2), Y(1), Y(2)]));
// PSMT8 and PSMT4 columns are 4 rows tall; the lower two rows of an even
// column and the upper two of an odd one exchange x's bit 2.
const column = (order, size) => (x, y) => {
	const col = y >> 2;
	return col * size + mix(order)(x ^ (((y >> 1) ^ col) & 1 ? 4 : 0), y & 3);
};
const COL8 = table(16, 16, column([Y(1), X(3), X(0), Y(0), X(1), X(2)], 64));
const COL4 = table(16, 32, column([Y(1), X(3), X(4), X(0), Y(0), X(1), X(2)], 128));

const wide = (psm) => psm === 0 || psm === 1 || psm === 0x30 || psm === 0x31;
const zx = (psm) => ((psm & 0x30) === 0x30 ? 24 : 0);

const addr32 = (psm, bp, bw, x, y) => (((bp + ((y >> 5) * bw + (x >> 6)) * 32 + (BLOCK32[(y >> 3) & 3][(x >> 3) & 7] ^ zx(psm))) << 6) + COL32[y & 7][x & 7]) & M32;
const addr16 = (psm, bp, bw, x, y) => {
	const t = psm === 0x0a || psm === 0x3a ? BLOCK16S : BLOCK16;
	return (((bp + ((y >> 6) * bw + (x >> 6)) * 32 + (t[(y >> 3) & 7][(x >> 4) & 3] ^ zx(psm))) << 7) + COL16[y & 7][x & 15]) & (2 * VRAM_WORDS - 1);
};
const addr8 = (bp, bw, x, y) => (((bp + ((y >> 6) * (bw >> 1) + (x >> 7)) * 32 + BLOCK32[(y >> 4) & 3][(x >> 4) & 7]) << 8) + COL8[y & 15][x & 15]) & (4 * VRAM_WORDS - 1);
const addr4 = (bp, bw, x, y) => (((bp + ((y >> 7) * (bw >> 1) + (x >> 7)) * 32 + BLOCK16[(y >> 4) & 7][(x >> 5) & 3]) << 9) + COL4[y & 15][x & 31]) & (8 * VRAM_WORDS - 1);

const asF = new Float32Array(1);
const asU = new Uint32Array(asF.buffer);
const bitsOf = (v) => ((asF[0] = v), asU[0]);
const div256 = (x) => (x + ((x >> 31) & 255)) >> 8;
const clampI = (v, lo, hi) => Math.min(Math.max(v, lo), hi);

export class Gs {
	// shadow: a Uint32Array READBACK pages are copied to, or null.
	constructor(vram, shadow = null) {
		this.v = vram;
		this.v16 = new Uint16Array(vram.buffer, vram.byteOffset, 2 * VRAM_WORDS);
		this.v8 = new Uint8Array(vram.buffer, vram.byteOffset, 4 * VRAM_WORDS);
		this.shadow = shadow;
		this.states = [];
		this.cluts = [];
		this.pics = [];
		this.count = {};
		this.clut = null;
		this.onReadback = () => {};
		this.onFrame = () => {};
		this.onScanout = () => {};
	}

	read(psm, bp, bw, x, y) {
		const v = this.v;
		switch (psm) {
			case 0: case 0x30: return v[addr32(psm, bp, bw, x, y)];
			case 1: case 0x31: return v[addr32(psm, bp, bw, x, y)] & 0xffffff;
			case 2: case 0x0a: case 0x32: case 0x3a: return this.v16[addr16(psm, bp, bw, x, y)];
			case 0x13: return this.v8[addr8(bp, bw, x, y)];
			case 0x14: {
				const n = addr4(bp, bw, x, y);
				return (this.v8[n >> 1] >> ((n & 1) * 4)) & 15;
			}
			case 0x1b: return v[addr32(0, bp, bw, x, y)] >>> 24;
			case 0x24: return (v[addr32(0, bp, bw, x, y)] >>> 24) & 15;
			case 0x2c: return v[addr32(0, bp, bw, x, y)] >>> 28;
		}
		return 0;
	}

	write(psm, bp, bw, x, y, c) {
		const v = this.v;
		let a;
		switch (psm) {
			case 0: case 0x30: v[addr32(psm, bp, bw, x, y)] = c; return;
			case 1: case 0x31: a = addr32(psm, bp, bw, x, y); v[a] = (v[a] & 0xff000000) | (c & 0xffffff); return;
			case 2: case 0x0a: case 0x32: case 0x3a: this.v16[addr16(psm, bp, bw, x, y)] = c; return;
			case 0x13: this.v8[addr8(bp, bw, x, y)] = c; return;
			case 0x14: {
				const n = addr4(bp, bw, x, y);
				const sh = (n & 1) * 4;
				this.v8[n >> 1] = (this.v8[n >> 1] & ~(15 << sh)) | ((c & 15) << sh);
				return;
			}
			case 0x1b: a = addr32(0, bp, bw, x, y); v[a] = (v[a] & 0xffffff) | (c << 24); return;
			case 0x24: a = addr32(0, bp, bw, x, y); v[a] = (v[a] & 0xf0ffffff) | ((c & 15) << 24); return;
			case 0x2c: a = addr32(0, bp, bw, x, y); v[a] = (v[a] & 0x0fffffff) | ((c & 15) << 28); return;
		}
	}

	// Runs the record at w[i]; returns its length in words. Throws on one
	// that breaks the format.
	record(w, i) {
		const op = w[i] & 0xff;
		const n = w[i] >>> 8;
		const need = (ok, what) => {
			if (!ok) throw new Error(`gs stream: word ${i}: op ${op}, ${n} words: ${what}`);
		};
		need(n >= 1 && i + n <= w.length, "length");
		need(op === 0 || n <= 32768, "longer than 32768 words");
		this.count[op] = (this.count[op] ?? 0) + 1;
		const r = w.subarray(i, i + n);
		switch (op) {
			case 0: break;
			case 1:
				need(n === 66 && r[1] < 64, "STATE");
				this.states[r[1]] = this.state(r.slice(2));
				break;
			case 2:
				need(n === 514 && r[1] < 16, "CLUT");
				this.cluts[r[1]] = r.slice(2);
				break;
			case 3: {
				const per = { 0: 1, 1: 2, 3: 3, 6: 2 }[r[1]];
				need(per && r[4] > 0 && r[4] % per === 0 && n === 5 + 10 * r[4], "DRAW");
				const c = this.states[r[2]];
				need(c, `DRAW in state ${r[2]}, never sent`);
				need(!c.tidx || this.cluts[r[3]], `DRAW with CLUT ${r[3]}, never sent`);
				this.clut = this.cluts[r[3]];
				this.draw(c, r[1], per, r.subarray(5));
				break;
			}
			case 4: {
				need(r[1] >= 1 && r[1] <= 254 && n === 2 + 129 * r[1], "UPLOAD");
				const seen = new Set();
				for (let b = 0, p = 2; b < r[1]; b++, p += 129) {
					need(r[p] < 16384 && !seen.has(r[p]), `UPLOAD block ${r[p]}`);
					seen.add(r[p]);
					const at = r[p] * 64;
					for (let k = 0; k < 64; k++) {
						const m = r[p + 65 + k];
						this.v[at + k] = (this.v[at + k] & ~m) | (r[p + 1 + k] & m);
					}
				}
				break;
			}
			case 5:
				need(n === 18, "READBACK");
				for (let p = 0; p < 512; p++) {
					if ((r[1 + (p >> 5)] >>> (p & 31)) & 1) this.shadow?.set(this.v.subarray(p * 2048, p * 2048 + 2048), p * 2048);
				}
				this.onReadback(r[17]);
				break;
			case 6: {
				need(n === 26, "SCANOUT");
				if (r[1] & 1) this.pics.push(this.picture(r));
				this.onScanout(r);
				break;
			}
			case 7:
				need(n === 2, "FRAME");
				this.onFrame(r[1]);
				break;
			case 8: {
				need(n === 13, "COPY");
				const [, sbp, sbw, spsm, dbp, dbw, dpsm, sx, sy, dx, dy, cw, ch] = r;
				for (let y = 0; y < ch; y++) {
					for (let x = 0; x < cw; x++) {
						this.write(dpsm, dbp, dbw, (dx + x) & 2047, (dy + y) & 2047, this.read(spsm, sbp, sbw, (sx + x) & 2047, (sy + y) & 2047));
					}
				}
				break;
			}
			default: need(false, "unknown op");
		}
		return n;
	}

	run(w) {
		for (let i = 0; i < w.length; ) i += this.record(w, i);
	}

	picture(r) {
		const [, , psm, fbp, fbw, dbx, dby, w, h] = r;
		const px = new Uint32Array(w * h);
		for (let y = 0; y < h; y++) {
			for (let x = 0; x < w; x++) {
				let c = this.read(psm, fbp, fbw, dbx + x, dby + y);
				if (psm === 2 || psm === 0x0a) c = ((c & 0x1f) << 3) | ((c & 0x3e0) << 6) | ((c & 0x7c00) << 9);
				px[y * w + x] = c | 0xff000000;
			}
		}
		return { w, h, px };
	}

	state(s) {
		const fl = (i) => ((s[0] >>> i) & 1) === 1;
		const c = {
			iip: fl(0), tme: fl(1), fge: fl(2), abe: fl(3), fst: fl(4), ate: fl(5), date: fl(6), datm: fl(7), zte: fl(8), zmsk: fl(9),
			pabe: fl(10), fba: fl(11), colclamp: fl(12), tcc: fl(16), bilinear: fl(17), flat: fl(18), aem: fl(19), lcm: fl(20), fb32: fl(21),
			fbp: s[1], fbw: s[2], fpsm: s[3], fmsk: s[5], zbp: s[6], zpsm: s[7], sx0: s[8], sx1: s[9], sy0: s[10], sy1: s[11],
			atst: s[12], aref: s[13], afail: s[14], ztst: s[15], a: s[16], b: s[17], c: s[18], d: s[19], fix: s[20], scan: s[21],
			fog: [s[22] & 255, (s[22] >> 8) & 255, (s[22] >> 16) & 255],
			tpsm: s[24], tw: s[25], th: s[26], tfx: s[27], cpsm: s[28], csa: s[29], wms: s[30], wmt: s[31],
			minu: s[32], maxu: s[33], minv: s[34], maxv: s[35], ta0: s[36], ta1: s[37], mxl: s[38], mmin: s[39], l: s[40], k: s[41] | 0,
			mtbp: s.slice(42, 49), mtbw: s.slice(49, 56), zmax: s[56], tidx: s[57] === 1,
		};
		if (c.fb32 !== wide(c.fpsm)) throw new Error("gs stream: STATE: fb32");
		return c;
	}

	// ------------------------------------------------------ rasteriser

	draw(c, kind, per, w) {
		const i32 = new Int32Array(w.buffer, w.byteOffset, w.length);
		const fl = new Float32Array(w.buffer, w.byteOffset, w.length);
		const vert = (p) => ({
			x: i32[p] / 16, y: i32[p + 1] / 16, z: w[p + 2],
			c: [w[p + 3] & 255, (w[p + 3] >> 8) & 255, (w[p + 3] >> 16) & 255, w[p + 3] >>> 24],
			s: fl[p + 4], t: fl[p + 5], q: fl[p + 6], u: fl[p + 7], v: fl[p + 8], fog: fl[p + 9],
		});
		for (let p = 0; p < w.length; p += 10 * per) {
			const a = vert(p);
			if (kind === 0) {
				this.plot(c, Math.floor(a.x), Math.floor(a.y), a.z, a.c, a.s, a.t, a.q, a.u, a.v, a.fog);
				continue;
			}
			const b = vert(p + 10);
			if (kind === 1) this.line(c, a, b);
			else if (kind === 6) this.sprite(c, a, b);
			else this.tri(c, a, b, vert(p + 20));
		}
	}

	// A pixel inside the scissor and not masked by SCANMSK, its texel
	// coordinates from S, T, Q or U, V.
	plot(c, x, y, z, col, s, t, q, u, v, fog) {
		if (x < c.sx0 || x > c.sx1 || y < c.sy0 || y > c.sy1 || (c.scan >= 2 && (y & 1) === c.scan - 2)) return;
		let tu = u;
		let tv = v;
		let lod = 0;
		if (c.tme) {
			if (!c.fst) {
				const d = q !== 0 ? q : 1;
				tu = f(f(s / d) * c.tw);
				tv = f(f(t / d) * c.th);
			}
			if (!c.flat) {
				if (!c.lcm) lod = clampI((127 << 23) - bitsOf(f(Math.abs(c.fst ? 1 : q))), -16 << 23, 16 << 23) << c.l;
				lod = (lod + (c.k << 19)) | 0;
			}
		}
		this.pixel(c, x, y, z, col, tu, tv, lod, fog);
	}

	line(c, a, b) {
		const n = Math.trunc(Math.max(Math.abs(f(b.x - a.x)), Math.abs(f(b.y - a.y))));
		for (let i = 0; i < n; i++) {
			const k = f(i / n);
			const at = (p, q) => f(p + f(f(q - p) * k));
			const col = c.iip ? a.c.map((v, j) => at(v, b.c[j])) : b.c;
			this.plot(c, Math.floor(at(a.x, b.x)), Math.floor(at(a.y, b.y)), a.z + (b.z - a.z) * k, col,
				at(a.s, b.s), at(a.t, b.t), at(a.q, b.q), at(a.u, b.u), at(a.v, b.v), at(a.fog, b.fog));
		}
	}

	sprite(c, a, b) {
		const x0 = Math.min(a.x, b.x);
		const x1 = Math.max(a.x, b.x);
		const y0 = Math.min(a.y, b.y);
		const y1 = Math.max(a.y, b.y);
		if (x1 <= x0 || y1 <= y0) return;
		const [l, r] = a.x > b.x ? [b, a] : [a, b];
		const [t, u] = a.y > b.y ? [b, a] : [a, b];
		const mix = (p, q, k) => f(p + f(f(q - p) * k));
		for (let y = Math.max(Math.ceil(y0), c.sy0); y <= Math.min(Math.ceil(y1) - 1, c.sy1); y++) {
			const fy = f(f(y - y0) / f(y1 - y0));
			const vv = mix(t.v, u.v, fy);
			const tt = mix(t.t, u.t, fy);
			for (let x = Math.max(Math.ceil(x0), c.sx0); x <= Math.min(Math.ceil(x1) - 1, c.sx1); x++) {
				const fx = f(f(x - x0) / f(x1 - x0));
				this.plot(c, x, y, b.z, b.c, mix(l.s, r.s, fx), tt, b.q, mix(l.u, r.u, fx), vv, b.fog);
			}
		}
	}

	tri(c, v0, v1, v2) {
		const a = v0;
		let b = v1;
		let d = v2;
		let area = (b.x - a.x) * (d.y - a.y) - (b.y - a.y) * (d.x - a.x);
		if (area === 0) return;
		if (area < 0) {
			[b, d] = [d, b];
			area = -area;
		}
		const inv = 1 / area;
		const edge = (p, q) => {
			const dx = q.x - p.x;
			const dy = q.y - p.y;
			const own = dy < 0 || (dy === 0 && dx > 0);
			return (x, y) => {
				const w = dx * (y - p.y) - dy * (x - p.x);
				return w > 0 || (w === 0 && own) ? w : -1;
			};
		};
		const ea = edge(b, d);
		const eb = edge(d, a);
		const ed = edge(a, b);
		const yEnd = Math.min(Math.floor(Math.max(a.y, b.y, d.y)), c.sy1);
		const xEnd = Math.min(Math.floor(Math.max(a.x, b.x, d.x)), c.sx1);
		for (let y = Math.max(Math.ceil(Math.min(a.y, b.y, d.y)), c.sy0); y <= yEnd; y++) {
			for (let x = Math.max(Math.ceil(Math.min(a.x, b.x, d.x)), c.sx0); x <= xEnd; x++) {
				const w0 = ea(x, y);
				const w1 = eb(x, y);
				const w2 = ed(x, y);
				if (w0 < 0 || w1 < 0 || w2 < 0) continue;
				const l0 = w0 * inv;
				const l1 = w1 * inv;
				const l2 = w2 * inv;
				const [f0, f1, f2] = [f(l0), f(l1), f(l2)];
				const at = (p, q, r) => f(f(f(p * f0) + f(q * f1)) + f(r * f2));
				const col = c.iip ? a.c.map((v, j) => at(v, b.c[j], d.c[j])) : v2.c;
				this.plot(c, x, y, a.z * l0 + b.z * l1 + d.z * l2, col,
					at(a.s, b.s, d.s), at(a.t, b.t, d.t), at(a.q, b.q, d.q), at(a.u, b.u, d.u), at(a.v, b.v, d.v), at(a.fog, b.fog, d.fog));
			}
		}
	}

	// --------------------------------------------------------- texture

	expand16(c, v) {
		const a = v & 0x8000 ? c.ta1 : c.aem && (v & 0x7fff) === 0 ? 0 : c.ta0;
		return [(v & 0x1f) << 3, ((v >> 5) & 0x1f) << 3, ((v >> 10) & 0x1f) << 3, a];
	}

	texel(c, n, x, y) {
		const raw = this.read(c.tpsm, c.mtbp[n], c.mtbw[n], x, y);
		const four = (v) => [v & 255, (v >> 8) & 255, (v >> 16) & 255, v >>> 24];
		if (!c.tidx) {
			if (c.tpsm === 0) return four(raw);
			if (c.tpsm === 1) return [raw & 255, (raw >> 8) & 255, (raw >> 16) & 255, c.aem && raw === 0 ? 0 : c.ta0];
			return this.expand16(c, raw);
		}
		const e = this.clut[(c.csa * 16 + raw) & 511];
		return c.cpsm === 0 ? four(e) : this.expand16(c, e & 0xffff);
	}

	level(c, n, tu, tv, bil) {
		const wrap = (mode, size, lo, hi, i) => {
			const s = Math.max(size >> n, 1);
			if (mode === 0) return i & (s - 1);
			if (mode === 1) return clampI(i, 0, s - 1);
			if (mode === 2) return Math.min(Math.max(i, lo >> n), hi >> n);
			return (i & lo) | hi;
		};
		const wx = (i) => wrap(c.wms, c.tw, c.minu, c.maxu, i);
		const wy = (i) => wrap(c.wmt, c.th, c.minv, c.maxv, i);
		let u = f(tu * 2 ** -n);
		let v = f(tv * 2 ** -n);
		if (!bil) return this.texel(c, n, wx(Math.floor(u)), wy(Math.floor(v)));
		u = f(f(u - 0.5) + 1 / 512);
		v = f(f(v - 0.5) + 1 / 512);
		const x = Math.floor(u);
		const y = Math.floor(v);
		const au = Math.trunc(f(f(u - x) * 256));
		const av = Math.trunc(f(f(v - y) * 256));
		const [c00, c10] = [this.texel(c, n, wx(x), wy(y)), this.texel(c, n, wx(x + 1), wy(y))];
		const [c01, c11] = [this.texel(c, n, wx(x), wy(y + 1)), this.texel(c, n, wx(x + 1), wy(y + 1))];
		return c00.map((_, k) => {
			const top = c00[k] + div256((c10[k] - c00[k]) * au);
			const bot = c01[k] + div256((c11[k] - c01[k]) * au);
			return top + div256((bot - top) * av);
		});
	}

	sample(c, u, v, lod) {
		if (lod <= 0) return this.level(c, 0, u, v, c.bilinear);
		const bil = c.mmin === 1 || c.mmin >= 4;
		if (c.mmin === 2 || c.mmin === 4) return this.level(c, Math.min((lod + (1 << 22)) >> 23, c.mxl), u, v, bil);
		if (c.mmin === 3 || c.mmin === 5) {
			const n = Math.min(lod >> 23, c.mxl);
			const p = this.level(c, n, u, v, bil);
			if (n === c.mxl) return p;
			const q = this.level(c, n + 1, u, v, bil);
			const k = (lod >> 15) & 255;
			return p.map((a, j) => a + div256((q[j] - a) * k));
		}
		return this.level(c, 0, u, v, bil);
	}

	// ----------------------------------------------------------- pixel

	pixel(c, x, y, zf, col, u, v, lod, fogf) {
		let [r, g, b, a] = col.map((k) => Math.trunc(f(k + 1 / 256)));
		if (c.tme) {
			const t = this.sample(c, u, v, lod);
			if (c.tfx === 0) {
				[r, g, b] = [r, g, b].map((k, j) => Math.min((t[j] * k) >> 7, 255));
				if (c.tcc) a = Math.min((t[3] * a) >> 7, 255);
			} else if (c.tfx === 1) {
				[r, g, b] = t;
				if (c.tcc) a = t[3];
			} else {
				[r, g, b] = [r, g, b].map((k, j) => Math.min(((t[j] * k) >> 7) + a, 255));
				if (c.tcc) a = c.tfx === 2 ? Math.min(t[3] + a, 255) : t[3];
			}
		}
		if (c.fge) {
			const k = Math.trunc(fogf);
			[r, g, b] = [r, g, b].map((q, j) => (k * q + (255 - k) * c.fog[j]) >> 8);
		}
		let wfb = true;
		let wz = !c.zmsk;
		let wa = true;
		if (c.ate) {
			const pass = [false, true, a < c.aref, a <= c.aref, a === c.aref, a >= c.aref, a > c.aref, a !== c.aref][c.atst];
			if (!pass) {
				if (c.afail === 0) return;
				if (c.afail === 1) wz = false;
				if (c.afail === 2) wfb = false;
				if (c.afail === 3) wz = wa = false;
			}
		}
		const dst = this.read(c.fpsm, c.fbp, c.fbw, x, y);
		if (c.date && ((c.fb32 ? dst >>> 31 : (dst >> 15) & 1) === 1) !== c.datm) return;
		if (c.zte) {
			const z = Math.min(Math.trunc(Math.min(zf, 4294967295)), c.zmax);
			if (c.ztst >= 2) {
				const dz = this.read(c.zpsm, c.zbp, c.fbw, x, y);
				if (c.ztst === 2 ? z < dz : z <= dz) return;
			}
			if (wz) this.write(c.zpsm, c.zbp, c.fbw, x, y, z);
		}
		if (!wfb) return;
		const d = c.fb32
			? [dst & 255, (dst >> 8) & 255, (dst >> 16) & 255, c.fpsm === 1 || c.fpsm === 0x31 ? 0x80 : dst >>> 24]
			: [(dst & 0x1f) << 3, ((dst >> 5) & 0x1f) << 3, ((dst >> 10) & 0x1f) << 3, dst & 0x8000 ? 0x80 : 0];
		let rgb = [r, g, b];
		if (c.abe && !(c.pabe && a < 0x80)) {
			const src = rgb;
			const sel = (n, k) => (n === 0 ? src[k] : n === 1 ? d[k] : 0);
			const al = c.c === 0 ? a : c.c === 1 ? d[3] : c.fix;
			rgb = rgb.map((_, k) => (((sel(c.a, k) - sel(c.b, k)) * al) >> 7) + sel(c.d, k));
		}
		rgb = rgb.map((k) => (c.colclamp ? clampI(k, 0, 255) : k & 255));
		if (c.fba) a |= 0x80;
		if (!wa) a = d[3];
		const out = c.fb32
			? rgb[0] | (rgb[1] << 8) | (rgb[2] << 16) | (a << 24)
			: (rgb[0] >> 3) | ((rgb[1] >> 3) << 5) | ((rgb[2] >> 3) << 10) | (a & 0x80 ? 0x8000 : 0);
		this.write(c.fpsm, c.fbp, c.fbw, x, y, (out & ~c.fmsk) | (dst & c.fmsk));
	}
}

export const swizzle = { BLOCK32, BLOCK16, BLOCK16S, COL32, COL16, COL8, COL4 };
