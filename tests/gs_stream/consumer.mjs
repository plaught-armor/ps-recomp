// The consumer of run.mjs's ring test on a worker_thread, as a page's
// WebGPU GS would be a Worker: gs.mjs draws the records of the ring at the
// control block its first message names (docs/gs-stream.md).
import { writeSync } from "node:fs";
import { parentPort, workerData } from "node:worker_threads";
import { Gs, VRAM_WORDS } from "./gs.mjs";

const MAGIC = 0x31525347;
const RING = 2, WORDS = 3, HEAD = 4, TAIL = 5, RB_DONE = 6, FRAME_DONE = 7, VRAM = 8, CONSUMER = 10;

const { memory, link } = workerData;
const go = new Int32Array(link); // [0] the control block's address
parentPort.postMessage("ready");
Atomics.wait(go, 0, 0);
const c = new Int32Array(memory.buffer, go[0], 32);
if (c[0] !== MAGIC || c[1] !== 1 || c[9] !== VRAM_WORDS) throw new Error("consumer: not a control block");
const size = c[WORDS];
const ring = new Uint32Array(memory.buffer, c[RING] >>> 0, size);
const shadow = new Uint32Array(memory.buffer, c[VRAM] >>> 0, VRAM_WORDS);

const gs = new Gs(new Uint32Array(VRAM_WORDS), shadow);
let quit = false;
let lastFrame = 0;
let ahead = 0;
gs.onReadback = (seq) => {
	Atomics.store(c, RB_DONE, seq);
	Atomics.notify(c, RB_DONE);
};
gs.onFrame = (seq) => {
	if (seq !== lastFrame + 1) throw new Error(`consumer: FRAME ${seq} after ${lastFrame}`);
	lastFrame = seq;
	ahead = Math.max(ahead, c[12] - seq);
	Atomics.store(c, FRAME_DONE, seq);
	Atomics.notify(c, FRAME_DONE);
};
// main.odin's last scanout, BGCOLOR dead0bad: go, as a lost device would.
gs.onScanout = (r) => {
	if (r[22] === 0xdead0bad) quit = true;
};

const lose = () => {
	Atomics.store(c, CONSUMER, 2);
	for (const w of [TAIL, RB_DONE, FRAME_DONE, CONSUMER]) Atomics.notify(c, w);
};

Atomics.store(c, CONSUMER, 1);
Atomics.notify(c, CONSUMER);
let tail = 0;
let pads = 0;
try {
	while (!quit) {
		const head = Atomics.load(c, HEAD);
		if (head === (tail | 0)) {
			Atomics.wait(c, HEAD, head);
			continue;
		}
		while ((tail | 0) !== head && !quit) {
			const at = tail & (size - 1);
			if ((ring[at] & 0xff) === 0) pads++;
			// Draw from a copy, the ring's words given back at once.
			const n = ring[at] >>> 8;
			if (n === 0 || at + n > size || n > ((head - tail) >>> 0)) throw new Error(`consumer: record of ${n} words at ${at}, head ${head}, tail ${tail}`);
			const r = ring.slice(at, at + n);
			tail = (tail + n) >>> 0;
			Atomics.store(c, TAIL, tail);
			Atomics.notify(c, TAIL);
			gs.record(r, 0);
		}
	}
	parentPort.postMessage({ count: gs.count, words: tail, pads, frames: lastFrame, ahead, pics: gs.pics.length });
} catch (e) {
	// Written here too: under play.mjs nothing hears the message.
	writeSync(2, `consumer: ${e.stack ?? e}\n`);
	parentPort.postMessage({ error: String(e.stack ?? e) });
}
lose();
