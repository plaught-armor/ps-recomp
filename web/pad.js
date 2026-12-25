// The touch pad: a whole controller drawn on the page over (or, held
// upright, under) the picture. The main thread takes the touches and gives
// play.js a gamepad of the standard mapping, which goes into the control
// buffer as a real one does, inside the touch event: no mouse events and no
// wait for the next frame.
//
// Every event reads all fingers now on the pad (TouchEvent.targetTouches),
// so a lift the browser never told of cannot leave a button held. What a
// finger does is set where it lands:
//   - on the d-pad it steers the d-pad until lifted, however far it slides;
//   - on a button it holds that button, and slides from one to the next (a
//     finger between two face buttons holds both);
//   - anywhere else on the left or right it is that side's stick. The stick
//     floats: its middle is where the finger lands, and follows a finger
//     that outruns its reach.
//
// Places come from the launcher (web/launcher.js place), which the app lays
// its pad out with too, or from this file's own layout without it, for the
// screen's size and safe area, sideways and upright apart. The player can move, size and hide each control (edit);
// that, the opacity and the rest of the settings stay in localStorage.
//
// The page around it (web/phone.css) gives it the look of the disc's console.

// Buttons of the standard mapping (play.js SDL_BUTTON_OF_STANDARD).
import { PAD_ROOM } from "./launcher.js";
import { own } from "./own.js";

export const B = {
	SOUTH: 0, EAST: 1, WEST: 2, NORTH: 3, L1: 4, R1: 5, L2: 6, R2: 7,
	SELECT: 8, START: 9, L3: 10, R3: 11, UP: 12, DOWN: 13, LEFT: 14, RIGHT: 15,
};
const BUTTONS = 17;

// The smallest a finger's target gets, across (px).
export const TARGET_MIN = 48;
// How far outside a button a finger still holds it (px), where the launcher
// does not say.
const SLACK = 10;
// As in the app (core/touch.odin): how far from a face button's middle, in its
// radii, a finger holds it, and from the d-pad's middle.
const FACE_REACH = 1.45, DPAD_REACH = 1.35;
// A finger down this near a stick, in its radii, leans it where it stands;
// the cap moves by this part of the radius.
const STICK_NEAR = 2.2, STICK_LEAN = 0.42;
// The smallest a finger's target gets with the launcher's places, slack and
// all (px).
const TARGET_LEAST = 44;
// A finger between two face buttons holds both when it is this much nearer
// one than the other at most (px).
const BOTH = 9;
// A press lasts at least this long: a tap shorter than a game's tick (two
// or three vblanks) still reaches it.
export const HOLD_MS = 50;
// The part of a stick's reach from which it leans all the way.
const FULL = 0.94;
// The middle of the screen, as a part of its width, that is no stick's.
const NO_STICK = 0.08;

export const DEFAULTS = {
	opacity: { landscape: 0.6, portrait: 1 },
	size: 1, // all controls, 0.8 to 1.3
	dead: 0.12, // of the stick's reach
	floating: true,
	vibrate: true,
	layout: { landscape: {}, portrait: {} }, // id -> {x, y: parts of the screen, s: scale, off}
};

// The controls and their sizes at scale 1 (px): r a radius, w and h a bar's.
const CONTROLS = [
	{ id: "l2", kind: "bar", w: 72, h: 48, button: B.L2, mark: "L2", name: "L2" },
	{ id: "l1", kind: "bar", w: 72, h: 48, button: B.L1, mark: "L1", name: "L1" },
	{ id: "r1", kind: "bar", w: 72, h: 48, button: B.R1, mark: "R1", name: "R1" },
	{ id: "r2", kind: "bar", w: 72, h: 48, button: B.R2, mark: "R2", name: "R2" },
	{ id: "dpad", kind: "dpad", r: 72, name: "D-pad" },
	{ id: "face", kind: "face", r: 75, name: "Face buttons" },
	{ id: "lstick", kind: "stick", r: 58, side: 0, name: "Left stick" },
	{ id: "rstick", kind: "stick", r: 58, side: 1, name: "Right stick" },
	{ id: "l3", kind: "round", r: 24, button: B.L3, mark: "L3", name: "L3" },
	{ id: "r3", kind: "round", r: 24, button: B.R3, mark: "R3", name: "R3" },
	{ id: "select", kind: "bar", w: 60, h: 48, button: B.SELECT, mark: "select", name: "Select", small: true },
	{ id: "start", kind: "bar", w: 60, h: 48, button: B.START, mark: "start", name: "Start", small: true },
	// The PS1 pad's own, which is no button of the gamepad.
	{ id: "analog", kind: "analog", w: 70, h: 48, button: -1, mark: "analog", name: "Analog", small: true },
];
// The face buttons: where in the cluster (parts of its r), and the mark.
const FACE_AT = 48 / 75, FACE_R = 27 / 75;
export const FACE = [
	{ button: B.NORTH, x: 0, y: -1, name: "Triangle", cls: "tri", d: "M12 4 21 19H3z" },
	{ button: B.EAST, x: 1, y: 0, name: "Circle", cls: "cir", d: "M12 3.5a8.5 8.5 0 1 0 0 17a8.5 8.5 0 1 0 0-17z" },
	{ button: B.SOUTH, x: 0, y: 1, name: "Cross", cls: "cro", d: "M5 5 19 19M19 5 5 19" },
	{ button: B.WEST, x: -1, y: 0, name: "Square", cls: "squ", d: "M5 5h14v14H5z" },
];

// The launcher's kinds (docs/launcher-module.md) each control is made of; the
// first gives its place, or HOLLOW the d-pad's and the face buttons' own.
const KINDS = { dpad: [4, 5, 6, 7], face: [3, 1, 0, 2], lstick: [17], rstick: [18], l1: [8], r1: [9], l2: [10], r2: [11], l3: [12], r3: [13], select: [14], start: [15], analog: [21] };
const RING = 17, CAP = 18, CAP_PART = { x: 0, y: 0, w: 0.62, h: 0.62 };
const DPAD = 16, MENU = 19, PICTURE = 20, ANALOG_ON = 22, UNIT = 24;
// The controls a PS1 pad in digital mode has not. Its left stick is the d-pad.
const OF_ANALOG = new Set(["rstick", "l3", "r3"]);

const HAS = { both: true, analog: false };

const clamp = (v, lo, hi) => Math.max(lo, Math.min(hi, v));

// The controls' places on a screen of w by h px with safe area `safe`
// ({top, right, bottom, left}): {portrait, picture: {x, y, w, h},
// menu: {x, y, hw, hh}, slack, controls: [{...CONTROLS row, x, y (its middle), hw, hh
// (half its size), u (its scale), off, gone (this pad has it not; off too), at
// and fr (a face button's middle and radius, of hw)}]}. places: the launcher's,
// {w, h, safe, size} to its rows of [x, y, hw, hh], else this file's own.
// has: what the pad has, {both, analog} (TouchPad.setHas); no part has another
// place for it.
export function padLayout(w, h, safe, settings = DEFAULTS, places = null, has = HAS) {
	const gone = (id) => (id === "analog" ? !has.analog : !has.both && OF_ANALOG.has(id));
	if (places) return placed(w, h, safe, settings, places, gone);
	const portrait = h > w;
	const user = clamp(settings.size, 0.8, 1.3);
	let u = clamp(Math.min(w, h) / 393, 0.9, 1.35) * user;
	// The notch's inset leaves room of its own; a flat edge needs a margin.
	const edge = portrait ? 8 : 12;
	const left = Math.max(safe.left - 6, edge), right = w - Math.max(safe.right - 6, edge);
	const bottom = h - Math.max(safe.bottom, 10);
	let top = Math.max(safe.top, 8);
	const picture = { x: 0, y: 0, w, h };
	// Shoulders, d-pad, stick and the gaps between, one above the other.
	const GAPS = 14;
	const column = (u) => 48 * Math.max(u, 1) + (144 + 116) * u + GAPS;
	const at = new Map();
	const put = (id, x, y, k) => at.set(id, { x, y, u: k });
	const mirror = (l, r, dx, y, k) => {
		put(l, left + dx, y, k);
		put(r, right - dx, y, k);
	};
	if (portrait) {
		picture.y = safe.top;
		picture.h = Math.round(Math.min(w * 3 / 4, h - safe.top - (h - bottom) - column(u) - 12));
		top = picture.y + picture.h + 10;
	}
	const room = bottom - top;
	if (column(u) > room) u = Math.max(0.6, u > 1 && (room - GAPS) / 308 >= 1 ? (room - GAPS) / 308 : (room - GAPS - 48) / 260);
	const k = Math.max(u, 1); // the plain buttons, never under TARGET_MIN
	const slack = Math.max(0, room - column(u));
	const lift = slack * (portrait ? 0.35 : 0.3), gap = GAPS / 2 + (portrait ? slack * 0.2 : 0);
	const stickY = bottom - lift - 58 * u;
	const padY = stickY - 58 * u - gap - 72 * u;
	const barY = padY - 72 * u - gap - 24 * k;
	mirror("l2", "r2", 36 * k, barY, k);
	mirror("l1", "r1", (72 + 4 + 36) * k, barY, k);
	mirror("dpad", "face", 75 * u, padY, u);
	if (portrait) {
		// Two rows between the sticks, which go to the edges to make room.
		mirror("lstick", "rstick", 58 * u, stickY, u);
		const mid = w / 2, dx = Math.min(33 * k, (right - left - 232 * u) / 4), dy = 27 * k;
		put("select", mid - dx, stickY - dy, k);
		put("start", mid + dx, stickY - dy, k);
		put("l3", mid - dx, stickY + dy, k);
		put("r3", mid + dx, stickY + dy, k);
	} else {
		mirror("lstick", "rstick", 75 * u, stickY, u);
		mirror("l3", "r3", 156 * u + 24 * k, bottom - 24 * k, k);
		put("select", w / 2 - 38 * k, bottom - 24 * k, k);
		put("start", w / 2 + 38 * k, bottom - 24 * k, k);
	}
	// Upright between the d-pad and the face buttons, else beside the menu's.
	if (portrait) put("analog", w / 2, stickY - 54 * k - 27 * k, k);
	else put("analog", w / 2 + 34 + 35 * k, Math.max(safe.top, 4) + 24 * k, k);
	const own = settings.layout?.[portrait ? "portrait" : "landscape"] ?? {};
	const controls = CONTROLS.map((c) => {
		const p = { ...at.get(c.id) }, mine = own[c.id];
		if (mine?.s) p.u *= clamp(mine.s, 0.6, 2);
		// No button gets under TARGET_MIN, whatever the scale.
		const least = c.kind === "face" ? 24 / (FACE_R * c.r) : c.kind === "dpad" ? 60 / c.r : c.kind === "stick" ? 40 / c.r : TARGET_MIN / Math.min(c.w ?? 2 * c.r, c.h ?? 2 * c.r);
		p.u = Math.max(p.u, least);
		if (mine?.x !== undefined) {
			p.x = mine.x * w;
			p.y = mine.y * h;
		}
		// Whole on the screen, wherever it was put.
		const hw = (c.w ? c.w / 2 : c.r) * p.u, hh = (c.h ? c.h / 2 : c.r) * p.u;
		p.x = clamp(p.x, Math.min(hw, w / 2), Math.max(w - hw, w / 2));
		p.y = clamp(p.y, Math.min(hh, h / 2), Math.max(h - hh, h / 2));
		return { ...c, ...p, hw, hh, gone: gone(c.id), off: !!mine?.off || gone(c.id), at: FACE_AT, fr: FACE_R };
	});
	// The page's menu button, between the shoulders or at the top.
	const menu = menuAt({ x: w / 2, y: portrait ? at.get("l1").y : Math.max(safe.top, 4) + 24, hw: 24, hh: 24 }, own.menu, w, h, safe);
	return { w, h, portrait, picture, menu, controls, slack: SLACK };
}

// The menu button at `p`, or where and how large the player has it (mine).
// The game is left through it: it is never hidden, and stays in the safe area.
function menuAt(p, mine, w, h, safe) {
	const s = mine?.s ? clamp(mine.s, 1, 2) : 1, hw = p.hw * s, hh = p.hh * s;
	const x = mine?.x === undefined ? p.x : clamp(mine.x * w, safe.left + hw, w - safe.right - hw);
	const y = mine?.y === undefined ? p.y : clamp(mine.y * h, safe.top + hh, h - safe.bottom - hh);
	return { id: "menu", name: "Menu", x, y, hw, hh };
}

// The launcher's places, with what the player moved.
function placed(w, h, safe, settings, places, gone) {
	const portrait = h > w, rows = places(w, h, safe, clamp(settings.size, 0.8, 1.3));
	const [u, slack] = rows[UNIT], own = settings.layout?.[portrait ? "portrait" : "landscape"] ?? {};
	const [px, py, pw, ph] = rows[PICTURE];
	const controls = CONTROLS.map((c) => {
		const kinds = KINDS[c.id], mine = own[c.id];
		if (gone(c.id)) return { ...c, x: 0, y: 0, hw: 0, hh: 0, u, off: true, gone: true, at: 0, fr: 0, parts: [], over: false };
		let [x, y, hw, hh] = rows[c.kind === "dpad" ? DPAD : kinds[0]], at = 0, fr = 0;
		if (c.kind === "face") {
			// Triangle over cross, circle right of square.
			const [t, r, b] = kinds.map((k) => rows[k]);
			[x, y] = [t[0], (t[1] + b[1]) / 2];
			hw = hh = r[0] - x + r[2];
			[at, fr] = [(r[0] - x) / hw, r[2] / hw];
		}
		const parts = kinds.map((k) => ({ kind: k, x: (rows[k][0] - x) / hw, y: (rows[k][1] - y) / hh, w: rows[k][2] / hw, h: rows[k][3] / hh }));
		// Made smaller, it is still enough for a finger.
		const least = Math.min(1, (TARGET_LEAST / 2 - (c.kind === "stick" ? 0 : slack)) / (c.kind === "face" ? fr * hw : c.kind === "dpad" ? 0.33 * hw : Math.min(hw, hh)));
		const s = mine?.s ? Math.max(clamp(mine.s, 0.6, 2), least) : 1;
		[hw, hh] = [hw * s, hh * s];
		if (mine?.x !== undefined) {
			x = clamp(mine.x * w, Math.min(hw, w / 2), Math.max(w - hw, w / 2));
			y = clamp(mine.y * h, Math.min(hh, h / 2), Math.max(h - hh, h / 2));
		}
		// Over the picture it is seen through.
		const over = Math.abs(x - px) < hw + pw && Math.abs(y - py) < hh + ph;
		return { ...c, x, y, hw, hh, u: u * s, off: !!mine?.off, gone: false, at, fr, parts, over };
	});
	const picture = portrait ? { x: px - pw, y: py - ph, w: 2 * pw, h: 2 * ph } : { x: 0, y: 0, w, h };
	const [mx, my, mw, mh] = rows[MENU];
	const menu = menuAt({ x: mx, y: my, hw: mw, hh: mh }, own.menu, w, h, safe);
	menu.over = Math.abs(menu.x - px) < menu.hw + pw && Math.abs(menu.y - py) < menu.hh + ph;
	return { w, h, portrait, picture, menu, controls, slack, placed: true };
}

const bit = (b) => 1 << b;

// The d-pad directions a finger at (vx, vy) from the middle of a d-pad of
// radius r holds, as button bits: none in the middle, each arm 120 degrees,
// so neighbours share 30.
export function dpadBits(vx, vy, r) {
	const d = Math.hypot(vx, vy);
	if (d < 0.16 * r) return 0;
	return (vx > d / 2 ? bit(B.RIGHT) : 0) | (vx < -d / 2 ? bit(B.LEFT) : 0) | (vy > d / 2 ? bit(B.DOWN) : 0) | (vy < -d / 2 ? bit(B.UP) : 0);
}

// The buttons a finger at (x, y) holds, as bits: the nearest in reach, and a
// second face button when it is between the two.
export function buttonBits(layout, x, y) {
	if (layout.placed && layout.controls.some((c) => c.kind === "stick" && !c.off && Math.hypot(x - c.x, y - c.y) < c.hw)) return 0; // the stick's
	const slack = layout.slack;
	let best = Infinity, bits = 0;
	for (const c of layout.controls) {
		if (c.off) continue;
		if (c.kind === "bar" || c.kind === "round") {
			const d = c.kind === "bar" ? Math.hypot(Math.max(Math.abs(x - c.x) - c.hw, 0), Math.max(Math.abs(y - c.y) - c.hh, 0)) : Math.max(Math.hypot(x - c.x, y - c.y) - c.hw, 0);
			if (d < slack && d < best) [best, bits] = [d, bit(c.button)];
		} else if (c.kind === "face") {
			const near = FACE.map((f) => ({ f, d: Math.hypot(x - c.x - f.x * c.at * c.hw, y - c.y - f.y * c.at * c.hw) })).sort((a, b) => a.d - b.d);
			const r = c.fr * c.hw, reach = layout.placed ? (FACE_REACH - 1) * r : slack, d = Math.max(near[0].d - r, 0);
			if (d >= reach || d >= best) continue;
			best = d;
			bits = bit(near[0].f.button);
			// Not in the cluster's middle, where all four are as near.
			const middle = Math.hypot(x - c.x, y - c.y) < 0.25 * c.hw;
			if (!middle && near[1].d - near[0].d < BOTH && near[1].d - r < reach) bits |= bit(near[1].f.button);
		}
	}
	return bits;
}

// Where a stick leans, [x, y] in -1..1, for a finger (vx, vy) px from its
// middle: nothing inside the dead part, then evenly from 0 up to 1.
export function stickTilt(vx, vy, reach, dead) {
	const d = Math.hypot(vx, vy) / reach;
	if (d <= dead || d === 0) return [0, 0];
	const m = Math.min(1, (d - dead) / (FULL - dead));
	return [(vx / reach / d) * m, (vy / reach / d) * m];
}

const KEY = own("ps-recomp-pad");

export function loadSettings() {
	const s = structuredClone(DEFAULTS);
	try {
		const got = JSON.parse(localStorage.getItem(KEY) ?? "{}");
		for (const k of ["size", "dead"]) if (Number.isFinite(got[k])) s[k] = got[k];
		for (const k of ["floating", "vibrate"]) if (typeof got[k] === "boolean") s[k] = got[k];
		for (const o of ["landscape", "portrait"]) {
			if (Number.isFinite(got.opacity?.[o])) s.opacity[o] = clamp(got.opacity[o], 0.1, 1);
			for (const id of [...CONTROLS.map((c) => c.id), "menu"]) {
				const p = got.layout?.[o]?.[id];
				if (p && typeof p === "object") s.layout[o][id] = p;
			}
		}
	} catch {
		// Not readable: the defaults.
	}
	return s;
}

const SVG = "http://www.w3.org/2000/svg";
const svg = (viewBox, cls) => {
	const e = document.createElementNS(SVG, "svg");
	e.setAttribute("viewBox", viewBox);
	if (cls) e.setAttribute("class", cls);
	return e;
};
const path = (d, cls, turn) => {
	const e = document.createElementNS(SVG, "path");
	e.setAttribute("d", d);
	if (cls) e.setAttribute("class", cls);
	if (turn !== undefined) e.setAttribute("transform", `rotate(${turn})`);
	return e;
};
// A face button's shape, FACE's row.
export const shape = ({ cls, d }) => {
	const e = svg("0 0 24 24", cls);
	e.append(path(d));
	return e;
};
// What a screen reader says of a drawn control.
const named = (e, name) => {
	e.setAttribute("role", "img");
	e.setAttribute("aria-label", name);
	return e;
};
const el = (tag, cls, text) => {
	const e = document.createElement(tag);
	if (cls) e.className = cls;
	if (text !== undefined) e.textContent = text;
	return e;
};

export class TouchPad {
	// root: the element the pad fills (positioned, the whole screen).
	// onchange(): the gamepad changed; called inside the touch event.
	// picture(rect): where the picture goes, at each new layout.
	constructor(root, { onchange, picture }) {
		this.settings = loadSettings();
		this.onchange = onchange;
		this.picture = picture;
		this.root = root;
		this.layer = el("div", "pad");
		this.layer.hidden = true;
		this.layer.setAttribute("role", "group");
		this.layer.setAttribute("aria-label", "Touch controls");
		this.nodes = new Map(); // id -> {box, parts}
		for (const c of CONTROLS) this.nodes.set(c.id, this.build(c));
		root.append(this.layer);
		this.fingers = new Map(); // Touch.identifier -> what it does
		this.bits = 0;
		this.sticks = [[0, 0], [0, 0]];
		this.since = new Float64Array(BUTTONS); // when each button went down
		this.shown = -1; // the bits as drawn
		this.editing = false;
		this.picked = null; // edit: the control last touched
		this.active = false;
		this.has = HAS;
		this.layout = null;
		this.canVibrate = typeof navigator.vibrate === "function";
		this.rumbling = 0; // performance.now() until which the game rumbles
		// Of the last 512 touch events, ms: from the time stamp to the handler,
		// and from there until the state was in the control buffer.
		this.latency = [];
		this.gamepad = {
			id: "Touch pad",
			index: -2,
			mapping: "standard",
			connected: true,
			type: 4, // SDL_GameControllerType PS4: the games' own button names
			buttons: Array.from({ length: BUTTONS }, () => ({ pressed: false, value: 0 })),
			axes: [0, 0, 0, 0],
			vibrationActuator: this.canVibrate ? { playEffect: (_kind, e) => this.rumble(e) } : null,
		};
		const on = (e) => this.touch(e);
		for (const t of ["touchstart", "touchmove", "touchend", "touchcancel"]) this.layer.addEventListener(t, on, { passive: false });
		// Whatever is left of the browser's own gestures here.
		for (const t of ["contextmenu", "gesturestart", "gesturechange", "dblclick", "selectstart"]) {
			this.layer.addEventListener(t, (e) => e.preventDefault());
		}
		new ResizeObserver(() => this.place()).observe(root);
		addEventListener("orientationchange", () => this.place());
	}

	// The controls' pictures are the launcher's (web/launcher.js).
	drawn(face) {
		this.face = face;
		this.places = (...a) => face.place(...a);
		this.layer.classList.add("drawn");
		for (const [id, node] of this.nodes) node.art = this.art(id, node);
		if (this.layout) this.place();
	}

	// ps1: the light grey controller.
	setSkin(ps1) {
		this.ps1 = ps1;
		if (this.layout) this.place();
	}

	// What the pad has (as the app's, psx/host/touch.odin): both sticks with L3
	// and R3, or the left stick alone, and the PS1's ANALOG, lit with both. No
	// part moves, so a finger keeps what it holds that is still there.
	setHas(both, analog) {
		if (both === this.has.both && analog === this.has.analog) return;
		this.has = { both, analog };
		this.nodes.get("analog").box.classList.toggle("lit", both);
		if (!this.layout) return;
		this.place();
		for (const [id, f] of this.fingers) {
			if (f.stick?.off || (f.kind === "analog" && !analog)) this.fingers.set(id, { kind: "none", bits: 0 });
			else if (f.kind === "button" && !both) f.bits &= ~(bit(B.L3) | bit(B.R3));
		}
		this.apply(performance.now());
	}

	// What is drawn of a control: {the picture's kind, its element, whether it
	// can be held}.
	art(id, { box, parts }) {
		const c = CONTROLS.find((c) => c.id === id), all = [];
		const add = (kind, button = -1, name, into = box) => {
			const e = el("div", "art");
			if (name) named(e, name);
			if (into === box) box.append(e);
			else into.replaceChildren(e);
			if (button >= 0) parts.push([button, e]);
			all.push({ kind, e, held: button >= 0 || kind === CAP });
		};
		if (c.kind === "face") {
			FACE.forEach((f, i) => add(KINDS.face[i], f.button, f.name));
		} else if (c.kind === "dpad") {
			[[B.UP, "Up"], [B.RIGHT, "Right"], [B.DOWN, "Down"], [B.LEFT, "Left"]].forEach(([b, name], i) => add(KINDS.dpad[i], b, name));
		} else if (c.kind === "stick") {
			add(RING);
			add(CAP, -1, undefined, parts[0][1]);
		} else {
			add(KINDS[id][0], c.button, c.name);
			// Held, it has no bit of its own.
			if (id === "analog") Object.assign(all[0], { held: true, lit: false });
		}
		return all;
	}

	// Paints a control's pictures for its size now. While fingers size it, the
	// last ones are stretched.
	paint(c) {
		const skin = (this.ps1 ? 1 : 0) + (c.over ? 2 : 0), sizing = this.editing && this.drags?.size > 0;
		if (c.gone) return;
		for (const a of this.nodes.get(c.id).art) {
			if (c.id === "analog") a.lit = this.has.both;
			const p = a.kind === CAP ? CAP_PART : a.kind === RING ? c.parts[0] : c.parts.find((p) => p.kind === a.kind);
			const w = p.w * 2 * c.hw * PAD_ROOM, h = p.h * 2 * c.hh * PAD_ROOM;
			Object.assign(a.e.style, { width: `${w}px`, height: `${h}px`, left: `calc(50% + ${p.x * c.hw - w / 2}px)`, top: `calc(50% + ${p.y * c.hh - h / 2}px)` });
			const key = `${skin} ${w} ${h} ${devicePixelRatio} ${a.lit}`;
			if (key === a.key || (sizing && a.key)) continue;
			a.key = key;
			a.e.replaceChildren(...[false, true].slice(0, a.held ? 2 : 1).map((held) => this.face.pad(a.lit ? ANALOG_ON : a.kind, w, h, skin, held)));
		}
	}

	save() {
		try {
			localStorage.setItem(KEY, JSON.stringify(this.settings));
		} catch {
			// No storage: the settings last as long as the page.
		}
	}

	orient() {
		return this.layout?.portrait ? "portrait" : "landscape";
	}

	// Shows the pad and takes touches, or neither (a real gamepad is there).
	setActive(on) {
		if (on === this.active) return;
		this.active = on;
		this.layer.hidden = !on;
		this.release();
	}

	// Lets go of everything.
	release() {
		this.fingers.clear();
		this.since.fill(0);
		this.apply(performance.now(), true);
	}

	build(c) {
		const box = el("div", `ctl ${c.kind}${c.small ? " small" : ""}`);
		box.dataset.id = c.id;
		const parts = [];
		if (c.kind === "face") {
			for (const f of FACE) {
				const b = named(el("div", "key"), f.name);
				b.append(shape(f));
				// The cluster is 200 units across for the style sheet: parts of it.
				b.style.left = `${50 + f.x * FACE_AT * 50}%`;
				b.style.top = `${50 + f.y * FACE_AT * 50}%`;
				b.style.width = b.style.height = `${FACE_R * 100}%`;
				parts.push([f.button, b]);
				box.append(b);
			}
		} else if (c.kind === "dpad") {
			// Four keys, each with a point to the middle.
			for (const [b, turn, name] of [[B.UP, 0, "Up"], [B.RIGHT, 90, "Right"], [B.DOWN, 180, "Down"], [B.LEFT, 270, "Left"]]) {
				const arm = named(svg("-72 -72 144 144", "arm"), name);
				const key = document.createElementNS(SVG, "g");
				key.setAttribute("transform", `rotate(${turn})`);
				key.append(path("M-20-71h40l4 4v36l-24 25-24-25v-36z", "arm-key"), path("M-19-68.5h38", "arm-lip"), path("M0-57l7 11h-14z", "arm-mark"));
				arm.append(key);
				parts.push([b, arm]);
				box.append(arm);
			}
		} else if (c.kind === "stick") {
			const nub = named(el("div", "nub"), c.name);
			box.append(nub);
			parts.push([-1, nub]);
		} else {
			const b = named(el("div", "key"), c.name);
			b.append(el("span", "", c.small ? "" : c.mark));
			box.append(b);
			if (c.small) box.append(el("span", "word", c.mark));
			parts.push([c.button, b]);
		}
		this.layer.append(box);
		return { box, parts };
	}

	// The safe area: the style sheet puts env(safe-area-inset-*) in --sa*.
	safe() {
		const s = getComputedStyle(this.root);
		const px = (side) => parseFloat(s.getPropertyValue(`padding-${side}`)) || 0;
		return { top: px("top"), right: px("right"), bottom: px("bottom"), left: px("left") };
	}

	place() {
		const w = this.root.clientWidth, h = this.root.clientHeight;
		if (!w || !h) return;
		const before = this.layout?.portrait;
		this.layout = padLayout(w, h, this.safe(), this.settings, this.places, this.has);
		if (before !== undefined && before !== this.layout.portrait) this.release();
		for (const f of this.fingers.values()) if (f.stick) f.stick = this.control(f.stick.id);
		for (const c of this.layout.controls) {
			const { box } = this.nodes.get(c.id);
			box.style.width = `${2 * c.hw}px`;
			box.style.height = `${2 * c.hh}px`;
			box.style.fontSize = `${Math.round((c.small ? 13 : c.kind === "face" ? 20 : 15) * Math.sqrt(c.u))}px`;
			box.classList.toggle("off", c.off);
			box.hidden = c.gone;
			if (this.face) this.paint(c);
			box.classList.toggle("picked", this.editing && this.picked === c.id);
			this.move(c, c.x, c.y);
		}
		// The launcher's pictures for over a game's are seen through already.
		const seen = this.settings.opacity[this.orient()];
		this.layer.style.setProperty("--pad-opacity", String(this.face && !this.layout.portrait ? Math.min(1, seen / DEFAULTS.opacity.landscape) : seen));
		this.layer.classList.toggle("editing", this.editing);
		this.picture(this.layout.picture, this.layout.portrait);
	}

	move(c, x, y) {
		this.nodes.get(c.id).box.style.transform = `translate(${x - c.hw}px, ${y - c.hh}px)`;
	}

	control(id) {
		return id === "menu" ? this.layout.menu : this.layout.controls.find((c) => c.id === id);
	}

	// ---- play ----

	touch(e) {
		if (e.cancelable) e.preventDefault();
		if (!this.layout) return;
		if (this.editing) return this.editTouch(e);
		const box = this.layer.getBoundingClientRect();
		const now = performance.now();
		const down = new Set();
		for (const t of e.targetTouches) {
			down.add(t.identifier);
			const x = t.clientX - box.left, y = t.clientY - box.top;
			let f = this.fingers.get(t.identifier);
			if (!f) this.fingers.set(t.identifier, (f = this.land(x, y)));
			this.steer(f, x, y);
		}
		let analog = false;
		for (const [id, f] of this.fingers) {
			if (down.has(id)) continue;
			analog ||= f.kind === "analog" && f.on && e.type === "touchend";
			this.fingers.delete(id);
		}
		if (analog) this.onanalog?.();
		this.apply(now);
		if (this.latency.push([now - e.timeStamp, performance.now() - now]) > 512) this.latency.shift();
	}

	// Whether a finger is on ANALOG, or beside it and on no other.
	onAnalog(x, y) {
		const c = this.control("analog"), L = this.layout;
		if (c.off || L.controls.some((s) => s.kind === "stick" && !s.off && Math.hypot(x - s.x, y - s.y) < s.hw)) return false;
		const ox = Math.abs(x - c.x) - c.hw, oy = Math.abs(y - c.y) - c.hh, d = this.control("dpad");
		if (ox <= 0 && oy <= 0) return true;
		return ox <= L.slack && oy <= L.slack && buttonBits(L, x, y) === 0 && (d.off || Math.hypot(x - d.x, y - d.y) > d.hw);
	}

	// What a finger landing at (x, y) does.
	land(x, y) {
		if (this.onAnalog(x, y)) return { kind: "analog", bits: 0 };
		const d = this.control("dpad"), ring = this.layout.placed && this.layout.controls.some((c) => c.kind === "stick" && !c.off && Math.hypot(x - c.x, y - c.y) < c.hw);
		const on = this.layout.placed ? !ring && Math.hypot(x - d.x, y - d.y) <= DPAD_REACH * d.hw : Math.abs(x - d.x) <= d.hw + SLACK && Math.abs(y - d.y) <= d.hh + SLACK;
		if (!d.off && on && (!this.layout.placed || buttonBits(this.layout, x, y) === 0)) return { kind: "dpad", bits: 0 };
		if (buttonBits(this.layout, x, y) !== 0) return { kind: "button", bits: 0 };
		const L = this.layout;
		// Upright, the picture is no stick; sideways its middle is not.
		if (L.portrait && y < L.picture.y + L.picture.h) return { kind: "none", bits: 0 };
		if (Math.abs(x - L.w / 2) < NO_STICK * L.w / 2) return { kind: "none", bits: 0 };
		const c = this.control(x < L.w / 2 ? "lstick" : "rstick");
		if (c.off || [...this.fingers.values()].some((f) => f.stick === c)) return { kind: "none", bits: 0 };
		const f = { kind: "stick", bits: 0, stick: c, side: c.side, x: c.x, y: c.y, tilt: [0, 0], near: this.layout.placed && Math.hypot(x - c.x, y - c.y) < STICK_NEAR * c.hw };
		if (this.settings.floating) {
			f.x = x;
			f.y = y;
		} else if (Math.hypot(x - c.x, y - c.y) > c.hw * 1.4) {
			return { kind: "none", bits: 0 };
		}
		return f;
	}

	steer(f, x, y) {
		if (f.kind === "dpad") {
			const d = this.control("dpad");
			f.bits = dpadBits(x - d.x, y - d.y, d.hw);
		} else if (f.kind === "analog") {
			f.on = this.onAnalog(x, y); // it acts once lifted there
		} else if (f.kind === "button") {
			f.bits = buttonBits(this.layout, x, y);
		} else if (f.kind === "stick") {
			const reach = f.stick.hw;
			const vx = x - f.x, vy = y - f.y, d = Math.hypot(vx, vy);
			if (this.settings.floating && d > reach) {
				f.x += (vx / d) * (d - reach);
				f.y += (vy / d) * (d - reach);
			}
			f.tilt = stickTilt(x - f.x, y - f.y, reach, this.settings.dead);
			f.nub = [clamp(x - f.x, -reach, reach), clamp(y - f.y, -reach, reach)];
		}
	}

	// The fingers' sum into the gamepad, the control buffer and the drawing.
	apply(now, force = false) {
		let bits = 0;
		const sticks = [[0, 0], [0, 0]];
		for (const f of this.fingers.values()) {
			bits |= f.bits;
			if (f.kind === "stick") sticks[f.side] = f.tilt;
		}
		const fresh = bits & ~this.bits;
		for (let b = 0; b < BUTTONS; b++) {
			if (fresh & bit(b)) this.since[b] = now;
			else if (this.bits & bit(b) && !(bits & bit(b)) && now - this.since[b] < HOLD_MS && !force) bits |= bit(b);
		}
		const moved = sticks.some((s, i) => s[0] !== this.sticks[i][0] || s[1] !== this.sticks[i][1]);
		if (!force && bits === this.bits && !moved) return;
		this.bits = bits;
		this.sticks = sticks;
		const g = this.gamepad;
		for (let b = 0; b < BUTTONS; b++) {
			g.buttons[b].pressed = (bits & bit(b)) !== 0;
			g.buttons[b].value = bits & bit(b) ? 1 : 0;
		}
		g.axes[0] = sticks[0][0];
		g.axes[1] = sticks[0][1];
		g.axes[2] = sticks[1][0];
		g.axes[3] = sticks[1][1];
		this.onchange();
		if (fresh && this.settings.vibrate && this.canVibrate && now > this.rumbling) navigator.vibrate(8);
	}

	// Once a frame: ends the presses HOLD_MS kept, and draws.
	tick(now) {
		if (!this.active || !this.layout || this.editing) return;
		this.apply(now);
		this.draw();
	}

	draw() {
		if (this.bits !== this.shown) {
			for (const { parts } of this.nodes.values())
				for (const [b, node] of parts) if (b >= 0) node.classList.toggle("on", (this.bits & bit(b)) !== 0);
			this.shown = this.bits;
		}
		const held = [...this.fingers.values()].some((f) => f.kind === "analog");
		for (const e of this.nodes.get("analog").box.children) e.classList.toggle("on", held);
		for (const id of ["lstick", "rstick"]) {
			const c = this.control(id), { box, parts } = this.nodes.get(id), nub = parts[0][1];
			const f = [...this.fingers.values()].find((g) => g.stick === c);
			const key = f ? `${f.x},${f.y},${f.nub}` : "";
			if (key === c.drawn) continue;
			c.drawn = key;
			const stays = !f || f.near, lean = this.layout.placed ? STICK_LEAN : 1;
			this.move(c, stays ? c.x : f.x, stays ? c.y : f.y);
			nub.style.transform = f ? `translate(${f.nub[0] * lean}px, ${f.nub[1] * lean}px)` : "";
			box.classList.toggle("on", !!f);
			if (this.face) nub.firstChild.classList.toggle("on", !!f);
		}
	}

	// The game's rumble on the phone's own motor, where the browser lets a
	// page drive it (not Safari). It is on or off: no strength.
	rumble({ duration, strongMagnitude, weakMagnitude }) {
		if (this.settings.vibrate && this.active) {
			const on = strongMagnitude > 0.2 || weakMagnitude > 0;
			this.rumbling = on ? performance.now() + duration : 0;
			navigator.vibrate(on ? duration : 0);
		}
		return Promise.resolve();
	}

	// ---- edit: move, size and hide the controls ----

	setEditing(on) {
		this.release();
		this.editing = on;
		this.picked = null;
		this.drags = new Map(); // Touch.identifier -> {id, dx, dy}
		this.place();
	}

	mine(id) {
		return (this.settings.layout[this.orient()][id] ??= {});
	}

	editTouch(e) {
		const box = this.layer.getBoundingClientRect();
		const live = new Set();
		for (const t of e.targetTouches) {
			live.add(t.identifier);
			const x = t.clientX - box.left, y = t.clientY - box.top;
			let g = this.drags.get(t.identifier);
			if (!g) {
				const dist = (c) => Math.hypot(Math.max(Math.abs(x - c.x) - c.hw, 0), Math.max(Math.abs(y - c.y) - c.hh, 0));
				const c = [...this.layout.controls.filter((c) => !c.gone), this.layout.menu].sort((a, b) => dist(a) - dist(b))[0];
				// A second finger near none sizes the one the first holds.
				const held = this.picked && [...this.drags.values()].some((o) => o.id === this.picked);
				const id = dist(c) < 16 ? c.id : held ? this.picked : null;
				const p = id && this.control(id);
				g = id ? { id, dx: x - p.x, dy: y - p.y, x, y } : { id: null };
				this.drags.set(t.identifier, g);
				if (id) this.picked = id;
			}
			g.x = x;
			g.y = y;
		}
		for (const id of this.drags.keys()) if (!live.has(id)) this.drags.delete(id);
		const by = new Map();
		for (const g of this.drags.values()) if (g.id) by.set(g.id, [...(by.get(g.id) ?? []), g]);
		for (const [id, gs] of by) {
			const m = this.mine(id), c = this.control(id);
			if (gs.length >= 2) {
				// Pinch: the size follows the fingers' distance.
				const d = Math.hypot(gs[0].x - gs[1].x, gs[0].y - gs[1].y);
				gs[0].pinch ??= { d, s: m.s ?? 1 };
				m.s = clamp(gs[0].pinch.s * d / gs[0].pinch.d, 0.6, 2);
			} else if (!gs[0].pinch) {
				m.x = clamp(gs[0].x - gs[0].dx, c.hw, this.layout.w - c.hw) / this.layout.w;
				m.y = clamp(gs[0].y - gs[0].dy, c.hh, this.layout.h - c.hh) / this.layout.h;
			}
		}
		this.place();
		this.onpick?.(this.picked);
		if (e.targetTouches.length === 0) this.save();
	}

	resize(by) {
		if (!this.picked) return;
		const m = this.mine(this.picked);
		m.s = clamp((m.s ?? 1) + by, 0.6, 2);
		this.save();
		this.place();
	}

	toggleOff() {
		if (!this.picked || this.picked === "menu") return;
		const m = this.mine(this.picked);
		m.off = !m.off;
		this.save();
		this.place();
	}

	reset() {
		this.settings.layout[this.orient()] = {};
		this.picked = null;
		this.save();
		this.place();
	}

	nameOf(id) {
		return this.control(id)?.name ?? "";
	}
}
