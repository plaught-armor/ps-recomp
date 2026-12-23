// The CPU's half of the WebGPU GS alone: web/gs-gpu.js runs each .gss
// file's stream on a device that does nothing. Prints what a stream comes to
// (batches, dispatches, tiles entered, pixels drawn serially) and how long
// recording it takes, the best of RUNS (9). No browser, nothing drawn.
//
//     node tests/gsgpu/cpu.mjs [--bench load] <.gss or .gss.gz>...
import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import { GsGpu, VRAM_WORDS } from "../../web/gs-gpu.js";
import { heavyFrame } from "../../web/gs-gpu-bench.js";

globalThis.GPUBufferUsage = new Proxy({}, { get: () => 0 });
const device = {
	limits: {}, lost: new Promise(() => {}), addEventListener() {},
	queue: { writeBuffer() {}, submit() {} },
	createCommandEncoder: () => ({
		beginComputePass: () => ({ setPipeline() {}, setBindGroup() {}, dispatchWorkgroups() {}, end() {} }),
		copyBufferToBuffer() {}, finish() {},
	}),
};
const RUNS = +(process.env.RUNS ?? 9);

function measure(name, stream, setup) {
	const g = new GsGpu(device, {}, { specialize: "off" });
	g.fixed = { upload: 1, copy: 2, scanout: 3, raster: 4, snap: 5, serial: 6, ordered: 7 };
	if (setup) {
		g.exec(setup);
		g.submit();
	}
	let best = Infinity, cpu = Infinity, stats;
	for (let i = 0; i < RUNS; i++) {
		const before = { ...g.stats };
		const t = performance.now(), c = process.threadCpuUsage();
		g.exec(stream);
		g.submit();
		best = Math.min(best, performance.now() - t);
		const used = process.threadCpuUsage(c);
		cpu = Math.min(cpu, (used.user + used.system) / 1000);
		stats = Object.fromEntries(Object.entries(g.stats).map(([k, v]) => [k, v - before[k]]));
	}
	console.log(`${name}: ${best.toFixed(2)} ms (${cpu.toFixed(2)} of this thread's CPU), ${(stream.length * 4 / 1e6).toFixed(2)} MB, ${JSON.stringify(stats)}`);
}

const args = process.argv.slice(2);
if (args[0] === "--bench") {
	const f = heavyFrame(+args[1]);
	measure(`bench frame, ${f.prims} primitives, ${(f.pixels / 1e6).toFixed(2)} Mpixel`, f.frame, f.setup);
	args.splice(0, 2);
}
for (const p of args) {
	let b = fs.readFileSync(p);
	if (p.endsWith(".gz")) b = zlib.gunzipSync(b);
	const w = new Uint32Array(b.buffer, b.byteOffset, b.length >> 2);
	const at = 2 + VRAM_WORDS;
	measure(path.basename(p), w.slice(at + 1, at + 1 + w[at]));
}
