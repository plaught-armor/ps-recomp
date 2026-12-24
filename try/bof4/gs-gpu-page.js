// The page's half of the WebGPU GS: a canvas over the player's and the Worker
// that draws on it (web/gs-gpu-worker.js). A MessagePort to the play Worker
// tells it, before it starts the module, whether there is a GPU, {ready}; it
// answers with the module's memory and the stream's control block, which go
// on to the Worker. Until the first picture, and from the moment the GPU
// is missing or lost, the player's own canvas shows, with what the software
// GS drew.
//
// Or the game does not wait (later): the software GS draws from the start,
// CONTROL.GPU_WORD tells the play Worker that the GPU is ready, and it takes
// over between two frames (ps2/host/platform.odin, GSGPU=later). A GPU the
// browser took while the page was out of sight comes back the same way.
import { CONTROL } from "./layout.js";

// How long the game's start waits for the GPU's shaders at most, and how long
// they may take while the software GS draws.
const WAIT_MS = 30000;
const LATER_MS = 180000;
// A GPU is got back so many times a run, at most.
const AGAIN = 5;
// A graphics chip that owes something and finishes nothing for this long, in
// a game that is not paused, is given up. Looked at each WATCH_MS.
const STALL_MS = 2000;
const WATCH_MS = 500;
// Words of the stream's control block (ps2/gs/gsstream.odin Gss_Ctl).
const C = { HEAD: 4, TAIL: 5, READBACK: 6, FRAME: 7, CONSUMER: 10, PRODUCER: 11, FRAME_ASKED: 12, READBACK_ASKED: 13, WAITING: 14 };
const LOST = 2;

// screen: the player's canvas, which keeps the keyboard and the pointer. log
// takes a line of text; onLost() is called when the software GS takes over.
// later: the control buffer, for a game that does not wait. trust: a Trust
// (web/gs-gpu-trust.js) that says whether the GPU may draw, with later.
// onState(state, why): "making", "checking", "drawing", or "off" and why.
// stallMs: for tests, on a slow graphics chip. Returns {port, picture, stop,
// lose, capture, ready, stats, shown, finished, report}: the play Worker's port,
// the element to show full screen, a call for the run's end and one that
// loses the GPU, for tests, one that resolves to the picture it shows, {w, h,
// pixels: RGBA bytes}, or null when it shows none, what the Worker last said,
// whether it draws, shown, and one that gives all of it for a player's
// report; null when this browser lacks a part of it.
export function gsGpuStart({ screen, opts = {}, later = null, trust = null, waitMs = later ? LATER_MS : WAIT_MS, stallMs = STALL_MS, log, onLost = () => {}, onState = () => {} }) {
	if (!navigator.gpu || typeof HTMLCanvasElement.prototype.transferControlToOffscreen !== "function") {
		log("gs: no WebGPU in this browser: the software GS draws\n");
		onState("off", "this browser does not have what it needs (WebGPU)");
		return null;
	}
	const picture = document.createElement("div");
	picture.className = "gpu-picture";
	screen.replaceWith(picture);
	picture.append(screen);
	const word = later && new Int32Array(later);
	const { port1, port2 } = new MessageChannel();
	let worker = null, stopped = false, again = 0;
	let ctl = null; // the control block, once the module streams
	const t0 = performance.now();
	const events = []; // [what, when in ms]
	const event = (what) => events.push([what, Math.round(performance.now() - t0)]);
	port1.onmessage = ({ data }) => {
		const { memory, control: at } = data;
		ctl = new Int32Array(memory instanceof SharedArrayBuffer ? memory : memory.buffer, at, 32);
		worker?.postMessage({ run: data });
	};
	// Both sides of the stream: what the game asked for and what is done.
	const stream = () => {
		if (ctl === null) return null;
		const at = (i) => Atomics.load(ctl, i) >>> 0;
		return {
			framesSent: at(C.FRAME_ASKED), framesFinished: at(C.FRAME), wordsWaiting: (at(C.HEAD) - at(C.TAIL)) >>> 0,
			readbacksAsked: at(C.READBACK_ASKED), readbacksDone: at(C.READBACK),
			gameWaits: at(C.WAITING) === 1, consumer: at(C.CONSUMER), producer: at(C.PRODUCER),
		};
	};
	const state = {
		picture, port: port2, stats: null, ready: null, shown: false,
		stop: () => {
			stopped = true;
			trust?.left();
			worker?.postMessage({ stop: true });
		},
		lose: () => worker?.postMessage({ lose: true }),
		finished: () => stream()?.framesFinished ?? 0,
		report: () => ({ shown: state.shown, ready: state.ready, stats: state.stats, stream: stream(), events: [...events], ms: Math.round(performance.now() - t0) }),
		capture: () => state.shown ? new Promise((resolve) => {
			const { port1, port2 } = new MessageChannel();
			port1.onmessage = ({ data }) => resolve(data && data.w > 0 ? { w: data.w, h: data.h, pixels: new Uint8Array(data.data.buffer) } : null);
			worker.postMessage({ capture: port2 }, [port2]);
		}) : Promise.resolve(null),
	};
	const off = (why) => {
		event(`off: ${why.split("\n")[0]}`);
		log(`gs: WebGPU: ${why.split("\n")[0]}: the software GS draws\n`);
		onState("off", why.split("\n")[0]);
	};
	const none = (why) => {
		port1.postMessage({ ready: false }); // a game that waits need not
		off(why);
	};
	const size = () => {
		const r = devicePixelRatio || 1;
		return { w: Math.max(1, Math.round(screen.clientWidth * r)), h: Math.max(1, Math.round(screen.clientHeight * r)) };
	};

	// One GPU, from its Worker's start to its loss.
	const go = (check) => {
		const canvas = document.createElement("canvas");
		canvas.className = "gpu-screen";
		canvas.style.visibility = "hidden";
		picture.append(canvas);
		const first = size();
		canvas.width = first.w;
		canvas.height = first.h;
		const w = (worker = new Worker("gs-gpu-worker.js", { type: "module" }));
		const watch = new ResizeObserver(() => w.postMessage({ size: size() }));
		let gone = false;
		const lose = (why) => {
			if (gone) return;
			gone = true;
			state.shown = false;
			clearTimeout(slow);
			clearInterval(watchdog);
			canvas.remove();
			watch.disconnect();
			if (word) Atomics.store(word, CONTROL.GPU_WORD, 0);
			port1.postMessage({ ready: false }); // heard only before the module starts
			if (stopped) return;
			const back = trust?.lost(why.split("\n")[0]) && again++ < AGAIN;
			off(why);
			onLost(why);
			if (back) when(begin);
		};
		const slow = setTimeout(() => {
			lose(`its shaders took over ${waitMs / 1000} s to compile`);
			w.terminate();
		}, waitMs);
		let still = 0, was = "", lookedAt = performance.now();
		const watchdog = word && setInterval(() => {
			const now = performance.now(), gap = now - lookedAt;
			lookedAt = now;
			const s = state.shown || attached ? stream() : null;
			const seen = s && `${s.framesFinished} ${s.readbacksDone} ${Atomics.load(ctl, C.TAIL)}`;
			const owes = s && s.consumer === 1 && (s.framesSent !== s.framesFinished || s.readbacksAsked !== s.readbacksDone || s.wordsWaiting > 0);
			// Out of sight, paused or with the page itself held up, the time
			// does not count.
			if (!owes || seen !== was || document.hidden || Atomics.load(word, CONTROL.PAUSE_WORD) !== 0 || gap > 3 * WATCH_MS) still = 0;
			else still += gap;
			was = seen;
			if (still < stallMs) return;
			w.terminate();
			Atomics.store(ctl, C.CONSUMER, LOST);
			for (const i of [C.TAIL, C.READBACK, C.FRAME, C.CONSUMER]) Atomics.notify(ctl, i);
			lose(`the graphics chip finished nothing for ${Math.round(still)} ms (${s.framesFinished} of ${s.framesSent} frames, ${s.readbacksDone} of ${s.readbacksAsked} readbacks)`);
		}, WATCH_MS);
		let attached = false;
		w.onmessage = ({ data }) => {
			if (data.checked !== undefined) {
				if (data.checked !== "") {
					lose(data.checked);
					w.terminate();
					return;
				}
				trust.checked("");
				event("checked");
				log(`gs: WebGPU: the check's pictures are right, after ${Math.round(data.ms)} ms\n`);
			} else if (data.ready) {
				clearTimeout(slow);
				state.ready = data.ready;
				event("ready");
				port1.postMessage({ ready: true });
				if (word && !gone) Atomics.store(word, CONTROL.GPU_WORD, 1);
				log(`gs: WebGPU: ${data.ready.info || "ready"}${data.ready.soft ? ", exact arithmetic in integers" : ""}\n`);
			} else if (data.shown && !gone) {
				canvas.style.visibility = "";
				state.shown = true;
				event("shown");
				onState("drawing", "");
			} else if (data.attached) {
				attached = true;
				event("attached");
				log("gs: WebGPU draws this run\n");
			} else if (data.stats) state.stats = data.stats;
			else if (data.failed) lose(data.failed);
		};
		w.onerror = (e) => lose(e.message || "its Worker failed to load");
		const offscreen = canvas.transferControlToOffscreen();
		w.postMessage({ make: { canvas: offscreen, opts, check } }, [offscreen]);
		watch.observe(screen);
		onState(check ? "checking" : "making", "");
	};
	// Now, or once the page is in sight.
	const when = (f) => {
		if (!document.hidden) return f();
		document.addEventListener("visibilitychange", () => when(f), { once: true });
	};
	const begin = () => {
		if (stopped) return;
		if (trust === null) return go(false);
		onState("making", "");
		trust.begin().then(({ no, check }) => {
			if (stopped) trust.left();
			else if (no) none(no);
			else go(check);
		}, (e) => none(e.message));
	};
	begin();
	return state;
}
