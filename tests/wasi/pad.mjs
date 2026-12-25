// The touch pad's own sums (web/pad.js), with no browser: where the controls
// go on a range of screens, what a finger holds, and how far a stick leans.
//
//   node tests/wasi/pad.mjs [launcher.wasm]
//
// With launcher.wasm (launcher/wasm/build.sh), the same of the places the
// page has from it.
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";

// web/build.sh writes TRY at the top of own.js.
registerHooks({ load: (url, context, next) => {
	const got = next(url, context);
	return url.endsWith("/web/own.js") ? { ...got, source: `const TRY = null;\n${got.source}` } : got;
} });
const { B, buttonBits, DEFAULTS, dpadBits, padLayout, stickTilt, TARGET_MIN } = await import("../../web/pad.js");

let failed = 0, checks = 0;
const check = (ok, what) => {
	checks++;
	if (!ok) {
		failed++;
		console.log(`FAIL ${what}`);
	}
};
const none = { top: 0, right: 0, bottom: 0, left: 0 };

// Screens in CSS px, their safe areas: installed (whole screen) and in the
// browser (its bars taken off).
const SCREENS = [
	["iPhone 15 Pro sideways, installed", 852, 393, { top: 0, right: 59, bottom: 21, left: 59 }],
	["iPhone 15 Pro sideways, in Safari", 734, 343, { top: 0, right: 0, bottom: 21, left: 0 }],
	["iPhone 15 Pro upright, installed", 393, 852, { top: 59, right: 0, bottom: 34, left: 0 }],
	["iPhone 15 Pro upright, in Safari", 393, 659, none],
	["iPhone SE sideways", 667, 375, none],
	["iPhone SE upright, in Safari", 375, 553, none],
	["iPhone 16 Pro Max sideways", 956, 440, { top: 0, right: 62, bottom: 21, left: 62 }],
	["small Android sideways", 640, 360, none],
	["small Android sideways, in Chrome", 640, 304, none],
	["small Android upright", 360, 640, none],
	["small Android upright, in Chrome", 360, 560, none],
	["Pixel 7 sideways", 915, 412, { top: 0, right: 0, bottom: 0, left: 24 }],
	["Pixel 7 upright", 412, 915, { top: 24, right: 0, bottom: 0, left: 0 }],
	["iPad sideways", 1080, 810, { top: 24, right: 0, bottom: 20, left: 0 }],
	["iPad upright", 810, 1080, { top: 24, right: 0, bottom: 20, left: 0 }],
	["iPad Pro 13 sideways", 1376, 1032, { top: 24, right: 0, bottom: 20, left: 0 }],
];

// What a pad has: a PS2's, and a PS1's in each mode (TouchPad.setHas).
const HAS = [["", { both: true, analog: false }], [" and ANALOG", { both: true, analog: true }], [", the left stick", { both: false, analog: false }], [", the left stick, ANALOG", { both: false, analog: true }]];
const there = (l) => l.controls.filter((c) => !c.gone);
const parts = (l, has) => 9 + (has.both ? 3 : 0) + (has.analog ? 1 : 0) === there(l).length && l.controls.every((c) => c.id !== "lstick" || !c.gone) && l.controls.every((c) => !c.gone || c.off);

for (const [screen, w, h, safe] of SCREENS) for (const [what, has] of HAS) {
	const L = padLayout(w, h, safe, DEFAULTS, null, has), name = screen + what;
	check(parts(L, has), `${name}: its parts are ${there(L).map((c) => c.id)}`);
	L.controls = there(L);
	for (const c of L.controls) {
		const [x0, y0, x1, y1] = [c.x - c.hw, c.y - c.hh, c.x + c.hw, c.y + c.hh];
		check(x0 >= Math.max(0, safe.left - 6.01) && x1 <= w - Math.max(0, safe.right - 6.01) && y0 >= safe.top - 0.01 && y1 <= h - safe.bottom + 0.01,
			`${name}: ${c.id} is outside the safe area: ${[x0, y0, x1, y1].map(Math.round)}`);
		if (L.portrait) check(y0 >= L.picture.y + L.picture.h, `${name}: ${c.id} covers the picture`);
		const across = c.kind === "face" ? 2 * c.hw * 27 / 75 : c.kind === "dpad" ? 2 * c.hw / 3 : 2 * Math.min(c.hw, c.hh);
		check(across >= (c.kind === "dpad" ? 40 : TARGET_MIN) - 0.01, `${name}: ${c.id} is ${across.toFixed(1)} px across`);
	}
	for (let i = 0; i < L.controls.length; i++) for (let j = i + 1; j < L.controls.length; j++) {
		const a = L.controls[i], b = L.controls[j];
		const ox = a.hw + b.hw - Math.abs(a.x - b.x), oy = a.hh + b.hh - Math.abs(a.y - b.y);
		check(ox <= 0.5 || oy <= 0.5, `${name}: ${a.id} and ${b.id} overlap by ${ox.toFixed(1)} x ${oy.toFixed(1)}`);
	}
	const m = L.menu;
	for (const c of L.controls) check(Math.abs(m.x - c.x) >= 24 + c.hw - 0.5 || Math.abs(m.y - c.y) >= 24 + c.hh - 0.5, `${name}: the menu button is under ${c.id}`);
	if (L.portrait) check(L.picture.h >= 0.4 * w, `${name}: the picture is only ${L.picture.h} px high`);
}

// The launcher's places: the same rules, and every control reached from its
// own middle.
const wasm = process.argv[2];
if (wasm) {
	const m = (await WebAssembly.instantiate(readFileSync(wasm), {})).instance.exports;
	m.init(0);
	const places = (w, h, safe, size) => {
		const all = new Float32Array(m.memory.buffer, m.place(w, h, safe.top, safe.right, safe.bottom, safe.left, 1, size, 1), 100);
		return Array.from({ length: 25 }, (_, i) => [...all.subarray(4 * i, 4 * i + 4)]);
	};
	for (const [name, w, h, safe] of SCREENS) for (const size of [0.8, 1, 1.3]) for (const [what, has] of HAS) {
		const L = padLayout(w, h, safe, { ...DEFAULTS, size }, places, has), say = (t) => `${name}${what}, size ${size}, the launcher's: ${t}`;
		check(parts(L, has), say(`its parts are ${there(L).map((c) => c.id)}`));
		// Every part is where it is with both sticks and ANALOG.
		const full = padLayout(w, h, safe, { ...DEFAULTS, size }, places, HAS[1][1]);
		check(there(L).every((c) => { const f = full.controls.find((f) => f.id === c.id); return ["x", "y", "hw", "hh"].every((k) => c[k] === f[k]); }), say("no part has another place"));
		const all = [...there(L), { id: "menu", kind: "bar", ...L.menu }];
		for (const c of all) {
			const box = [c.x - c.hw, c.y - c.hh, w - c.x - c.hw, h - c.y - c.hh];
			check(box[0] >= safe.left - 0.01 && box[1] >= safe.top - 0.01 && box[2] >= safe.right - 0.01 && box[3] >= safe.bottom - 0.01, say(`${c.id} is outside the safe area: ${box.map(Math.round)}`));
			if (L.portrait) check(c.y - c.hh >= L.picture.y + L.picture.h - 0.5, say(`${c.id} covers the picture`));
			const across = c.kind === "face" ? 2 * 1.45 * c.fr * c.hw : c.kind === "dpad" ? 2 * 1.35 * c.hw / 3 : 2 * Math.min(c.hw, c.hh) + (c.kind === "stick" ? 0 : 2 * L.slack);
			check(across >= (c.kind === "dpad" ? 36 : 43.9), say(`${c.id} is ${across.toFixed(1)} px for a finger`));
			if (c.button >= 0) check(buttonBits(L, c.x, c.y) === 1 << c.button, say(`the middle of ${c.id} holds it`));
			if (c.kind === "face") for (const [x, y, b] of [[0, -1, B.NORTH], [1, 0, B.EAST], [0, 1, B.SOUTH], [-1, 0, B.WEST]])
				check(buttonBits(L, c.x + x * c.at * c.hw, c.y + y * c.at * c.hw) === 1 << b, say(`face button ${b}`));
			if (c.kind === "stick" || c.kind === "dpad") check(buttonBits(L, c.x, c.y) === 0, say(`the middle of ${c.id} is no button`));
		}
		for (let i = 0; i < all.length; i++) for (let j = i + 1; j < all.length; j++) {
			const a = all[i], b = all[j], round = (c) => ["round", "stick", "face", "dpad"].includes(c.kind);
			const ox = a.hw + b.hw - Math.abs(a.x - b.x), oy = a.hh + b.hh - Math.abs(a.y - b.y);
			check(ox <= 0.5 || oy <= 0.5 || (round(a) && round(b) && Math.hypot(a.x - b.x, a.y - b.y) >= a.hw + b.hw - 0.5), say(`${a.id} and ${b.id} overlap by ${ox.toFixed(1)} x ${oy.toFixed(1)}`));
		}
		for (const at of [0, 1]) {
			const m = padLayout(w, h, safe, { ...DEFAULTS, size, layout: Object.fromEntries(["landscape", "portrait"].map((o) => [o, { menu: { x: at, y: at, s: 0.6, off: true } }])) }, places, has).menu;
			check(m.x - m.hw >= safe.left - 0.01 && m.y - m.hh >= safe.top - 0.01 && m.x + m.hw <= w - safe.right + 0.01 && m.y + m.hh <= h - safe.bottom + 0.01 && m.hw >= L.menu.hw && !m.off, say("the menu button, put in a corner, is whole and in the safe area"));
		}
		// Moved and sized by the player.
		const mine = { ...DEFAULTS, size, layout: { landscape: { l1: { x: 0.5, y: 0.5, s: 2 }, face: { s: 0.6 } }, portrait: { l1: { x: 0.5, y: 0.5, s: 2 }, face: { s: 0.6 } } } };
		const M = padLayout(w, h, safe, mine, places, has), one = (l, id) => l.controls.find((c) => c.id === id);
		check(Math.abs(one(M, "l1").x - w / 2) < 0.01 && Math.abs(one(M, "l1").hw - 2 * one(L, "l1").hw) < 0.01 && one(M, "dpad").x === one(L, "dpad").x, say("a control the player moved and sized is there, the others as they were"));
	}
}

// What a finger holds.
const L = padLayout(852, 393, SCREENS[0][3]);
const at = (id) => L.controls.find((c) => c.id === id);
const bit = (...b) => b.reduce((m, x) => m | (1 << x), 0);
for (const [id, b] of [["l1", B.L1], ["l2", B.L2], ["r1", B.R1], ["r2", B.R2], ["l3", B.L3], ["r3", B.R3], ["select", B.SELECT], ["start", B.START]])
	check(buttonBits(L, at(id).x, at(id).y) === bit(b), `the middle of ${id} holds it`);
const f = at("face"), d = 48 / 75 * f.hw;
for (const [x, y, b] of [[0, -1, B.NORTH], [1, 0, B.EAST], [0, 1, B.SOUTH], [-1, 0, B.WEST]])
	check(buttonBits(L, f.x + x * d, f.y + y * d) === bit(b), `face button ${b}`);
check(buttonBits(L, f.x - d / 2, f.y + d / 2) === bit(B.SOUTH, B.WEST), "between two face buttons holds both");
check(buttonBits(L, f.x, f.y) !== bit(B.SOUTH, B.NORTH), "the face cluster's middle holds no opposite pair");
check(buttonBits(L, L.w / 2, L.h / 2) === 0, "the picture's middle holds nothing");
for (const [x, y, b] of [[0, -50, [B.UP]], [50, 0, [B.RIGHT]], [0, 50, [B.DOWN]], [-50, 0, [B.LEFT]], [40, -40, [B.UP, B.RIGHT]], [-40, 40, [B.DOWN, B.LEFT]], [3, 3, []]])
	check(dpadBits(x, y, 72) === bit(...b), `d-pad at ${x}, ${y}`);

// The stick: still in the dead part, full at its reach, round, in steps.
const dead = DEFAULTS.dead;
check(stickTilt(0, 0, 58, dead).join() === "0,0" && stickTilt(58 * dead * 0.99, 0, 58, dead).join() === "0,0", "the dead part is still");
check(stickTilt(58, 0, 58, dead)[0] === 1 && stickTilt(0, -58, 58, dead)[1] === -1, "full at its reach");
let last = 0;
for (let x = 0; x <= 58; x += 0.5) {
	const v = stickTilt(x, 0, 58, dead)[0];
	check(v >= last && v <= 1, `the lean grows with the finger at ${x}`);
	last = v;
}
for (let a = 0; a < 360; a += 7) {
	const [x, y] = stickTilt(80 * Math.cos(a * Math.PI / 180), 80 * Math.sin(a * Math.PI / 180), 58, dead);
	check(Math.abs(Math.hypot(x, y) - 1) < 1e-9, `full at ${a} degrees`);
}

console.log(`${checks - failed} of ${checks} checks pass`);
process.exit(failed ? 1 : 0);
