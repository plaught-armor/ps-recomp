// SDL 2 for play.wasm in a Worker: the "system:SDL2" imports vendor:sdl2
// makes on wasi_wasm32, over the page's SharedArrayBuffers (web/layout.js).
// The Worker never yields to its event loop, so everything it gets from the
// page comes through those buffers: input from the control buffer, sound
// out through the audio ring, frames out through the present slots, which
// main replays in WebGL2 (web/present.js).
//
// Only what the tree calls is here; the rest of SDL is not imported. The
// renderer records each frame's commands and the textures they use; the
// window is a canvas at the logical size. Strings and the keyboard state
// SDL returns live in one wasm page grown before the run: Odin's allocator
// takes the page count memory.grow returns, so it never hands that page
// out. SDL_free does nothing.
import { AUDIO, BLEND, CMD, CONTROL, EV, KIND, PAD, PRESENT } from "./layout.js";
import { NAME_OF_SCANCODE, SCANCODE_OF_NAME, keycode } from "./keys.js";

// SDL_EventType values.
const T = {
	QUIT: 0x100, WINDOWEVENT: 0x200, KEYDOWN: 0x300, KEYUP: 0x301,
	AXIS: 0x650, BUTTONDOWN: 0x651, BUTTONUP: 0x652, ADDED: 0x653, REMOVED: 0x654,
};
const WINDOW_FOCUS_GAINED = 12;
const WINDOW_FOCUS_LOST = 13;
const EVENT_SIZE = 56; // sizeof(SDL_Event)
const NUM_SCANCODES = 512;
const WINDOW_SHOWN = 0x4;
const WINDOW_INPUT_FOCUS = 0x200;
const AUDIO_S16LSB = 0x8010;
const AUDIO_DEVICE = 2;
const WINDOW = 1;
const RENDERER = 2;
const PAD_HANDLE = 0x100; // a controller handle is this plus its instance id
const PAD_AXES = 6;

// SDL_PixelFormatEnum values the tree creates textures in.
const KIND_OF_FORMAT = new Map([
	[0x16161804, KIND.BGRX], // XRGB8888 (= RGB888)
	[0x16362004, KIND.BGRA], // ARGB8888
	[0x16762004, KIND.RGBA], // ABGR8888
]);

// SDL_GameControllerButton by its mapping-string name.
const BUTTON_OF_NAME = new Map([
	"a", "b", "x", "y", "back", "guide", "start", "leftstick", "rightstick",
	"leftshoulder", "rightshoulder", "dpup", "dpdown", "dpleft", "dpright",
	"misc1", "paddle1", "paddle2", "paddle3", "paddle4", "touchpad",
].map((n, i) => [n, i]));

// SDL_Keymod bits of the modifier scancodes.
const MOD_OF_SCANCODE = new Map([
	[224, 0x40], [225, 0x1], [226, 0x100], [227, 0x400],
	[228, 0x80], [229, 0x2], [230, 0x200], [231, 0x800],
]);

const utf8 = new TextEncoder();
const text = new TextDecoder();

// The area of texture t copy command c shows, [x0, y0, x1, y1], joined with
// area when it shows some already: a texel more on each side, which linear
// filtering mixes in at the edge.
function shownArea(area, t, c) {
	if (!t) return area;
	const [x, y, w, h] = [c[4], c[5], c[6], c[7]];
	const x0 = Math.max(0, Math.min(t.w, Math.min(x, x + w) - 1)), x1 = Math.max(x0, Math.min(t.w, Math.max(x, x + w) + 1));
	const y0 = Math.max(0, Math.min(t.h, Math.min(y, y + h) - 1)), y1 = Math.max(y0, Math.min(t.h, Math.max(y, y + h) + 1));
	return area ? [Math.min(area[0], x0), Math.min(area[1], y0), Math.max(area[2], x1), Math.max(area[3], y1)] : [x0, y0, x1, y1];
}

export class Sdl {
	// control, audio, present: the page's SharedArrayBuffers. post(message)
	// sends to the page: {log}, {title}, {audio: rate}, {fullscreen}.
	// tee(samples), if given, sees every QueueAudio call's samples (an
	// Int16Array view of the module's memory, valid only during the call),
	// before the ring drops what does not fit.
	constructor({ control, audio, present, post, tee = null }) {
		this.ctl = new Int32Array(control);
		this.ctlView = new DataView(control);
		this.ctlBytes = new Uint8Array(control);
		this.tickAt = new BigInt64Array(control, CONTROL.TICK_AT, 1);
		this.audioWords = new Int32Array(audio, 0, AUDIO.RING / 4);
		this.ring = new Int16Array(audio, AUDIO.RING, AUDIO.RING_FRAMES * 2);
		this.presentBuf = present;
		this.presentWords = new Int32Array(present, 0, PRESENT.SLOTS / 4);
		this.post = post;
		this.tee = tee;
		this.memory = null;
		this.page = 0; // the SDL page: keyboard state, then strings
		this.top = 0;
		this.strings = new Map(); // text -> its C string in the SDL page
		this.error = "";
		this.start = performance.now();
		this.queue = []; // events: functions writing one into an SDL_Event
		this.focus = 0;
		this.padPage = null; // the module's pad_page
		this.fastPage = null; // and its fast_page
		this.fast = null; // FAST_WORD as it last took it
		this.analog = 0; // ANALOG_WORD as it last took it
		this.pads = Array.from({ length: CONTROL.PADS_MAX }, () => ({
			connected: false, instance: -1, open: false, buttons: 0, axes: new Int16Array(PAD_AXES),
		}));
		this.window = { w: 0, h: 0 };
		this.logical = null; // {w, h} or null
		this.integer = 0;
		this.color = [0, 0, 0, 255];
		this.drawBlend = BLEND.NONE;
		this.textures = new Map(); // handle -> {kind, w, h, pixels, version, scale, blend, alpha}
		this.nextTexture = 0x1000;
		this.cmds = [];
		this.frame = 0;
		this.imageStamp = 0; // STAMP of the last present with a new texture version
		this.warned = new Set();
		this.audioRate = 0;
		this.imports = this.makeImports();
	}

	// Call after instantiating, before the run: grows the SDL page.
	attach(instance) {
		this.memory = instance.exports.memory;
		this.page = this.memory.grow(1) * 65536;
		this.top = this.page + NUM_SCANCODES;
		this.padPage = instance.exports.pad_page ?? null;
		this.fastPage = instance.exports.fast_page ?? null;
	}

	u8() {
		return new Uint8Array(this.memory.buffer);
	}

	dv() {
		if (!this.view || this.view.buffer !== this.memory.buffer) this.view = new DataView(this.memory.buffer);
		return this.view;
	}

	cstring(ptr) {
		const m = this.u8();
		let end = ptr;
		while (m[end] !== 0) end++;
		return text.decode(m.slice(ptr, end));
	}

	// The C string for s, in the SDL page; the same pointer each time.
	cstr(s) {
		let p = this.strings.get(s);
		if (p !== undefined) return p;
		const b = utf8.encode(s);
		if (this.top + b.length + 1 > this.page + 65536) throw new Error("sdl.js: the SDL page is full of strings");
		p = this.top;
		this.u8().set(b, p);
		this.u8()[p + b.length] = 0;
		this.top += b.length + 1;
		this.strings.set(s, p);
		return p;
	}

	fail(message, result = -1) {
		this.error = message;
		return result;
	}

	warnOnce(message) {
		if (this.warned.has(message)) return;
		this.warned.add(message);
		this.post({ log: `sdl.js: ${message}\n` });
	}

	ticks() {
		return Math.floor(performance.now() - this.start) >>> 0;
	}

	// Queues an event; fill(dv, ptr) writes the fields after the timestamp.
	push(type, fill = () => {}) {
		this.queue.push((dv, p) => {
			dv.setUint32(p, type, true);
			dv.setUint32(p + 4, this.ticks(), true);
			fill(dv, p);
		});
	}

	// Waits while the page holds the run (a phone's page paused or hidden).
	// SDL's clock stands still meanwhile; the host's pace, which reads
	// WASI's, starts again from now as after any long stall.
	// The run first goes on, a vblank or two, until the state it is to be
	// continued from is taken (keeper: web/state.js HostState): the page may
	// not live to the end of the hold.
	hold() {
		if (Atomics.load(this.ctl, CONTROL.PAUSE_WORD) === 0) return this.keeper?.goOn();
		if (this.keeper && !this.keeper.mayHold()) return;
		const t0 = performance.now();
		Atomics.store(this.ctl, CONTROL.HELD_WORD, 1);
		// mayHold again: hidden while held, the page asks for a state, which
		// is the one just taken.
		while (Atomics.load(this.ctl, CONTROL.PAUSE_WORD) !== 0 && (this.keeper?.mayHold() ?? true)) Atomics.wait(this.ctl, CONTROL.PAUSE_WORD, 1);
		Atomics.store(this.ctl, CONTROL.HELD_WORD, 0);
		this.start += performance.now() - t0;
	}

	// SDL_PumpEvents: takes what the page sent since the last pump.
	pump() {
		this.hold();
		const focus = Atomics.load(this.ctl, CONTROL.FOCUS_WORD);
		if (focus !== this.focus) {
			this.focus = focus;
			this.push(T.WINDOWEVENT, (dv, p) => {
				dv.setUint32(p + 8, WINDOW, true);
				dv.setUint8(p + 12, focus ? WINDOW_FOCUS_GAINED : WINDOW_FOCUS_LOST);
			});
		}
		const w = Atomics.load(this.ctl, CONTROL.RING_WRITE_WORD);
		let r = Atomics.load(this.ctl, CONTROL.RING_READ_WORD);
		for (; r !== w; r = (r + 1) | 0) {
			const at = CONTROL.RING + (r & (CONTROL.RING_LEN - 1)) * CONTROL.EVENT_SIZE;
			const type = this.ctlView.getInt32(at, true);
			const a = this.ctlView.getInt32(at + 4, true), b = this.ctlView.getInt32(at + 8, true);
			if (type === EV.KEYDOWN || type === EV.KEYUP) this.key(type === EV.KEYDOWN, a, b);
			else if (type === EV.QUIT) this.push(T.QUIT);
		}
		Atomics.store(this.ctl, CONTROL.RING_READ_WORD, r);
		for (let i = 0; i < CONTROL.PADS_MAX; i++) this.padPump(i);
		if (this.padPage) {
			const n = Atomics.load(this.ctl, CONTROL.ANALOG_WORD);
			Atomics.store(this.ctl, CONTROL.PAD_WORD, this.padPage(n - this.analog));
			this.analog = n;
		}
		if (this.fastPage) {
			// Off at first: a game continued from a kept place may have been fast.
			const n = Atomics.load(this.ctl, CONTROL.FAST_WORD), odd = (n - (this.fast ?? n)) & 1;
			const want = this.fast === null ? 0 : odd ? 1 - this.fastPage(-1) : -1;
			Atomics.store(this.ctl, CONTROL.FAST_ON_WORD, this.fastPage(want));
			this.fast = n;
		}
	}

	key(down, scancode, repeat) {
		if (scancode <= 0 || scancode >= NUM_SCANCODES) return;
		this.u8()[this.page + scancode] = down ? 1 : 0;
		let mod = 0;
		const m = this.u8();
		for (const [s, bit] of MOD_OF_SCANCODE) if (m[this.page + s]) mod |= bit;
		this.push(down ? T.KEYDOWN : T.KEYUP, (dv, p) => {
			dv.setUint32(p + 8, WINDOW, true);
			dv.setUint8(p + 12, down ? 1 : 0);
			dv.setUint8(p + 13, repeat ? 1 : 0);
			dv.setInt32(p + 16, scancode, true);
			dv.setInt32(p + 20, keycode(scancode), true);
			dv.setUint16(p + 24, mod, true);
		});
	}

	slot(i) {
		return CONTROL.PADS + i * CONTROL.PAD_SIZE;
	}

	// Hotplug, then button and axis changes, of pad slot i.
	padPump(i) {
		const pad = this.pads[i], at = this.slot(i);
		const connected = Atomics.load(this.ctl, (at + PAD.CONNECTED) / 4) === 1;
		const instance = this.ctlView.getInt32(at + PAD.INSTANCE, true);
		if (pad.connected && (!connected || instance !== pad.instance)) {
			const which = pad.instance;
			this.push(T.REMOVED, (dv, p) => dv.setInt32(p + 8, which, true));
			Object.assign(pad, { connected: false, instance: -1, open: false, buttons: 0 });
			pad.axes.fill(0);
		}
		if (!connected) return;
		if (!pad.connected) {
			Object.assign(pad, { connected: true, instance });
			this.push(T.ADDED, (dv, p) => dv.setInt32(p + 8, i, true)); // the device index
		}
		const buttons = this.ctlView.getUint32(at + PAD.BUTTONS, true);
		for (let b = 0, changed = buttons ^ pad.buttons; changed !== 0; b++, changed >>>= 1) {
			if (!(changed & 1)) continue;
			const down = (buttons >>> b) & 1;
			this.push(down ? T.BUTTONDOWN : T.BUTTONUP, (dv, p) => {
				dv.setInt32(p + 8, instance, true);
				dv.setUint8(p + 12, b);
				dv.setUint8(p + 13, down);
			});
		}
		pad.buttons = buttons;
		for (let a = 0; a < PAD_AXES; a++) {
			const v = this.ctlView.getInt16(at + PAD.AXES + a * 2, true);
			if (v === pad.axes[a]) continue;
			pad.axes[a] = v;
			this.push(T.AXIS, (dv, p) => {
				dv.setInt32(p + 8, instance, true);
				dv.setUint8(p + 12, a);
				dv.setInt16(p + 16, v, true);
			});
		}
	}

	// The open pad a controller handle names, or null.
	pad(handle) {
		const id = handle - PAD_HANDLE;
		const i = this.pads.findIndex((p) => p.connected && p.open && p.instance === id);
		return i < 0 ? null : { pad: this.pads[i], at: this.slot(i) };
	}

	output() {
		return this.logical ?? this.window;
	}

	rect(ptr, whole) {
		if (ptr === 0) return whole;
		const dv = this.dv();
		return [0, 4, 8, 12].map((o) => dv.getInt32(ptr + o, true));
	}

	// Writes the frame into a free present slot and publishes it.
	present() {
		const t0 = performance.now();
		const P = this.presentWords;
		const latest = Atomics.load(P, PRESENT.LATEST_WORD), reading = Atomics.load(P, PRESENT.READING_WORD);
		let s = 0;
		while (s === latest || s === reading) s++;
		const base = PRESENT.SLOTS + s * PRESENT.SLOT_SIZE;
		const words = new Int32Array(this.presentBuf, base, PRESENT.TEXTURES / 4);
		const bytes = new Uint8Array(this.presentBuf, base, PRESENT.SLOT_SIZE);
		const out = this.output();
		let cmds = this.cmds;
		if (cmds.length > PRESENT.CMDS_MAX) {
			this.warnOnce(`more than ${PRESENT.CMDS_MAX} draw commands in a frame; the rest are dropped`);
			cmds = cmds.slice(0, PRESENT.CMDS_MAX);
		}
		// Each texture the frame shows, and the area of it shown: the PS1's
		// is all of VRAM, the picture in one corner.
		const used = new Map();
		cmds.forEach((c, i) => {
			words.fill(0, (PRESENT.CMDS / 4) + i * PRESENT.CMD_WORDS, (PRESENT.CMDS / 4) + (i + 1) * PRESENT.CMD_WORDS);
			words.set(c, (PRESENT.CMDS / 4) + i * PRESENT.CMD_WORDS);
			if (c[0] === CMD.COPY) used.set(c[1], shownArea(used.get(c[1]), this.textures.get(c[1]), c));
		});
		let at = PRESENT.TEXTURES, ntex = 0, copied = 0, image = false;
		for (const [id, area] of used) {
			const t = this.textures.get(id);
			if (!t) continue;
			const [x, y, w, h] = [area[0], area[1], area[2] - area[0], area[3] - area[1]], size = w * h * 4;
			if (at + PRESENT.TEX_HEADER + size > PRESENT.SLOT_SIZE) {
				this.warnOnce("a frame's textures overflow the present slot; some are not shown");
				break;
			}
			new Int32Array(this.presentBuf, base + at, PRESENT.TEX_HEADER / 4).set([id, t.kind, t.w, t.h, t.version, t.scale, x, y, w, h, 0, 0]);
			const to = at + PRESENT.TEX_HEADER;
			if (w === t.w) bytes.set(t.pixels.subarray(y * w * 4, (y + h) * w * 4), to);
			else {
				for (let row = 0; row < h; row++) {
					const from = ((y + row) * t.w + x) * 4;
					bytes.set(t.pixels.subarray(from, from + w * 4), to + row * w * 4);
				}
			}
			at = to + size;
			copied += size;
			if (t.published !== t.version) image = true;
			t.published = t.version;
			ntex++;
		}
		words[PRESENT.W_WORD] = out.w;
		words[PRESENT.H_WORD] = out.h;
		words[PRESENT.NCMD_WORD] = cmds.length;
		words[PRESENT.NTEX_WORD] = ntex;
		words[PRESENT.INTEGER_WORD] = this.integer;
		words[PRESENT.FRAME_WORD] = ++this.frame;
		words[PRESENT.COPIED_WORD] = copied;
		const t1 = performance.now();
		const f = new Float64Array(this.presentBuf, base + PRESENT.STAMP_BYTE, 3);
		f[0] = performance.timeOrigin + t1;
		f[1] = t1 - t0;
		if (image) this.imageStamp = f[0];
		f[2] = this.imageStamp;
		Atomics.store(P, PRESENT.LATEST_WORD, s);
		Atomics.add(P, PRESENT.FRAMES_WORD, 1);
		this.cmds = [];
	}

	makeImports() {
		const ok = () => 0;
		const none = () => {};
		const imports = {
			// Not SDL's: the page's last display tick (ps2/host/display.odin).
			// Its time in microseconds to at; returns the tick count, 0 before
			// the first. The count is read first, so a tick between the two
			// loads gives a newer time, never an older one.
			PsDisplayTick: (at) => {
				const n = Atomics.load(this.ctl, CONTROL.TICK_WORD);
				this.dv().setBigInt64(at, Atomics.load(this.tickAt, 0), true);
				return n;
			},
			// Init and stubs.
			Init: ok,
			InitSubSystem: ok,
			Quit: none,
			SetHint: () => 1,
			GetError: () => this.cstr(this.error),
			GetNumVideoDrivers: () => 1,
			GetVideoDriver: (i) => (i === 0 ? this.cstr("browser") : 0),
			LoadObject: () => this.fail("no shared objects in the browser", 0),
			LoadFunction: () => this.fail("no shared objects in the browser", 0),
			free: none,
			RWFromFile: () => this.fail("no SDL files in the browser", 0),
			GameControllerAddMappingsFromRW: () => this.fail("no mapping files in the browser"),
			SetRelativeMouseMode: () => this.fail("no mouse in the browser host"),
			GetTicks: () => this.ticks() | 0,
			GetPrefPath: () => this.cstr("/data/"),

			// Window and renderer.
			CreateWindow: (title, _x, _y, w, h) => {
				this.window = { w, h };
				this.post({ title: title ? this.cstring(title) : "" });
				return WINDOW;
			},
			DestroyWindow: none,
			GetWindowFlags: () => WINDOW_SHOWN | (this.focus ? WINDOW_INPUT_FOCUS : 0),
			GetWindowDisplayMode: (_win, mode) => {
				const dv = this.dv();
				dv.setUint32(mode, 0x16161804, true);
				dv.setInt32(mode + 4, this.window.w, true);
				dv.setInt32(mode + 8, this.window.h, true);
				dv.setInt32(mode + 12, 60, true);
				dv.setUint32(mode + 16, 0, true);
				return 0;
			},
			// The page lays the canvas out (web/play.html).
			SetWindowSize: none,
			SetWindowFullscreen: (_win, flags) => {
				this.post({ fullscreen: flags !== 0 });
				return 0;
			},
			CreateRenderer: () => RENDERER,
			DestroyRenderer: none,
			GetRendererOutputSize: (_r, w, h) => {
				const dv = this.dv();
				if (w) dv.setInt32(w, this.window.w, true);
				if (h) dv.setInt32(h, this.window.h, true);
				return 0;
			},
			RenderSetLogicalSize: (_r, w, h) => {
				this.logical = w > 0 && h > 0 ? { w, h } : null;
				return 0;
			},
			RenderGetLogicalSize: (_r, w, h) => {
				const dv = this.dv();
				if (w) dv.setInt32(w, this.logical ? this.logical.w : 0, true);
				if (h) dv.setInt32(h, this.logical ? this.logical.h : 0, true);
			},
			// Only for the pad the host draws itself (core.touch_ui); here the
			// page draws it and lays the canvas out.
			RenderSetScale: () => this.fail("SDL_RenderSetScale: not in the browser host"),
			RenderSetViewport: () => this.fail("SDL_RenderSetViewport: not in the browser host"),
			RenderSetIntegerScale: (_r, on) => {
				this.integer = on ? 1 : 0;
				return 0;
			},
			SetRenderDrawBlendMode: (_r, mode) => {
				this.drawBlend = mode;
				return 0;
			},
			SetRenderDrawColor: (_r, r, g, b, a) => {
				this.color = [r & 255, g & 255, b & 255, a & 255];
				return 0;
			},
			RenderClear: () => {
				this.cmds.push([CMD.CLEAR, ...this.color]);
				return 0;
			},
			RenderFillRect: (_r, rect) => {
				const out = this.output();
				this.cmds.push([CMD.FILL, ...this.color, this.drawBlend, ...this.rect(rect, [0, 0, out.w, out.h])]);
				return 0;
			},
			RenderReadPixels: () => this.fail("SDL_RenderReadPixels: not in the browser host"),
			RenderPresent: () => this.present(),

			// Textures.
			CreateTexture: (_r, format, _access, w, h) => {
				const kind = KIND_OF_FORMAT.get(format >>> 0);
				if (kind === undefined) return this.fail(`texture format 0x${(format >>> 0).toString(16)} is not supported`, 0);
				if (w <= 0 || h <= 0) return this.fail("texture size", 0);
				const id = this.nextTexture++;
				this.textures.set(id, {
					kind, w, h, pixels: new Uint8Array(w * h * 4), version: 0,
					scale: 0, blend: BLEND.NONE, alpha: 255,
				});
				return id;
			},
			DestroyTexture: (t) => void this.textures.delete(t),
			UpdateTexture: (t, rect, pixels, pitch) => {
				const tex = this.textures.get(t);
				if (!tex) return this.fail("invalid texture");
				const [x, y, w, h] = this.rect(rect, [0, 0, tex.w, tex.h]);
				if (x < 0 || y < 0 || w < 0 || h < 0 || x + w > tex.w || y + h > tex.h) return this.fail("rect outside the texture");
				const m = this.u8();
				// Whole rows packed as the texture's are (the screen each
				// frame): one copy instead of one per row.
				if (x === 0 && w === tex.w && pitch === w * 4) {
					tex.pixels.set(m.subarray(pixels, pixels + h * pitch), y * pitch);
					tex.version++;
					return 0;
				}
				for (let row = 0; row < h; row++) {
					const src = pixels + row * pitch;
					tex.pixels.set(m.subarray(src, src + w * 4), ((y + row) * tex.w + x) * 4);
				}
				tex.version++;
				return 0;
			},
			SetTextureScaleMode: (t, mode) => this.texSet(t, "scale", mode),
			SetTextureBlendMode: (t, mode) => this.texSet(t, "blend", mode),
			SetTextureAlphaMod: (t, a) => this.texSet(t, "alpha", a & 255),
			RenderCopy: (_r, t, src, dst) => {
				const tex = this.textures.get(t);
				if (!tex) return this.fail("invalid texture");
				const out = this.output();
				this.cmds.push([CMD.COPY, t, tex.alpha, tex.blend,
					...this.rect(src, [0, 0, tex.w, tex.h]), ...this.rect(dst, [0, 0, out.w, out.h])]);
				return 0;
			},
			// The PS1 touch UI's side strips (psx/host/side_fill.odin), which
			// only a phone or TOUCH_UI turns on: here they draw as plain
			// copies, without the colour mod's dimming or the mirror.
			SetTextureColorMod: (t, r, g, b) => this.texSet(t, "color", [r & 255, g & 255, b & 255]),
			RenderCopyEx: (r, t, src, dst) => imports.RenderCopy(r, t, src, dst),

			// Events and keyboard.
			// The touch pad's filter (psx/host/touch.odin) is kept but never
			// called: the page has a pad of its own (web/pad.js), which reaches
			// the module as a controller.
			SetEventFilter: (filter, data) => {
				this.filter = { filter, data };
			},
			PollEvent: (ev) => {
				if (this.queue.length === 0) this.pump();
				if (this.queue.length === 0) return 0;
				if (ev === 0) return 1;
				const dv = this.dv();
				new Uint8Array(dv.buffer, ev, EVENT_SIZE).fill(0);
				this.queue.shift()(dv, ev);
				return 1;
			},
			// The KEYS presses (ps2/host/state_keys.odin): a copy of the
			// event, stamped when PollEvent hands it back.
			PushEvent: (ev) => {
				const bytes = new Uint8Array(this.dv().buffer, ev, EVENT_SIZE).slice();
				this.queue.push((dv, p) => {
					new Uint8Array(dv.buffer, p, EVENT_SIZE).set(bytes);
					dv.setUint32(p + 4, this.ticks(), true);
				});
				return 1;
			},
			GetKeyboardState: (numkeys) => {
				if (numkeys) this.dv().setInt32(numkeys, NUM_SCANCODES, true);
				return this.page;
			},
			GetScancodeName: (s) => this.cstr(NAME_OF_SCANCODE.get(s) ?? ""),
			GetScancodeFromName: (name) => SCANCODE_OF_NAME.get(this.cstring(name).toLowerCase()) ?? 0,

			// Game controllers. The device index is the page's pad slot.
			JoystickGetDeviceInstanceID: (i) => (i >= 0 && i < CONTROL.PADS_MAX && this.pads[i].connected ? this.pads[i].instance : -1),
			GameControllerOpen: (i) => {
				const pad = this.pads[i];
				if (!pad?.connected) return this.fail(`no pad at index ${i}`, 0);
				pad.open = true;
				return PAD_HANDLE + pad.instance;
			},
			GameControllerClose: (h) => {
				const p = this.pad(h);
				if (p) p.pad.open = false;
			},
			GameControllerFromInstanceID: (id) => (this.pad(PAD_HANDLE + id) ? PAD_HANDLE + id : 0),
			GameControllerGetJoystick: (h) => h,
			JoystickInstanceID: (h) => (this.pad(h) ? h - PAD_HANDLE : -1),
			GameControllerGetType: (h) => {
				const p = this.pad(h);
				return p ? this.ctlView.getInt32(p.at + PAD.TYPE, true) : 0;
			},
			GameControllerName: (h) => {
				const p = this.pad(h);
				if (!p) return 0;
				const name = this.ctlBytes.subarray(p.at + PAD.NAME, p.at + PAD.NAME + PAD.NAME_MAX + 1);
				const end = name.indexOf(0);
				return this.cstr(text.decode(name.slice(0, end < 0 ? PAD.NAME_MAX : end)));
			},
			GameControllerSetPlayerIndex: none,
			GameControllerGetButton: (h, b) => {
				const p = this.pad(h);
				return p && b >= 0 && b < 32 ? (p.pad.buttons >>> b) & 1 : 0;
			},
			GameControllerGetAxis: (h, a) => {
				const p = this.pad(h);
				return p && a >= 0 && a < PAD_AXES ? p.pad.axes[a] : 0;
			},
			GameControllerGetButtonFromString: (s) => BUTTON_OF_NAME.get(this.cstring(s).toLowerCase()) ?? -1,
			GameControllerRumble: (h, lo, hi, ms) => {
				const p = this.pad(h);
				if (!p) return this.fail("invalid controller");
				if (this.ctlView.getInt32(p.at + PAD.RUMBLE_OK, true) !== 1) return this.fail("this browser has no rumble for it");
				this.ctlView.setInt32(p.at + PAD.RUMBLE_LO, lo & 0xffff, true);
				this.ctlView.setInt32(p.at + PAD.RUMBLE_HI, hi & 0xffff, true);
				this.ctlView.setInt32(p.at + PAD.RUMBLE_MS, ms >>> 0, true);
				Atomics.add(this.ctl, (p.at + PAD.RUMBLE_SEQ) / 4, 1);
				return 0;
			},

			// Audio: one s16 stereo output device on the page's ring.
			OpenAudioDevice: (_name, capture, desired, obtained) => {
				if (capture) return this.fail("no audio capture in the browser host", 0);
				const dv = this.dv();
				const freq = dv.getInt32(desired, true), format = dv.getUint16(desired + 4, true), channels = dv.getUint8(desired + 6);
				if (format !== AUDIO_S16LSB || channels !== 2) return this.fail("audio: s16 stereo only", 0);
				const A = this.audioWords;
				Atomics.store(A, AUDIO.PAUSED_WORD, 1);
				Atomics.store(A, AUDIO.READ_WORD, Atomics.load(A, AUDIO.WRITE_WORD));
				Atomics.store(A, AUDIO.RATE_WORD, freq);
				if (freq !== this.audioRate) {
					this.audioRate = freq;
					this.post({ audio: freq });
				}
				if (obtained) {
					const samples = dv.getUint16(desired + 8, true);
					new Uint8Array(dv.buffer, obtained, 24).set(new Uint8Array(dv.buffer, desired, 24));
					dv.setUint8(obtained + 7, 0); // silence
					dv.setUint32(obtained + 12, samples * 4, true); // size
				}
				return AUDIO_DEVICE;
			},
			CloseAudioDevice: () => {
				const A = this.audioWords;
				Atomics.store(A, AUDIO.PAUSED_WORD, 1);
				Atomics.store(A, AUDIO.READ_WORD, Atomics.load(A, AUDIO.WRITE_WORD));
			},
			PauseAudioDevice: (_dev, on) => void Atomics.store(this.audioWords, AUDIO.PAUSED_WORD, on ? 1 : 0),
			GetQueuedAudioSize: () => {
				const A = this.audioWords;
				return ((Atomics.load(A, AUDIO.WRITE_WORD) - Atomics.load(A, AUDIO.READ_WORD)) | 0) * 4;
			},
			// Queues what fits in the ring; the rest is dropped (core/audio
			// keeps the queue at its target, far under the ring).
			QueueAudio: (_dev, data, len) => {
				const A = this.audioWords, N = AUDIO.RING_FRAMES;
				this.tee?.(new Int16Array(this.memory.buffer, data, (len >>> 2) * 2));
				const w = Atomics.load(A, AUDIO.WRITE_WORD), r = Atomics.load(A, AUDIO.READ_WORD);
				const n = Math.min(len >>> 2, N - ((w - r) | 0));
				if (n < len >>> 2) this.warnOnce("the audio ring is full; sound dropped");
				const src = new Int16Array(this.memory.buffer, data, n * 2);
				const at = w & (N - 1), first = Math.min(n, N - at);
				this.ring.set(src.subarray(0, first * 2), at * 2);
				this.ring.set(src.subarray(first * 2), 0);
				Atomics.store(A, AUDIO.WRITE_WORD, (w + n) | 0);
				return 0;
			},
		};
		return Object.fromEntries(Object.entries(imports).map(([k, f]) => [`SDL_${k}`, f]));
	}

	texSet(t, field, value) {
		const tex = this.textures.get(t);
		if (!tex) return this.fail("invalid texture");
		tex[field] = value;
		return 0;
	}
}
