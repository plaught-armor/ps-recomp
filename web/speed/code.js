// Loads speed.wasm (tests/speed) and gives its timed runs: the project's
// recompiler and runtime, linked as the play page links them (../native.js,
// ../wasi.js) but on a memory that is not shared, since this page is not
// cross-origin isolated. Runs in a Worker, Node or a bare JavaScript shell.
import { Native } from "./native.js";
import { Wasi } from "./wasi.js";

// A converted module imports env.memory as shared, up to 4 GiB
// (recomp/native/wasm.odin's import section): the bytes of that import, and
// the same not shared. The code inside is the same either way.
const SHARED = [0x03, 0x65, 0x6e, 0x76, 0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 0x02, 0x03];

class PlainNative extends Native {
	// No warming: the timed runs settle by themselves, and Chrome 159 closes
	// the tab when Native.warm calls these functions on its dummy memory.
	enqueue() {}

	instantiate(code, n, ...rest) {
		const b = new Uint8Array(this.memory.buffer, code, n);
		const end = Math.min(n, 4096) - SHARED.length;
		for (let i = 8; i < end; i++) {
			if (SHARED.every((v, k) => b[i + k] === v)) {
				b[i + SHARED.length - 1] = 0x01;
				break;
			}
		}
		const t = performance.now();
		const base = super.instantiate(code, n, ...rest);
		this.compileMs = (this.compileMs ?? 0) + performance.now() - t;
		return base;
	}
}

// load(bytes) runs the module's own check (each program interpreted, then
// converted and compared) and returns {check, ee(p, laps), vu(batches),
// recheck(), native}. Throws with the module's messages when it fails.
export async function load(bytes) {
	let out = "", err = "";
	const wasi = new Wasi({ args: ["speed"], env: {}, disc: new Map(), log: (fd, text) => (fd === 1 ? (out += text) : (err += text)) });
	const native = new PlainNative({ log: (text) => (err += text) });
	const t0 = performance.now();
	const module = await WebAssembly.compile(bytes);
	const loadMs = performance.now() - t0;
	const imports = { ...wasi.imports, "system:ps_native": native.imports };
	// The runtime also imports SDL and the band Workers; nothing timed here
	// calls them.
	for (const { module: m, name, kind } of WebAssembly.Module.imports(module)) {
		if (kind !== "function") continue;
		imports[m] ??= {};
		if (imports[m][name] === undefined) imports[m] = { ...imports[m], [name]: () => 0 };
	}
	const instance = await WebAssembly.instantiate(module, imports);
	native.attach(instance);
	const t1 = performance.now();
	const code = wasi.run(instance);
	const line = out.split("\n").find((l) => l.startsWith("{"));
	if (code !== 0 || line === undefined) throw new Error(`the converted code did not start (${code}): ${err.slice(-400)}`);
	const check = { ...JSON.parse(line), loadMs, setupMs: performance.now() - t1, convertMs: native.compileMs, log: err.split("\n").filter((l) => l !== "" && !l.startsWith("ee: interpreting")).join("\n") };
	const x = instance.exports;
	return {
		check,
		memoryBytes: () => x.memory.buffer.byteLength,
		ee: (p, laps) => x.speed_ee(p, laps),
		vu: (batches) => x.speed_vu(batches),
		recheck: () => x.speed_check(), // 0: every checksum still right
	};
}

// The three timed runs: how each is called, and its unit.
export const RUNS = [
	{ id: "logic", run: (c, n) => c.ee(0, n), unit: "instructions" },
	{ id: "maths", run: (c, n) => c.ee(1, n), unit: "instructions" },
	{ id: "vertex", run: (c, n) => c.vu(n), unit: "vertices" },
];

// The made-up frame the page judges by, in laps of each: 2.49 million
// instructions, about half of what the PS2's main chip could step through in
// a 60th of a second at one a tick (294.9 MHz), and 15,040 vertices. No
// game's frame was measured to choose it.
export const FRAME = { logic: 9, maths: 7, vertex: 188 };
export const frameWork = (check) => ({
	instructions: FRAME.logic * check.logicInsns + FRAME.maths * check.mathsInsns,
	vertices: FRAME.vertex * 80,
});
export function runFrame(c, laps) {
	if (laps.logic) c.ee(0, laps.logic);
	if (laps.maths) c.ee(1, laps.maths);
	if (laps.vertex) c.vu(laps.vertex);
}
// The frame's two halves, which two Workers can run side by side: the main
// chip's code, and the 3D points.
export const halves = ({ logic, maths, vertex }) => [{ logic, maths }, { vertex }];

// Times run in slices of about 60 ms, long against a clock that may tick
// only every millisecond, for ms and then, up to three times as long, while
// it still gets faster: a browser compiles hot code again in the background,
// and Safari's engine takes seconds over it. rate is the middle one of the
// last ten slices, units a second; worst and best are of those; slices and
// firstMs (the first run, not yet compiled) say how it got there.
export function time(c, run, ms, onSlice) {
	const now = () => performance.now();
	const middle = (a) => a.slice().sort((x, y) => x - y)[a.length >> 1];
	let n = 1, t0 = now(), units = run(c, 1), took = now() - t0;
	const firstMs = took;
	while (took < 25) {
		n *= 2;
		t0 = now();
		units = run(c, n);
		took = now() - t0;
	}
	const rates = [], N = 10;
	const began = now();
	for (;;) {
		const spent = now() - began, k = rates.length;
		if (k >= N && spent > 3 * ms) break;
		if (k >= 2 * N && spent > ms && middle(rates.slice(-N)) < 1.04 * middle(rates.slice(-2 * N, -N))) break;
		n = Math.min(Math.max(1, Math.round((n * 60) / Math.max(took, 1))), n * 4);
		t0 = now();
		units = run(c, n);
		took = now() - t0;
		rates.push((units / took) * 1000);
		onSlice?.(rates.at(-1), rates.length);
	}
	const last = rates.slice(-N);
	return { rate: middle(last), worst: Math.min(...last), best: Math.max(...last), slices: rates.length, seconds: (now() - began) / 1000, firstMs };
}
