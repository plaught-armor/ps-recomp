// Dev harness: runs play built for wasi_wasm32 (a FLAT build) headless under
// Node, on the play page's WASI shim and SDL imports (web/wasi.js,
// web/sdl.js), to check that it plays a disc as the native FLAT build does.
// A development tool only: needs Node 24 or newer, no npm packages.
//
//   odin build play -target:wasi_wasm32 -out:play.wasm ...
//   node tests/wasi/play.mjs <play.wasm> <out dir> <disc image> [frames]
//
// The run is headless (PS_HEADLESS=1), on the software GS that a wasm
// build takes with no PS_SW=1 (so every run checks that default), and
// ends at vblank `frames` (default 600). It dumps a hash line every 60
// frames into <out dir>/hashes.tsv (PS_DUMP_HASH=1, core/dump.odin);
// a native run with -define:PS_FLAT=true, PS_NATIVE=0 and the same PS_*
// settings writes the same file. Other PS_* variables set here are passed
// on and win over these. Every file in the disc image's directory is
// visible as /disc/<name>. The data directory is the shim's /data, empty
// at the start, or with PLAY_DATA=<dir> holding that directory's files (a
// disc directory with a wasm32 native blob and its key, for one), as the
// play page's /data holds what earlier runs stored (web/readers.js).
// PLAY_CONVERT=1 runs `play --convert-store` on the disc instead (the play
// page's step before a run): the blob and key it stores are written under
// <out dir>/data, as PLAY_DATA_OUT=1 does for a run (the mods' native
// code a run compiles and stores, for one). Prints the frame of the first
// present, the presents, the time, the memory's size at the end (its
// high-water: wasm memory only grows) and the shim's call counts to
// stderr, and exits with play's exit code.
//
// PLAY_STATES=<n>=<file>,... writes the state the page would keep, asked
// for at the run's n'th vblank, and PLAY_STATE=<file> goes on from one
// (core/state_host.odin): tests/wasi/state.mjs compares the two ways to
// one vblank. The vblanks before the state's count, for both.
//
// With PS_NET_PEER set, netplay runs over UDP from a worker_thread
// (netlink.mjs), so the peer can be another play.mjs or a native play.
// The build id is the module's (web/net.js buildId), so against a native
// peer both need PS_NET_ANY_BUILD=1.
//
// A mid-run learned compile (play/midload_learned.odin) runs on a
// worker_thread (learnlink.mjs), as the play page runs it in a Worker of
// its own (web/learn.js).
//
// With PS_BANDS=n above 1, the software GS's n band workers each run on a
// worker_thread of a pool (bandlink.mjs), as the play page's run on
// Workers (web/band.js).
import { mkdirSync, openSync, readFileSync, readSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { basename, dirname, join, resolve } from "node:path";
import { spawnSync } from "node:child_process";
import { argv, env, execPath, exit, stderr, stdout } from "node:process";
import { Worker } from "node:worker_threads";
import { LearnImports, NO_VU } from "../../web/learn.js";
import { AUDIO, CONTROL, NET, PRESENT } from "../../web/layout.js";
import { Bands, NO_BAND } from "../../web/band.js";
import { Native } from "../../web/native.js";
import { buildId, NetImports, NO_NET } from "../../web/net.js";
import { Sdl } from "../../web/sdl.js";
import { NO_STATE } from "../../web/state.js";
import { memoryImport, Wasi } from "../../web/wasi.js";

const args = argv.slice(2);
if (args.length !== 3 && args.length !== 4) {
	console.error("usage: node play.mjs <play.wasm> <out dir> <disc image> [frames]");
	exit(2);
}
const [wasm, out] = args;
const image = resolve(args[2]);
const frames = args[3] ?? "600";
if (!/^[1-9][0-9]*$/.test(frames)) {
	console.error("play.mjs: frames is not a vblank count:", frames);
	exit(2);
}

// A reader per file in the image's directory, opened on first read.
const disc = new Map();
for (const e of readdirSync(dirname(image), { withFileTypes: true })) {
	if (!e.isFile()) continue;
	const path = join(dirname(image), e.name);
	let fd;
	disc.set(e.name, {
		size: statSync(path).size,
		read(offset, length) {
			fd ??= openSync(path, "r");
			const b = new Uint8Array(length);
			for (let o = 0; o < length;) {
				const n = readSync(fd, b, o, length - o, offset + o);
				if (n === 0) return b.subarray(0, o);
				o += n;
			}
			return b;
		},
	});
}

const settings = {
	PS_HEADLESS: "1",
	PS_FRAMES: frames,
	// The shim's root, which is the out dir: core/dump.odin makes no
	// directory, and the shim's only writable directories are the root and
	// /data.
	PS_DUMP: ".",
	PS_DUMP_HASH: "1",
	PS_DUMP_EVERY: "60",
};
for (const [k, v] of Object.entries(env)) if (k.startsWith("PS_")) settings[k] = v;

const log = (fd, text) => (fd === 1 ? stdout : stderr).write(text);
const playArgs = env.PLAY_CONVERT === "1" ? ["play", "--convert-store", "/disc/" + basename(image)] : ["play", "/disc/" + basename(image)];
const wasi = new Wasi({ args: playArgs, env: settings, disc, log });
// The page's buffers, which nothing reads here: present never waits for
// a free slot, and a headless run opens no audio device.
const sdl = new Sdl({
	control: new SharedArrayBuffer(CONTROL.SIZE),
	audio: new SharedArrayBuffer(AUDIO.SIZE),
	present: new SharedArrayBuffer(PRESENT.SIZE),
	post: (m) => m.log !== undefined && stderr.write(m.log),
});
if (env.PLAY_DATA) {
	const files = new Map();
	const walk = (path, prefix) => {
		for (const e of readdirSync(path, { withFileTypes: true })) {
			if (e.isDirectory()) walk(join(path, e.name), prefix + e.name + "/");
			else if (e.isFile()) files.set(prefix + e.name, readFileSync(join(path, e.name)));
		}
	};
	walk(env.PLAY_DATA, "");
	wasi.seed(files);
}
const native = new Native({ log: (text) => stderr.write(text) });
const start = performance.now();
let first = null;
const present = sdl.present.bind(sdl);
sdl.present = () => {
	present();
	first ??= { frame: sdl.frame, ms: Math.round(performance.now() - start) };
};

const bytes = readFileSync(wasm);
const module = await WebAssembly.compile(bytes);
// play.wasm imports its memory, shared with the band workers.
const limits = memoryImport(bytes);
const memory = limits && new WebAssembly.Memory(limits);
const nBands = Number(settings.PS_BANDS ?? 1);
const bands = memory && nBands > 1
	? await Bands.make(module, memory, nBands, (_, workerData) => {
			const w = new Worker(new URL("bandlink.mjs", import.meta.url), { workerData });
			w.unref();
			return new Promise((resolve, reject) => {
				w.once("message", resolve);
				w.once("error", reject);
			});
		})
	: null;
let net = null;
if (settings.PS_NET_PEER !== undefined) {
	const buffer = new SharedArrayBuffer(NET.SIZE);
	const link = new Worker(new URL("netlink.mjs", import.meta.url), { workerData: { buffer } });
	link.unref();
	await new Promise((resolve, reject) => {
		link.once("message", resolve);
		link.once("error", reject);
	});
	// Past the ready, the module would only see the peer time out.
	link.on("error", (e) => console.error(`net: the link failed: ${e.message}`));
	net = new NetImports(buffer, await buildId(bytes));
}
// The worker is made inside the start import, while the module blocks this
// thread: its 'error' and 'message' events are never seen here, so
// learnlink.mjs catches everything and delivers a failure itself.
const learn = new LearnImports((records, interp, buffer, gen, cpu) => {
	new Worker(new URL("learnlink.mjs", import.meta.url), { workerData: { buffer, gen, module, limits, records, interp, cpu } }).unref();
	return true;
});
const keep = new Map((env.PLAY_STATES ?? "").split(",").filter(Boolean).map((s) => [Number(s.split("=")[0]), s.split("=")[1]]));
let held = env.PLAY_STATE ? readFileSync(env.PLAY_STATE) : null;
let asked = null;
let vblanks = 0;
const state = keep.size === 0 && held === null ? NO_STATE : {
	poll: () => {
		if (held !== null) return 2;
		vblanks++;
		asked = keep.get(vblanks) ?? asked;
		return asked === null ? 0 : 1;
	},
	put: (p, n, frame) => {
		stderr.write(`play.mjs: state of vblank ${vblanks} (frame ${frame}), ${n} bytes: ${asked}\n`);
		writeFileSync(asked, new Uint8Array(memory.buffer, p, n).slice());
		asked = null;
	},
	size: () => held.length,
	get: (p, n) => (new Uint8Array(memory.buffer, p, n).set(held), n),
	loaded: (ok) => {
		stderr.write(`play.mjs: state ${ok ? "loaded" : "refused"}\n`);
		held = null;
		vblanks = Number(env.PLAY_STATE_AT ?? 0);
		if (!ok) exit(1);
	},
	refuse: (p, n) => stderr.write(`play.mjs: no state at vblank ${vblanks}: ${new TextDecoder().decode(new Uint8Array(memory.buffer, p, n).slice())}\n`),
};
// PS_GSGPU=1: the GS stream's reference consumer, on a thread of its own,
// draws in place of the software GS (docs/gs-stream.md). Slow.
let gsAttach = NO_BAND.gs_attach;
if (settings.PS_GSGPU === "1") {
	const link = new Int32Array(new SharedArrayBuffer(4));
	const w = new Worker(new URL("../gs_stream/consumer.mjs", import.meta.url), { workerData: { memory, link: link.buffer } });
	w.unref();
	await new Promise((resolve, reject) => {
		w.once("message", resolve);
		w.once("error", reject);
	});
	gsAttach = (ctl) => {
		Atomics.store(link, 0, ctl);
		Atomics.notify(link, 0);
		return 1;
	};
}
const instance = await WebAssembly.instantiate(module, {
	...wasi.imports,
	...(memory && { env: { memory } }),
	"system:SDL2": sdl.imports,
	"system:ps_native": native.imports,
	"system:ps_net": net?.imports ?? NO_NET,
	"system:ps_learn": learn.imports,
	// No mid-run VU conversion here: Node runs interpret the programs.
	"system:ps_vu": NO_VU,
	"system:ps_band": { ...(bands?.imports ?? NO_BAND), gs_attach: gsAttach },
	"system:ps_state": state,
});
sdl.attach(instance);
native.attach(instance);
net?.attach(instance);
learn.attach(instance);
let code;
try {
	code = wasi.run(instance);
} catch (e) {
	// A conversion that ended at a function converts again without it, as
	// the page does (web/play.js conversion).
	const failing = instance.exports.convert_failing?.() >>> 0;
	const left = (settings.PS_CONVERT_SKIP ?? "").split(",").filter(Boolean);
	const pc = failing.toString(16);
	if (env.PLAY_CONVERT !== "1" || failing === 0 || left.includes(pc)) throw e;
	stderr.write(`play.mjs: ${pc} cannot be converted; converting the rest\n`);
	const { status } = spawnSync(execPath, argv.slice(1), { env: { ...env, PS_CONVERT_SKIP: [...left, pc].join(",") }, stdio: "inherit" });
	exit(status ?? 1);
}
const ms = Math.round(performance.now() - start);
const written = [...wasi.files()];
if (env.PLAY_CONVERT === "1" || env.PLAY_DATA_OUT === "1") for (const [path, bytes] of wasi.files(wasi.data)) written.push(["data/" + path, bytes]);
for (const [path, bytes] of written) {
	const to = join(resolve(out), path);
	mkdirSync(dirname(to), { recursive: true });
	writeFileSync(to, bytes);
}
const mib = Math.round(instance.exports.memory.buffer.byteLength / 2 ** 20);
stderr.write(`play.mjs: exit ${code}, first present ${first ? `#${first.frame} at ${first.ms} ms` : "none"}, ${sdl.frame} presents, ${ms} ms, memory ${mib} MiB\n`);
stderr.write(`wasi: ${JSON.stringify(wasi.stats)}\n`);
exit(code);
