// The Worker that draws: takes the GS's command stream from the ring in the
// module's shared memory (ps2/gs/gsstream.odin; its control block below),
// runs it on web/gs-gpu.js and answers readbacks and frames. The canvas is
// an OffscreenCanvas, so no picture passes through the page.
//
// Messages in: {start: {memory, control, canvas, opts}}: the module's
// SharedArrayBuffer (or WebAssembly.Memory), the control block's byte
// address, the canvas; {size: {w, h}}: the canvas's size in device pixels;
// {view: {aspect, filter}}; {stop}. Out: {ready: info}, {failed: message}
// (WebGPU missing or lost: the producer is told through the control block and
// goes back to the software GS), {stats} each STATS_MS, {stopped}.
import { GsGpu, OP, VRAM_WORDS } from "./gs-gpu.js";

const MAGIC = 0x31525347; // "GSR1"
const VERSION = 1;
// Words of the control block.
const C = {
	MAGIC: 0, VERSION: 1, RING: 2, SIZE: 3, HEAD: 4, TAIL: 5, READBACK: 6, FRAME: 7,
	SHADOW: 8, VRAM_WORDS: 9, CONSUMER: 10, PRODUCER: 11,
};
const ATTACHED = 1;
const LOST = 2;
const STATS_MS = 1000;
// How long a wait for the producer lasts before the Worker looks again, in
// case it stopped without a notify.
const WAIT_MS = 100;

let gs = null;
let ctl = null;
let stopping = false;
let dead = false;

const tick = new MessageChannel();
const turns = [];
tick.port1.onmessage = () => turns.shift()?.();
// One turn of the event loop: messages arrive and the canvas is shown.
const turn = () => new Promise((r) => {
	turns.push(r);
	tick.port2.postMessage(0);
});

// Tells the producer that nobody draws any more; it never waits again.
function die(e) {
	if (dead) return;
	dead = true;
	if (ctl) {
		Atomics.store(ctl, C.CONSUMER, LOST);
		for (const w of [C.TAIL, C.READBACK, C.FRAME]) Atomics.notify(ctl, w);
	}
	postMessage({ failed: String(e?.stack ?? e?.message ?? e) });
}

function reply(word, seq) {
	if (dead) return;
	Atomics.store(ctl, word, seq);
	Atomics.notify(ctl, word);
}

// Waits until HEAD is no longer `head`, or a while.
async function more(head) {
	if (Atomics.waitAsync) {
		const w = Atomics.waitAsync(ctl, C.HEAD, head, WAIT_MS);
		if (w.async) await w.value;
		return;
	}
	Atomics.wait(ctl, C.HEAD, head, 2);
	await turn();
}

async function run(sab, control) {
	ctl = new Int32Array(sab, control, 32);
	if (ctl[C.MAGIC] !== MAGIC || ctl[C.VERSION] !== VERSION || ctl[C.VRAM_WORDS] !== VRAM_WORDS) throw new Error("gs stream: not a control block of version 1");
	const size = ctl[C.SIZE] >>> 0;
	const ring = new Uint32Array(sab, ctl[C.RING] >>> 0, size);
	const shadow = new Uint32Array(sab, ctl[C.SHADOW] >>> 0, VRAM_WORDS);
	const stop = new Set([OP.READBACK, OP.SCANOUT, OP.FRAME]);
	let tail = Atomics.load(ctl, C.TAIL) >>> 0;
	let frames = 0, busy = 0, since = performance.now();
	Atomics.store(ctl, C.CONSUMER, ATTACHED);
	while (!stopping && !dead) {
		const head = Atomics.load(ctl, C.HEAD) >>> 0;
		if (head === tail) {
			if (Atomics.load(ctl, C.PRODUCER) === 0 && frames > 0) break;
			await more(head | 0);
			continue;
		}
		const t = performance.now();
		const at = tail & (size - 1);
		const to = Math.min(at + ((head - tail) >>> 0), size);
		const end = gs.exec(ring, at, to, stop);
		// The last record run is the only one that can be of a `stop` kind.
		const last = gs.lastAt;
		const op = ring[last] & 255;
		let seq = 0, pages = null;
		if (op === OP.READBACK) {
			pages = ring.slice(last + 1, last + 17);
			seq = ring[last + 17] | 0;
		} else if (op === OP.FRAME) seq = ring[last + 1] | 0;
		tail = (tail + (end - at)) >>> 0;
		reply(C.TAIL, tail | 0);
		if (op === OP.READBACK) {
			await gs.readPages(pages, shadow);
			reply(C.READBACK, seq);
		} else if (op === OP.SCANOUT) {
			gs.present();
			busy += performance.now() - t;
			await turn();
			continue;
		} else if (op === OP.FRAME) {
			gs.submit();
			frames++;
			gs.device.queue.onSubmittedWorkDone().then(() => reply(C.FRAME, seq), die);
		}
		busy += performance.now() - t;
		if (performance.now() - since > STATS_MS) {
			postMessage({ stats: { frames, busyMs: busy, ms: performance.now() - since, ...gs.stats } });
			since = performance.now();
			busy = 0;
		}
	}
	if (!dead) {
		Atomics.store(ctl, C.CONSUMER, 0);
		for (const w of [C.TAIL, C.READBACK, C.FRAME]) Atomics.notify(ctl, w);
		postMessage({ stopped: true });
	}
}

onmessage = async ({ data }) => {
	try {
		if (data.start) {
			const { memory, control, canvas, opts } = data.start;
			const sab = memory instanceof SharedArrayBuffer ? memory : memory.buffer;
			ctl = new Int32Array(sab, control, 32); // for die, before run checks it
			gs = await GsGpu.make({ feedback: "fast", ...opts, canvas, onError: die });
			postMessage({ ready: { info: String(gs.info?.vendor ?? ""), probed: gs.probed, soft: gs.soft } });
			await run(sab, control);
		} else if (data.size && gs?.view) {
			gs.view.canvas.width = data.size.w;
			gs.view.canvas.height = data.size.h;
		} else if (data.view && gs?.view) {
			Object.assign(gs.view, data.view);
		} else if (data.stop) {
			stopping = true;
		}
	} catch (e) {
		die(e);
	}
};
