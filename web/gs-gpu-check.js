// The WebGPU GS's check of itself (web/gs-gpu.js), before it draws a game
// nobody asked it to draw: a few small scenes, of random but valid states,
// which must come out as the software GS draws them, local memory and the
// picture, word for word. The scenes are made as the Android player's are
// (ps2/gs/gsc_live.odin there); the software GS's answer is kept here as two
// hashes, which tests/gsgpu/check.mjs makes again with tests/gs_stream/gs.mjs.
import { OP, VRAM_WORDS } from "./gs-gpu.js";

export const WANT = {
	memory: "1fd30b6fc8cf0e5fc0a78a641d068516",
	picture: "b86fb5a62a512908ede069a4dda47845",
};

// Pipelines of their own the check compiles, at most: they are made from the
// same text as the rest, so a few show what the compiler does with it.
const OWN = 6;
const SCENES = 96;
// Pages the scenes draw at, eight one after another on each, so that what
// comes later leaves something of the first to see: the frame, and the depth
// 16 on. The texels are at TEXELS.
const PLACES = [0, 32, 64, 96, 160, 192, 224, 256, 288, 320, 352, 384];
const TEXELS = 128;

const CT32 = 0, CT24 = 1, CT16 = 2, CT16S = 0x0a, T8 = 0x13, T4 = 0x14, T8H = 0x1b, T4HH = 0x2c;
const Z32 = 0x30, Z24 = 0x31, Z16 = 0x32, Z16S = 0x3a;
const TME = 1 << 1;
const KINDS = [[3, 3], [3, 3], [6, 2], [6, 2], [1, 2], [0, 1]]; // the primitive, its vertices

const float = new DataView(new ArrayBuffer(4));
const bits = (f) => {
	float.setFloat32(0, f);
	return float.getUint32(0);
};

// The scenes' stream, for local memory that is zero before it.
export function checkStream() {
	const U64 = (1n << 64n) - 1n;
	let s64 = 0x5053324753430001n;
	const rnd = () => {
		s64 ^= s64 >> 12n;
		s64 ^= (s64 << 25n) & U64;
		s64 ^= s64 >> 27n;
		return Number(((s64 * 0x2545f4914f6cdd1dn) & U64) >> 32n);
	};
	const one = (...of) => of[rnd() % of.length];
	const w = [];
	const op = (kind, words) => w.push((kind | (words << 8)) >>> 0);

	// A random context drawing 256 x 128 pixels at a page, its texture the
	// noise, or the frame.
	const state = (slot, feedback, page) => {
		const s = new Array(64).fill(0);
		let f = rnd() & ~((1 << 9) | (1 << 18) | (1 << 20));
		s[1] = page * 32;
		s[2] = 4;
		s[3] = one(CT32, CT32, CT24, CT16, CT16S);
		if (rnd() % 4 === 0) s[4] = rnd();
		const narrow = s[3] === CT16 || s[3] === CT16S;
		s[5] = narrow ? ((s[4] >>> 3) & 0x1f) | ((s[4] >>> 6) & 0x3e0) | ((s[4] >>> 9) & 0x7c00) | ((s[4] >>> 16) & 0x8000) : s[4];
		s[6] = (page + 16) * 32;
		s[7] = one(Z32, Z24, Z16, Z16S);
		s[8] = rnd() % 9;
		s[9] = 255 - (rnd() % 9);
		s[10] = rnd() % 9;
		s[11] = 127 - (rnd() % 9);
		s[12] = rnd() % 8;
		s[13] = rnd() & 255;
		s[14] = rnd() % 4;
		s[15] = 1 + (rnd() % 3);
		for (let i = 16; i < 20; i++) s[i] = rnd() % 3;
		s[20] = rnd() & 255;
		s[22] = rnd() & 0xffffff;
		s[56] = s[7] === Z32 ? 0xffffffff : s[7] === Z24 ? 0xffffff : 0xffff;
		f &= 0x1fffff;
		if (feedback) f |= TME;
		const write = (f & 256) !== 0, read = write && s[15] >= 2;
		f = (f & ~((1 << 14) | (1 << 15))) | (1 << 13) | (+read << 14) | (+write << 15) | (+!narrow << 21);
		if (f & TME) {
			s[24] = feedback ? s[3] : one(CT32, CT24, CT16, T8, T4, T8H, T4HH);
			s[25] = 1 << (4 + (rnd() % 4));
			s[26] = 1 << (4 + (rnd() % 4));
			s[27] = rnd() % 4;
			s[28] = one(0, CT16);
			s[29] = rnd() % 16;
			s[30] = rnd() % 4;
			s[31] = rnd() % 4;
			s[32] = rnd() % 16;
			s[33] = 16 + (rnd() % 100);
			s[34] = rnd() % 16;
			s[35] = 16 + (rnd() % 100);
			s[36] = rnd() & 255;
			s[37] = rnd() & 255;
			s[42] = (feedback ? page : TEXELS) * 32;
			s[49] = feedback ? 4 : 2;
			f |= 1 << 18;
			if ([T8, T4, T8H, T4HH].includes(s[24])) s[57] = 1;
			s[61] = +feedback;
		}
		s[0] = f;
		op(OP.STATE, 66);
		w.push(slot, ...s);
	};

	// Texels: eight pages of noise, and a CLUT of it.
	for (let p = 0; p < 8; p++) {
		op(OP.UPLOAD, 2 + 129 * 32);
		w.push(32);
		for (let b = 0; b < 32; b++) {
			w.push((TEXELS + p) * 32 + b);
			for (let i = 0; i < 64; i++) w.push(rnd());
			for (let i = 0; i < 64; i++) w.push(0xffffffff);
		}
	}
	op(OP.CLUT, 514);
	w.push(0);
	for (let i = 0; i < 512; i++) w.push(rnd());
	for (let scene = 0; scene < SCENES; scene++) {
		const slot = scene % 64;
		state(slot, scene % 6 === 5, PLACES[scene >> 3]);
		const [kind, each] = KINDS[rnd() % KINDS.length];
		const n = (3 + (rnd() % 6)) * each;
		op(OP.DRAW, 5 + 10 * n);
		w.push(kind, slot, 0, n);
		for (let i = 0; i < n; i++) {
			let x = (rnd() % (280 * 16)) - 12 * 16, y = (rnd() % (150 * 16)) - 11 * 16;
			if (kind === 6 && i % 2 === 1 && scene % 2 === 0) { // some small, on whole pixels
				const at = w.length - 10;
				x = (w[at] | 0) + (1 + (rnd() % 40)) * 16;
				y = (w[at + 1] | 0) + (1 + (rnd() % 40)) * 16;
			}
			const q = 1 + (rnd() % 64) / 32;
			const z = rnd();
			w.push(x >>> 0, y >>> 0, z >>> (rnd() % 9), rnd());
			w.push(bits((rnd() % 512) / 128), bits((rnd() % 512) / 128), bits(q));
			w.push(bits((rnd() % 4096) / 16), bits((rnd() % 4096) / 16), bits(rnd() & 255));
		}
	}
	op(OP.SCANOUT, 26);
	w.push(1, CT32, 0, 4, 0, 0, 256, 128, ...new Array(17).fill(0));
	return Uint32Array.from(w);
}

export async function hash(words) {
	const h = new Uint8Array(await crypto.subtle.digest("SHA-256", words));
	return [...h.subarray(0, 16)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// What is wrong with the scenes as g draws them, with the pipelines every
// state can use and then with some states' own; "" when nothing is. Leaves
// g's local memory zero.
export async function check(g) {
	const w = checkStream();
	const zero = new Uint32Array(VRAM_WORDS);
	const { specialize } = g.opts;
	const draw = async (how) => {
		g.opts.specialize = how;
		g.writeVram(zero);
		g.exec(w);
		if (how === "ahead") return "";
		const memory = await hash(await g.readVram());
		const picture = await hash((await g.readScreen()).data);
		return memory !== WANT.memory ? "memory" : picture !== WANT.picture ? "the picture" : "";
	};
	g.ownMax = OWN;
	try {
		let bad = await draw("off");
		if (bad) return `${bad} came out wrong`;
		await draw("ahead"); // compiles them side by side
		await g.settled();
		bad = await draw("sync");
		if (bad) return `${bad} came out wrong with a state's own shader`;
		return "";
	} finally {
		g.writeVram(zero);
		g.shown = null;
		g.ownMax = Infinity;
		g.opts.specialize = specialize;
	}
}
