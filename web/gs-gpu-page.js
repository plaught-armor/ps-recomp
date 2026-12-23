// The page's half of the WebGPU GS: a canvas over the player's and the Worker
// that draws on it (web/gs-gpu-worker.js). A MessagePort to the play Worker
// tells it, before it starts the module, whether there is a GPU, {ready}; it
// answers with the module's memory and the stream's control block, which go
// on to the Worker. Until the first picture, and from the moment the GPU
// is missing or lost, the player's own canvas shows, with what the software
// GS drew.

// How long the game's start waits for the GPU's shaders at most.
const WAIT_MS = 30000;

// screen: the player's canvas, which keeps the keyboard and the pointer. log
// takes a line of text; onLost() is called when the software GS takes over.
// Returns {port, picture, stop, lose, ready, stats}: the play Worker's port,
// the element to show full screen, a call for the run's end and one that
// loses the GPU, for tests, and what the Worker last said; null when this browser lacks a
// part of it.
export function gsGpuStart({ screen, opts = {}, waitMs = WAIT_MS, log, onLost = () => {} }) {
	if (!navigator.gpu || typeof HTMLCanvasElement.prototype.transferControlToOffscreen !== "function") {
		log("gs: no WebGPU in this browser: the software GS draws\n");
		return null;
	}
	const picture = document.createElement("div");
	picture.className = "gpu-picture";
	const canvas = document.createElement("canvas");
	canvas.className = "gpu-screen";
	canvas.style.visibility = "hidden";
	screen.replaceWith(picture);
	picture.append(screen, canvas);
	const size = () => {
		const r = devicePixelRatio || 1;
		return { w: Math.max(1, Math.round(screen.clientWidth * r)), h: Math.max(1, Math.round(screen.clientHeight * r)) };
	};
	const first = size();
	canvas.width = first.w;
	canvas.height = first.h;
	const { port1, port2 } = new MessageChannel();
	port1.onmessage = ({ data }) => worker.postMessage({ run: data });
	const worker = new Worker("gs-gpu-worker.js", { type: "module" });
	const watch = new ResizeObserver(() => worker.postMessage({ size: size() }));
	let gone = false;
	const lose = (why) => {
		if (gone) return;
		gone = true;
		clearTimeout(slow);
		canvas.style.visibility = "hidden";
		watch.disconnect();
		port1.postMessage({ ready: false }); // heard only before the module starts
		log(`gs: WebGPU: ${why.split("\n")[0]}: the software GS draws\n`);
		onLost(why);
	};
	const slow = setTimeout(() => {
		lose(`its shaders took over ${waitMs / 1000} s to compile`);
		worker.terminate();
	}, waitMs);
	const state = { picture, port: port2, stats: null, ready: null, stop: () => worker.postMessage({ stop: true }), lose: () => worker.postMessage({ lose: true }) };
	worker.onmessage = ({ data }) => {
		if (data.ready) {
			clearTimeout(slow);
			state.ready = data.ready;
			port1.postMessage({ ready: true });
			log(`gs: WebGPU: ${data.ready.info || "ready"}${data.ready.soft ? ", exact arithmetic in integers" : ""}\n`);
		} else if (data.shown && !gone) canvas.style.visibility = "";
		else if (data.attached) log("gs: WebGPU draws this run\n");
		else if (data.stats) state.stats = data.stats;
		else if (data.failed) lose(data.failed);
	};
	worker.onerror = (e) => lose(e.message || "its Worker failed to load");
	const offscreen = canvas.transferControlToOffscreen();
	worker.postMessage({ make: { canvas: offscreen, opts } }, [offscreen]);
	watch.observe(screen);
	return state;
}
