// Runs tests/gs_stream built for wasi_wasm32 under Node: the GS stream's
// ring (ps2/gs/gsstream_wasm.odin) in shared memory, drained by a consumer
// on another thread (consumer.mjs) that draws with gs.mjs; the module's exit
// code and the consumer's own checks decide. Then once more, with `none`, on
// a host with no consumer (web/band.js NO_BAND): the software GS must draw.
// Node 24 or newer, no npm packages.
//
//   odin build tests/gs_stream -collection:ps=. -target:wasi_wasm32 \
//       -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table \
//       --growable-table --shared-memory --import-memory --export-memory \
//       --max-memory=4294967296" -out:gs_stream.wasm
//   node tests/gs_stream/run.mjs gs_stream.wasm
import { readFileSync, writeSync } from "node:fs";
import { argv, exit, stderr } from "node:process";
import { Worker } from "node:worker_threads";
import { NO_BAND } from "../../web/band.js";
import { NO_STATE } from "../../web/state.js";
import { AUDIO, CONTROL, PRESENT } from "../../web/layout.js";
import { Native } from "../../web/native.js";
import { Sdl } from "../../web/sdl.js";
import { memoryImport, Wasi } from "../../web/wasi.js";

if (argv.length !== 3) {
	console.error("usage: node tests/gs_stream/run.mjs <gs_stream.wasm>");
	exit(2);
}
const bytes = readFileSync(argv[2]);
const module = await WebAssembly.compile(bytes);
// Written straight to the fds: this thread blocks in the module. The
// scanouts' display lines are left out.
const log = (fd, text) => text.startsWith("gs: display") || writeSync(fd, text);

// One run of the module; its exit code, or 1 when the consumer found a fault.
async function run(none) {
	const memory = new WebAssembly.Memory(memoryImport(bytes));
	const link = new Int32Array(new SharedArrayBuffer(4));
	let worker = null;
	let said = null;
	if (!none) {
		worker = new Worker(new URL("./consumer.mjs", import.meta.url), { workerData: { memory, link: link.buffer } });
		await new Promise((resolve, reject) => {
			worker.once("message", resolve);
			worker.once("error", reject);
		});
		said = new Promise((resolve) => {
			worker.once("message", resolve);
			worker.once("error", (e) => resolve({ error: String(e.stack ?? e) }));
		});
	}
	const attach = (ctl) => {
		Atomics.store(link, 0, ctl);
		Atomics.notify(link, 0);
		return 1;
	};

	const wasi = new Wasi({ args: ["gs_stream", ...(none ? ["none"] : [])], env: {}, disc: new Map(), log });
	const sdl = new Sdl({
		control: new SharedArrayBuffer(CONTROL.SIZE),
		audio: new SharedArrayBuffer(AUDIO.SIZE),
		present: new SharedArrayBuffer(PRESENT.SIZE),
		post: (m) => m.log !== undefined && stderr.write(m.log),
	});
	const native = new Native({ log: (text) => stderr.write(text) });
	const instance = await WebAssembly.instantiate(module, {
		...wasi.imports,
		env: { memory },
		"system:SDL2": sdl.imports,
		"system:ps_native": native.imports,
		"system:ps_band": none ? NO_BAND : { ...NO_BAND, gs_attach: attach },
		"system:ps_state": NO_STATE,
	});
	sdl.attach(instance);
	native.attach(instance);
	let code = wasi.run(instance);
	if (!none) {
		const r = await said;
		if (r.error) {
			console.error(`consumer: ${r.error}`);
			code = 1;
		} else {
			console.log(`consumer: ${r.words} words, ${r.pads} pads, ${r.frames} frames (at most ${r.ahead} behind), ${r.pics} pictures, records by op ${JSON.stringify(r.count)}`);
			if (r.pads === 0 || r.ahead > 3) {
				console.error("consumer: the ring never wrapped, or the producer ran too far ahead");
				code = 1;
			}
		}
		await worker.terminate();
	}
	return code;
}

exit((await run(false)) || (await run(true)));
