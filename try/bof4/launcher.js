// The launcher itself on the page: launcher.wasm is the native launcher's
// drawing and its answer to each press (docs/launcher-module.md), so the
// page's library is the app's, pixel for pixel. This is its host: a canvas
// of the size the module draws, stretched over the screen, the pointer, keys and controllers passed on,
// and what it asks for (its commands) given to the page (web/phone.js).
//
// The page's own panels (a disc just picked, a problem, the menu of a game)
// stay HTML with their controls' code, and are read from there: the module
// draws them, and a press of a row presses the control. A list of real
// buttons, not seen, follows what the module shows, for screen readers and
// the tab key.
//
// Without the module (an old browser, a file that did not come) load gives
// null and the page shows its own HTML library.

const $ = (id) => document.getElementById(`ph-${id}`);

// The module's actions, by the names phone.js has for a press.
export const ACTIONS = { up: 1, down: 2, left: 3, right: 4, last: 5, next: 6, cross: 7, circle: 10, triangle: 20, square: 21, options: 16, saves: 17 };
const COMMANDS = ["", "quit", "launch", "restart", "add", "export", "remove", "settings", "change", "clear", "saves", "select", "row", "closed", "continue"];
export const DEVICE = { keys: 0, touch: 4, sony: 1, xbox: 2, nintendo: 3 };
const HOLD_MS = 700; // a long press is one by then (the module's own is less)
const LOG = 40; // lines of the log in its panel
const COVER = 512; // a cover's longest side

// How much larger a control's picture is than the control, for what is round it.
export const PAD_ROOM = 1.4;
// The controls are drawn as the consoles would have: with this many lines on
// the screen's short side, a PS2 disc's and a PS1 disc's.
const PAD_LINES = [560, 400];
const PAD_ROWS = 24; // of place

const text = new TextEncoder(), read = new TextDecoder();
const flat = (s) => String(s).replace(/\s+/g, " ").trim();
export const line = (...cells) => cells.map(flat).join("\t");

export async function loadLauncher(host) {
	try {
		const res = await fetch("launcher.wasm");
		if (!res.ok) throw new Error(`launcher.wasm: ${res.status}`);
		const { instance } = await WebAssembly.instantiate(await res.arrayBuffer(), {});
		return new Launcher(instance.exports, host);
	} catch (e) {
		console.warn("the page's own library is shown:", e);
		return null;
	}
}

class Launcher {
	// host: {command(name, game), used(device), stepped(open: whether Back
	// closes something), failed(error: it draws no more), touch: the main pointer is a finger}
	constructor(m, host) {
		this.m = m;
		this.host = host;
		this.canvas = $("launcher");
		this.g = this.canvas.getContext("2d");
		this.list = $("list");
		this.ring = $("ring");
		this.shown = false;
		this.rows = new Map(); // a row's id -> what a press of it does
		this.said = -1; // words_rev() of the list as it is
		this.ids = new Map(); // a button of the list -> its id
		this.more = []; // the Options panel's rows of the page's
		this.keys = []; // the games' keys
		this.waiting = null; // the room shown
		this.owed = null; // what the click after a lift does
		this.calm = matchMedia("(prefers-reduced-motion: reduce)");
		this.stats = { frames: 0, ms: 0, most: 0 };
		m.init(1);
		this.size();
		this.wire();
	}

	// ---- bytes in ----

	put(bytes) {
		const at = this.m.input(bytes.length); // it may grow the memory, a new buffer then
		new Uint8Array(this.m.memory.buffer, at, bytes.length).set(bytes);
		return bytes.length;
	}

	// Calls one of the module's functions that read text.
	send(name, lines, ...more) {
		const n = this.put(text.encode([lines].flat().join("\n")));
		const got = this.m[name](n, ...more);
		if (this.m.needs_font() && !this.font) this.font = this.japanese();
		this.kick();
		return got;
	}

	size() {
		const r = devicePixelRatio, w = Math.round(innerWidth * r), h = Math.round(innerHeight * r);
		if (w < 1 || h < 1) return;
		const c = this.canvas;
		c.style.width = `${w / r}px`;
		c.style.height = `${h / r}px`;
		this.m.size(w, h, this.host.touch ? 160 * r : 0);
		c.width = this.m.width();
		c.height = this.m.height();
		const s = getComputedStyle($("safe"));
		this.m.inset(...["top", "right", "bottom", "left"].map((side) => Math.round((parseFloat(s.getPropertyValue(`padding-${side}`)) || 0) * r)));
		this.kick();
	}

	// ---- what is on the screen ----

	show(on) {
		if (on === this.shown) return;
		this.shown = on;
		this.canvas.hidden = this.list.hidden = !on;
		this.ring.hidden = true;
		if (on) this.kick();
	}

	// The chosen one's key: undefined for the blank disc.
	key() {
		return this.m.get(2) ? undefined : this.keys[this.m.get(0)];
	}

	// games: [{key, title, system, serial, note, flags}]. The one chosen stays
	// so; the first time it is the last game played, if there is one.
	library(games) {
		const was = this.key(), last = this.m.get(2);
		this.send("library", games.flatMap((g) => [line("game", g.key, g.title, g.system), line("disc", g.serial, "", g.flags, g.note)]));
		const first = this.keys.length === 0, at = games.findIndex((g) => g.key === was);
		this.keys = games.map((g) => g.key);
		if (at >= 0) this.m.choose(at, 0);
		else if (last && !first) this.m.choose(games.length, 0);
		// Another game chosen takes the module's panel down; the page's is still up.
		if (this.sheet) this.panel(this.sheet, this.over);
	}

	async japanese() {
		try {
			const b = new Uint8Array(await (await fetch("MPLUS1p-Regular.ttf")).arrayBuffer());
			this.m.font(this.put(b));
			this.kick();
		} catch {
			// Boxes stand for the letters.
		}
	}

	// url: a picture of the page's own, or null.
	async cover(game, url) {
		try {
			const image = await createImageBitmap(await (await fetch(url)).blob());
			const k = Math.min(1, COVER / Math.max(image.width, image.height));
			this.m.cover(...this.rgb(image, Math.round(image.width * k), Math.round(image.height * k), game));
			this.kick();
		} catch (e) {
			console.warn(`no cover ${url}:`, e); // its case has the title
		}
	}

	rgb(image, w, h, ...first) {
		const c = new OffscreenCanvas(w, h), g = c.getContext("2d");
		g.imageSmoothingQuality = "high";
		g.drawImage(image, 0, 0, w, h);
		const from = g.getImageData(0, 0, w, h).data, to = new Uint8Array(w * h * 3);
		for (let i = 0, o = 0; o < to.length; i += 4) {
			to[o++] = from[i];
			to[o++] = from[i + 1];
			to[o++] = from[i + 2];
		}
		this.put(to);
		return [...first, w, h];
	}

	// ---- the page's own panels ----

	// Shows an HTML panel: its headings, words and controls, as rows. over: it
	// stands over a game's picture.
	panel(sheet, over = false) {
		this.sheet = sheet;
		this.over = over;
		this.rows.clear();
		this.m.over(over ? 1 : 0);
		this.send("panel", this.lines(sheet));
		this.watch.disconnect();
		this.watch.observe(sheet, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ["hidden", "disabled", "open"] });
	}

	close() {
		if (!this.sheet) return;
		this.watch.disconnect();
		this.sheet = null;
		this.m.panel(0);
		this.m.over(0);
		this.kick();
	}

	lines(sheet, first = 100) {
		const out = [];
		const row = (label, value, flags, press) => {
			const id = first + this.rows.size;
			this.rows.set(id, press);
			out.push(line("row", id, label, value, flags));
		};
		const visit = (e) => {
			if (e.hidden || e.closest("[hidden]") !== null) return;
			const off = e.disabled ? 2 : 0;
			if (e.matches("h2")) out.push(line("head", e.textContent));
			else if (e.matches("h3")) e.textContent && out.push(line("sub", e.textContent));
			else if (e.matches("pre")) for (const l of e.textContent.trimEnd().split("\n").slice(-LOG)) out.push(line("text", l));
			else if (e.matches("p")) e.textContent.trim() && out.push(line("text", e.textContent));
			else if (e.matches("button")) row(e.firstChild?.textContent ?? "", "", off | (e.classList.contains("ph-bad") ? 1 : 0) | (e === this.first ? 16 : 0), () => e.click());
			else if (e.matches("summary")) row(e.textContent, e.parentNode.open ? "\u2212" : "+", 0, () => e.click());
			else if (e.matches("label")) this.control(e, row, off);
			else if (e.matches("details")) for (const c of e.children) e.open || c.matches("summary") ? visit(c) : 0;
			else for (const c of e.children) visit(c);
		};
		for (const c of sheet.children) visit(c);
		return out;
	}

	control(label, row) {
		const e = label.querySelector("input, select"), name = (label.querySelector("span") ?? label.firstChild).textContent;
		if (!e) return;
		const changed = () => {
			for (const t of ["input", "change"]) e.dispatchEvent(new Event(t, { bubbles: true }));
			this.again();
		};
		if (e.type === "checkbox") {
			row(name, e.checked ? "On" : "Off", 4 | (e.disabled ? 2 : 0), () => {
				e.checked = !e.checked;
				changed();
			});
		} else if (e.type === "range") {
			const lo = Number(e.min), hi = Number(e.max);
			row(name, `${Math.round((100 * (Number(e.value) - lo)) / (hi - lo))} %`, 8, (way) => {
				const by = Math.max(Number(e.step) || 0, (hi - lo) / 10);
				const v = Number(e.value) + (way || 1) * by;
				e.value = String(way === 0 && v > hi + 1e-6 ? lo : v);
				changed();
			});
		} else {
			row(name, e.selectedOptions[0]?.textContent ?? "", 8, (way) => {
				const n = e.options.length;
				e.selectedIndex = (e.selectedIndex + (way || 1) + n) % n;
				changed();
			});
		}
	}

	// rows: [label, value, what a press does] each, for the Options panel.
	options(rows) {
		this.more = rows;
		this.send("options", rows.map(([label, value], i) => line("row", i, label, value, 0)));
	}

	// The game to go on from: its title and when it was left, and its picture;
	// or null.
	resume(words, picture) {
		if (!words) {
			this.m.resume(0, 0, 0);
			return this.kick();
		}
		const lines = text.encode(line(...words)), { width: w, height: h } = picture;
		const from = picture.getContext("2d").getImageData(0, 0, w, h).data, all = new Uint8Array(lines.length + w * h * 3);
		all.set(lines);
		for (let i = 0, o = lines.length; i < from.length; i++) if (i % 4 !== 3) all[o++] = from[i];
		this.put(all);
		this.m.resume(lines.length, w, h);
		this.kick();
	}

	// The room shown while a game is made ready; null leaves it. still: the
	// processor has other work, so nothing in it moves.
	room(s) {
		if (!s) {
			if (this.waiting) this.m.room(0);
			this.waiting = null;
			return this.kick();
		}
		this.waiting = s;
		this.send("room", [
			line("step", s.step), line("title", s.title), line("detail", s.text), line("note", s.note),
			...(s.part === undefined ? [] : [line("progress", s.part.toFixed(3))]),
			...s.buttons.map(([label], i) => line("button", i, label)),
			...(s.still ? [line("still", 1)] : []),
		]);
	}

	// The panel in front as its HTML is now.
	again() {
		if (!this.sheet) return;
		this.rows.clear();
		this.send("panel", this.lines(this.sheet));
	}

	// ---- presses ----

	act(name) {
		if (ACTIONS[name]) this.command(this.m.action(ACTIONS[name]));
	}

	command(c) {
		this.kick();
		this.host.stepped(this.m.get(6) !== 0);
		const name = COMMANDS[c];
		if (!name) return;
		if (name === "row") {
			const id = this.m.get(7);
			if (id >= 100) this.rows.get(id)?.(this.m.get(8));
			else if (this.waiting) this.waiting.buttons[id]?.[1]();
			else this.more?.[id]?.[2]();
		}
		else this.host.command(name, this.m.get(0));
	}

	wire() {
		const at = (e) => {
			const r = this.canvas.getBoundingClientRect();
			return [Math.round(((e.clientX - r.left) * this.canvas.width) / r.width), Math.round(((e.clientY - r.top) * this.canvas.height) / r.height)];
		};
		// A picker, sound and the full screen are a tap's alone, and to every
		// browser a click is one: what a lift asks for waits for the click after
		// it, or a moment, where none comes.
		const lifted = (command) => {
			if (command === 0) return this.command(0);
			const owed = (this.owed = () => {
				if (this.owed !== owed) return;
				this.owed = null;
				this.command(command);
			});
			this.kick();
			setTimeout(owed, 100);
		};
		this.canvas.addEventListener("click", () => this.owed?.());
		let finger = null, last = { t: -1e9, x: 0, y: 0, n: 0 };
		const c = this.canvas;
		c.addEventListener("pointerdown", (e) => {
			if (finger !== null || e.button !== 0) return;
			finger = e.pointerId;
			c.setPointerCapture?.(finger);
			const [x, y] = at(e), near = Math.hypot(e.clientX - last.x, e.clientY - last.y) < 12;
			last = { t: e.timeStamp, x: e.clientX, y: e.clientY, n: near && e.timeStamp - last.t < 400 ? last.n + 1 : 1 };
			this.host.used(e.pointerType === "touch" ? "touch" : "keys");
			this.command(this.m.pointer(0, x, y, last.n, performance.now()));
			setTimeout(() => finger !== null && this.kick(), HOLD_MS);
		});
		c.addEventListener("pointermove", (e) => e.pointerId === finger && this.command(this.m.pointer(1, ...at(e), 0, performance.now())));
		for (const [t, kind] of [["pointerup", 2], ["pointercancel", 3]]) c.addEventListener(t, (e) => {
			if (e.pointerId !== finger) return;
			finger = null;
			lifted(this.m.pointer(kind, ...at(e), last.n, performance.now()));
		});
		c.addEventListener("contextmenu", (e) => e.preventDefault());
		let turned = 0;
		c.addEventListener("wheel", (e) => {
			e.preventDefault();
			turned += e.deltaMode ? e.deltaY * 40 : e.deltaY;
			for (; Math.abs(turned) >= 100; turned -= 100 * Math.sign(turned)) this.act(turned > 0 ? "down" : "up");
		}, { passive: false });
		addEventListener("resize", () => this.size());
		this.watch = new MutationObserver(() => {
			this.stale ||= requestAnimationFrame(() => {
				this.stale = 0;
				this.again();
			});
		});
		// The list's buttons press what the picture has.
		this.list.addEventListener("click", (e) => {
			const id = this.ids.get(e.target.closest("button"));
			if (id !== undefined) this.command(this.m.press(id));
		});
		this.list.addEventListener("focusin", (e) => {
			const w = this.ids.get(e.target), kind = this.kinds.get(e.target);
			if (kind === "row") this.m.choose_row(w);
			else if (kind === "game") this.m.choose(this.places.get(e.target), 0);
			else if (kind === "disc") this.m.choose(this.keys.length, 0);
			this.kick();
		});
		this.list.addEventListener("focusout", () => this.kick());
	}

	// ---- drawing: only when something changed, or when it asks ----

	kick() {
		if (this.shown && !this.frame && !document.hidden) this.frame = requestAnimationFrame(() => this.draw());
	}

	draw() {
		this.frame = 0;
		try {
			this.redraw();
		} catch (e) {
			this.shown = false;
			this.host.failed(e);
		}
	}

	redraw() {
		clearTimeout(this.wait);
		if (!this.shown) return;
		const t = performance.now(), ms = this.calm.matches ? 0 : t;
		const c = this.m.tick(t);
		const n = this.m.draw(ms);
		if (n > 0) {
			const { width: w, height: h } = this.canvas, memory = this.m.memory.buffer;
			const rects = new Int32Array(memory, this.m.rects(), 4 * n);
			const all = new ImageData(new Uint8ClampedArray(memory, this.m.pixels(), 4 * w * h), w, h);
			for (let i = 0; i < n; i++) this.g.putImageData(all, 0, 0, ...rects.subarray(4 * i, 4 * i + 4));
			const took = performance.now() - t, s = this.stats;
			s.frames++;
			s.ms += took;
			s.most = Math.max(s.most, took);
		}
		this.words();
		const next = this.calm.matches ? -1 : this.m.next(ms);
		if (next >= 0) this.wait = setTimeout(() => this.kick(), Math.max(0, next - 8));
		if (c) this.command(c);
	}

	// ---- what can be read and pressed ----

	words() {
		const rev = this.m.words_rev();
		if (rev !== this.said) {
			this.said = rev;
			const b = new Uint8Array(this.m.memory.buffer, this.m.words(), this.m.words_len());
			const had = this.list.contains(document.activeElement) ? this.ids.get(document.activeElement) : undefined;
			const old = new Map([...this.ids].map(([e, id]) => [id, e]));
			this.ids.clear();
			this.kinds = new Map();
			this.places = new Map(); // a game's place in the library
			this.chosen = undefined;
			this.at = new Map();
			const all = read.decode(b.slice()).split("\n").filter(Boolean).map((l) => {
				const [kind, id, label, x, y, w, h, flags] = l.split("\t");
				const press = !["heading", "text"].includes(kind);
				const e = (press && old.get(Number(id))) || document.createElement(press ? "button" : kind === "heading" ? "h2" : "p");
				if (e.textContent !== label) e.textContent = label;
				if (press) {
					e.type = "button";
					e.disabled = (flags & 2) !== 0;
					if (flags & 1) e.setAttribute("aria-current", "true");
					else e.removeAttribute("aria-current");
					this.ids.set(e, Number(id));
					this.kinds.set(e, kind);
					if (kind === "game") this.places.set(e, this.places.size);
					this.at.set(e, [x, y, w, h].map(Number));
					if (flags & 1) this.chosen = e;
				}
				return e;
			});
			this.list.replaceChildren(...all);
			// The focus stays on what is chosen, once it was in the list.
			if (had !== undefined) ([...this.ids].find(([, id]) => id === had)?.[0] ?? this.chosen)?.focus({ preventScroll: true });
		}
		const e = document.activeElement, r = this.at?.get(e);
		this.ring.hidden = !(r && e.matches(":focus-visible"));
		if (r) {
			const box = this.canvas.getBoundingClientRect(), x = box.width / this.canvas.width, y = box.height / this.canvas.height;
			Object.assign(this.ring.style, { left: `${r[0] * x}px`, top: `${r[1] * y}px`, width: `${r[2] * x}px`, height: `${r[3] * y}px` });
		}
	}

	// ---- the touch controls ----

	// Their places on a screen of w by h CSS pixels: rows of [x, y, half the
	// width, half the height] by the picture's kind, and the unit and slack. A
	// part that is not there, as the sticks without sticks, has no size.
	place(w, h, safe, size, sticks = true) {
		const all = new Float32Array(this.m.memory.buffer, this.m.place(w, h, safe.top, safe.right, safe.bottom, safe.left, 1, size, sticks ? 1 : 0), 4 * PAD_ROWS);
		return Array.from({ length: PAD_ROWS }, (_, i) => [...all.subarray(4 * i, 4 * i + 4)]);
	}

	// One picture as a canvas for w by h CSS pixels, the button 1 / PAD_ROOM of
	// it. It has fewer points than the screen there, and is stretched.
	pad(kind, w, h, skin, held) {
		const r = devicePixelRatio, k = r * Math.min(1, PAD_LINES[skin & 1] / (Math.min(innerWidth, innerHeight) * r));
		const pw = Math.max(1, Math.round(w * k)), ph = Math.max(1, Math.round(h * k));
		const c = Object.assign(document.createElement("canvas"), { width: pw, height: ph });
		const at = this.m.pad(kind, pw, ph, skin, held ? 1 : 0);
		c.getContext("2d").putImageData(new ImageData(new Uint8ClampedArray(this.m.memory.buffer, at, 4 * pw * ph).slice(), pw, ph), 0, 0);
		return c;
	}
}
