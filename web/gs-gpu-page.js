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

// screen: the player's canvas, which keeps the keyboard and the pointer. log
// takes a line of text; onLost() is called when the software GS takes over.
// later: the control buffer, for a game that does not wait. trust: a Trust
// (web/gs-gpu-trust.js) that says whether the GPU may draw, with later.
// onState(state, why): "making", "checking", "drawing", or "off" and why.
// Returns {port, picture, stop, lose, capture, ready, stats, shown}: the play Worker's port,
// the element to show full screen, a call for the run's end and one that
// loses the GPU, for tests, one that resolves to the picture it shows, {w, h,
// pixels: RGBA bytes}, or null when it shows none, what the Worker last said,
// and whether it draws, shown; null when this browser lacks a
// part of it.
export function gsGpuStart({ screen, opts = {}, later = null, trust = null, waitMs = later ? LATER_MS : WAIT_MS, log, onLost = () => {}, onState = () => {} }) {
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
	port1.onmessage = ({ data }) => worker?.postMessage({ run: data });
	const state = {
		picture, port: port2, stats: null, ready: null, shown: false,
		stop: () => {
			stopped = true;
			trust?.left();
			worker?.postMessage({ stop: true });
		},
		lose: () => worker?.postMessage({ lose: true }),
		capture: () => state.shown ? new Promise((resolve) => {
			const { port1, port2 } = new MessageChannel();
			port1.onmessage = ({ data }) => resolve(data && data.w > 0 ? { w: data.w, h: data.h, pixels: new Uint8Array(data.data.buffer) } : null);
			worker.postMessage({ capture: port2 }, [port2]);
		}) : Promise.resolve(null),
	};
	const off = (why) => {
		log(`gs: WebGPU: ${why.split("\n")[0]}: the software GS draws\n`);
		onState("off", why.split("\n")[0]);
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
		w.onmessage = ({ data }) => {
			if (data.checked !== undefined) {
				if (data.checked !== "") {
					lose(data.checked);
					w.terminate();
					return;
				}
				trust.checked("");
				log(`gs: WebGPU: the check's pictures are right, after ${Math.round(data.ms)} ms\n`);
			} else if (data.ready) {
				clearTimeout(slow);
				state.ready = data.ready;
				port1.postMessage({ ready: true });
				if (word && !gone) Atomics.store(word, CONTROL.GPU_WORD, 1);
				log(`gs: WebGPU: ${data.ready.info || "ready"}${data.ready.soft ? ", exact arithmetic in integers" : ""}\n`);
			} else if (data.shown && !gone) {
				canvas.style.visibility = "";
				state.shown = true;
				onState("drawing", "");
			} else if (data.attached) log("gs: WebGPU draws this run\n");
			else if (data.stats) state.stats = data.stats;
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
			else if (no) off(no);
			else go(check);
		}, (e) => off(e.message));
	};
	begin();
	return state;
}
