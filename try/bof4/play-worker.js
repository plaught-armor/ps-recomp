// The play Worker: runs play.wasm (or, for the gate, another module with the
// same imports) on web/wasi.js and web/sdl.js. It never yields while the
// module runs; the page reaches it only through the SharedArrayBuffers.
import { Bands, NO_BAND } from "./band.js";
import { buildId, NetImports, NO_NET } from "./net.js";
import { LearnImports, NO_LEARN, NO_SDL, NO_VU, VuImports } from "./learn.js";
import { dataLoad, dataSave, discOf, openStored, store } from "./readers.js";
import { CONTROL, errorText } from "./layout.js";
import { HostState, NO_STATE } from "./state.js";
import { CARDS_VER, Front, stateOpen } from "./store.js";
import { Native } from "./native.js";
import { Sdl } from "./sdl.js";
import { makeMemory, memoryImport, Wasi } from "./wasi.js";

// A memory card's files in /data (core/data.odin DISC_FILES .Cards), and
// the suffix of core/file.odin write_file_atomic's tmp file (ATOMIC_TMP).
const CARDS = /^(discs\/[^/]+)\/cards[^/]*\//;
const ATOMIC_TMP = ".ps-recomp-tmp";

addEventListener("securitypolicyviolation", (e) =>
	postMessage({ csp: `csp (worker): ${e.effectiveDirective} blocked ${e.blockedURI || "inline"}` }));

// The bytes of a list of Int16Array chunks, one after the other.
function concat(chunks) {
	const out = new Uint8Array(chunks.reduce((n, c) => n + c.byteLength, 0));
	let at = 0;
	for (const c of chunks) {
		out.set(new Uint8Array(c.buffer, c.byteOffset, c.byteLength), at);
		at += c.byteLength;
	}
	return out;
}

// The transfer list for written files: each one's own buffer.
const buffers = (files) => (files ?? []).map(([, b]) => b.buffer);

// openStored tries on a held lock: LOCK_TRIES more, LOCK_WAIT_MS apart.
const LOCK_TRIES = 30;
const LOCK_WAIT_MS = 100;
// gs_warm calls per step of the raster warm (ps2/gs/warm_wasm.odin): one
// step is 1024 empty rows, so it overruns its sleep's deadline by little.
// The whole warm is 73728 calls; in Okami its nine procs reach TurboFan
// long before frame 254 (OKAMI-60 STEP 20).
const GS_WARM_STEP = 1024;

// The disc for Wasi, {disc, close()}, and how it is read, which goes to the
// page as {store: {kind, ...}}. stored: play that stored disc. store with
// files or urls: copy them into the store under that name first, and read
// them as picked or by URL if that fails (no OPFS, too little room, or the
// page wants no copy: CONTROL.NO_COPY_WORD). Neither:
// read files or urls directly.
async function discFor({ files, urls, store: name, stored }, ctl) {
	if (stored) {
		// A Worker the page just stopped (Skip on the conversion) lets go of
		// the disc's handles a little after, so a lock is tried for a while
		// before it is put down to another tab.
		for (let i = 0; ; i++) {
			try {
				return { ...(await openStored(stored)), info: { kind: "stored", name: stored } };
			} catch (e) {
				if (e.name !== "NoModificationAllowedError") throw e;
				if (i === LOCK_TRIES) throw new Error(`${stored}: this disc is playing in another tab`);
			}
			await new Promise((resolve) => setTimeout(resolve, LOCK_WAIT_MS));
		}
	}
	if (name) {
		const t0 = performance.now();
		const skip = Atomics.load(ctl, CONTROL.NO_COPY_WORD);
		// The copy's progress for the page, and whether it still wants one.
		const progress = (at, total) => {
			postMessage({ copy: { at, total } });
			return Atomics.load(ctl, CONTROL.NO_COPY_WORD) === skip;
		};
		try {
			await store(name, files ?? urls, progress);
			const d = await openStored(name);
			return { ...d, info: { kind: "opfs", name, copyMs: Math.round(performance.now() - t0) } };
		} catch (e) {
			const estimate = await navigator.storage?.estimate?.().catch(() => null);
			const fallback = { kind: files ? "file" : "url", stored: false, error: `${e.name}: ${e.message}`, estimate };
			return { disc: discOf({ files, urls }), close() {}, info: fallback };
		}
	}
	return { disc: discOf({ files, urls }), close() {}, info: { kind: files ? "file" : "url" } };
}

// How long the store Worker gets to start, and to finish its work at the end.
const STORE_WAIT_MS = 5000;

// The store Worker (store-worker.js) and the port that carries a run's
// changes to it, {w, port}, once it is running; null when it cannot start.
// It has to be running before the module is, and a Worker's own postMessage
// from here is delivered only when this Worker yields, which the run does
// not (Chrome): the changes go on a MessagePort instead. init: the first
// message's rest; its page, a port of the page's, takes what the Worker
// says, as this Worker reads nothing during the run.
async function storeWorker(init) {
	const said = (why) => {
		postMessage({ log: `play: the store cannot run beside the game (${why}); settings and memory cards are stored only when the run ends\n` });
		return null;
	};
	let w;
	try {
		w = new Worker(new URL("store-worker.js", import.meta.url), { type: "module" });
	} catch (e) {
		return said(`${e.name}: ${e.message}`);
	}
	const { port1: port, port2 } = new MessageChannel();
	w.postMessage({ ...init, port: port2 }, init.page ? [port2, init.page] : [port2]);
	const why = await new Promise((resolve) => {
		const t = setTimeout(() => resolve(`it did not start in ${STORE_WAIT_MS} ms`), STORE_WAIT_MS);
		port.onmessage = ({ data: m }) => {
			if (m.ready === undefined && m.failed === undefined) return;
			clearTimeout(t);
			resolve(m.failed ?? null);
		};
		w.onerror = (e) => {
			clearTimeout(t);
			resolve(e.message || "its script failed to load");
		};
	});
	if (why !== null) {
		w.terminate();
		port.close();
		return said(why);
	}
	w.onerror = null;
	return { w, port };
}

// wasm: the module's URL. args: argv after the program name. env: the
// module's environment. files, urls, store, stored: the disc (discFor). control,
// audio, present: the page's buffers; net, for netplay, the NET one. test: also send back, with done or
// error, the files the module wrote and, as ring.pcm, every sample it
// queued (their buffers transferred, not copied), plus the compile and run
// times. failSaves: false stores /data back only when the module exits
// with 0 (`play --convert-store`, whose failure leaves its temporary file
// there). Before /data is stored the page gets {saving}: from then on
// stopping the Worker could cut a write short. A mid-run learned compile
// (web/learn.js) goes to the page as {learn: {records, interp, buffer,
// gen, cpu}}: the LEARN buffer, made at the first, the compile's generation
// and its cpu. A mid-run VU conversion goes as {vu: {exe, vu0, vu1,
// buffer, gen}} (VuImports), on a buffer of its own.
//
// The software GS's band workers (PS_BANDS, ps2/gs/band_wasm.odin) run on
// a pool of Workers (web/band.js) made before the run: as many as
// PS_BANDS says, or by default one fewer than the CPUs, at most 8. A page
// that is not cross-origin isolated cannot share memory with them, and
// draws on this Worker.
//
// The run's game data (core/gamedata.odin) counts the CPUs (PS_CORES),
// which it writes only rounded down to 1, 2, 4, 8 or 16.
//
// out: a tool run, as a mid-run learned compile's (web/learn.js): no disc,
// no store and no window; /data holds only seed (path -> bytes), and done
// carries what the module wrote there as files.
//
// carry: the /data directory of an earlier version of the disc, whose memory
// cards this one takes when it has none (web/wasi.js); {carried: its own}
// says that it did.
//
// disc: the name the disc's states are kept under, with keepState: whether
// the run keeps states to continue from (web/state.js), every stateMs (a
// test's; else its own time). resume: the run to continue (web/store.js
// statesList); {continued: {ok, frame}} says how it went. page: a port of the
// page's for what the store Worker says. memoryMax: the most pages the
// module's memory may take (makeMemory).
//
// gpu: a MessagePort to the page's WebGPU GS (web/gs-gpu-page.js), which says
// {ready} on it, true or false; when true the module streams its GS there
// (PS_GSGPU, docs/gs-stream.md). gpuLater: the module does not wait for it:
// the software GS draws until CONTROL.GPU_WORD is 1. It starts the game then,
// or at gpuUntil (performance.timeOrigin's clock) if that comes first.
//
// useStore: a test run (test mode's convert=1) that loads and stores /data
// as a normal run does, not one from an empty /data.
//
// bands: how many band workers can draw. compiled: so many functions of the
// disc's own code run compiled from now on, more than before.
//
// saved: the run wrote one of its disc's memory cards, in this directory of
// /data.
//
// failing, with error: the guest function a conversion was compiling when it
// ended so, 0 for none (conversion in web/play.js).
onmessage = async ({ data }) => {
	const { wasm, args, env = {}, test = false, useStore = false, failSaves = true, control, audio, present, net: netBuffer, out = false, seed, disc: discName, stateMs, page, memoryMax, gpu = null, gpuLater = false, gpuUntil = 0, carry = null } = data;
	const { keepState = false, resume = null } = data;
	const gpuReady = gpu && new Promise((resolve) => {
		gpu.onmessage = ({ data: m }) => resolve(m.ready === true);
	});
	let wasi = null;
	let instance = null;
	let disc = null;
	const ring = [];
	const times = { compileMs: null, runMs: null };
	let t1 = null; // when the module started
	let stored = null; // the paths dataLoad gave, null when /data is not stored
	let writer = null; // storeWorker, while /data is stored
	let front = null; // the run's journal on this side (store.js), with writer
	let held = null; // the state continued from (stateOpen), until it is loaded
	// What of /data the store does not have yet, before done or error goes to
	// the page: a run started after it then finds the store whole.
	const save = async (ok) => {
		held?.close();
		held = null;
		if (stored === null) return;
		const beside = writer !== null;
		const failed = await writerDone();
		if (!ok && !failSaves) return;
		postMessage({ saving: true });
		// What the store Worker could not write is tried again whole.
		const files = failed ? wasi.files(wasi.data) : wasi.unstored();
		const gone = failed || !beside ? stored.filter((path) => !wasi.files(wasi.data).has(path)) : [];
		let whole = true;
		await dataSave(files, gone).catch((e) => {
			whole = false;
			postMessage({ log: `play: the data of this run cannot be stored (${e.name}: ${e.message})\n` });
		});
		// Last: until here its changes are not all in the files if the store
		// Worker failed.
		await front?.close(whole || !failed).catch(() => {});
	};
	// Waits for what was sent to the store Worker, then ends it. True when
	// some of it, or the Worker, failed. A Worker that died, whose error may
	// have gone by already, never answers: the wait has a bound.
	const writerDone = async () => {
		if (writer === null) return false;
		const { w, port } = writer;
		writer = null;
		const errors = await new Promise((resolve) => {
			const t = setTimeout(() => {
				postMessage({ log: `play: the store did not finish in ${STORE_WAIT_MS} ms\n` });
				resolve(null);
			}, STORE_WAIT_MS);
			port.onmessage = ({ data: m }) => {
				if (m.drained === undefined) return;
				clearTimeout(t);
				resolve(m.errors);
			};
			port.postMessage({ drain: 0 });
		});
		w.terminate();
		port.close();
		return errors === null || errors.length > 0;
	};
	// The files for the page, copied out of the shim's buffers.
	const written = () => {
		if (out && wasi !== null) return [...wasi.files(wasi.data)].map(([name, bytes]) => [name, bytes.slice()]);
		if (!test || wasi === null) return undefined;
		const list = [...wasi.files()].map(([name, bytes]) => [name, bytes.slice()]);
		list.push(["ring.pcm", concat(ring)]);
		return list;
	};
	try {
		const t0 = performance.now();
		// The bytes, not a stream: netplay's build id is their hash.
		const response = await fetch(wasm);
		if (!response.ok) throw new Error(`${wasm}: ${response.status}`);
		const bytes = await response.arrayBuffer();
		const module = await WebAssembly.compile(bytes);
		// play.wasm imports its memory, shared with the band Workers.
		const limits = memoryImport(bytes);
		const memory = limits && makeMemory(limits, memoryMax);
		if (memory) times.memoryMaxMiB = memory.maximumPages / 16;
		if (!out && env.PS_BANDS === undefined) {
			env.PS_BANDS = self.crossOriginIsolated ? String(Math.max(1, Math.min(navigator.hardwareConcurrency - 1, 8))) : "1";
		}
		if (!out && env.PS_CORES === undefined && navigator.hardwareConcurrency) {
			env.PS_CORES = String(navigator.hardwareConcurrency);
		}
		const nBands = out ? 1 : Number(env.PS_BANDS);
		const bands = memory && nBands > 1 && self.crossOriginIsolated
			? await Bands.make(module, memory, nBands, (id, data) => new Promise((resolve, reject) => {
					const w = new Worker(new URL("band-worker.js", import.meta.url), { type: "module" });
					w.onmessage = ({ data: m }) => {
						if (m.ready) resolve();
						else if (m.error !== undefined) reject(new Error(`band worker ${id}: ${m.error}`));
						else if (m.log !== undefined) postMessage({ log: m.log });
					};
					w.onerror = (e) => reject(new Error(`band worker ${id}: ${e.message}`));
					w.postMessage(data);
				}))
			: null;
		const net = netBuffer ? new NetImports(netBuffer, await buildId(bytes)) : null;
		const learn = out
			? null
			: new LearnImports((records, interp, buffer, gen, cpu) => {
					postMessage({ learn: { records, interp, buffer, gen, cpu } }, [records.buffer, interp.buffer]);
					return true;
				});
		const vu = out
			? null
			: new VuImports((exe, vu0, vu1, buffer, gen) => {
					postMessage({ vu: { exe, vu0, vu1, buffer, gen } }, [exe.buffer, vu0.buffer, vu1.buffer]);
					return true;
				});
		times.compileMs = Math.round(performance.now() - t0);
		const log = (_fd, text) => postMessage({ log: text });
		if (out) {
			disc = { disc: new Map(), close() {} };
		} else {
			disc = await discFor(data, new Int32Array(control));
			postMessage({ store: disc.info });
		}
		// What the module made durable in /data (wasi.js changed) is written
		// to the run's journal here, before the module goes on, and goes to
		// the store Worker, which stores it at once: a page closed skips the
		// end of the run. write_file_atomic's tmp file is left out; its rename
		// brings it. The run's game data, each time it writes it
		// (core/gamedata.odin renames a tmp file over gamedata.tsv), goes to
		// the page for its Send, and is stored when the run ends. A disc's
		// memory cards' writes are counted in its CARDS_VER, in the same
		// change, for the states to be told older or newer than them.
		let state = null;
		const cardWrites = new Map(); // a disc's directory -> its count
		const cardsOf = (dir) => {
			if (!cardWrites.has(dir)) {
				const b = wasi.files(wasi.data).get(`${dir}/${CARDS_VER}`);
				cardWrites.set(dir, b ? Number(new TextDecoder().decode(b.slice())) || 0 : 0);
			}
			return cardWrites.get(dir);
		};
		const changed = out ? null : (path, parts, size) => {
			if (path.endsWith(ATOMIC_TMP)) return false;
			if (path.split("/").at(-1) === "gamedata.tsv") {
				if (parts === null) return false;
				const copy = parts[0][1].slice();
				postMessage({ gamedata: copy }, [copy.buffer]);
				return false;
			}
			if (writer === null) return false;
			const op = parts === null ? { path, remove: true } : { path, size, parts };
			const ops = [op];
			const disc = CARDS.exec(path);
			if (disc !== null) {
				const n = cardsOf(disc[1]) + 1;
				cardWrites.set(disc[1], n);
				const ver = new TextEncoder().encode(String(n));
				ops.unshift({ path: `${disc[1]}/${CARDS_VER}`, size: ver.length, parts: [[0, ver]] });
				state?.cards();
				postMessage({ saved: disc[1] });
			}
			const rec = front.put(ops);
			writer.port.postMessage({ rec }, [rec.buffer]);
			return true;
		};
		// Learned code, then the native blob, is compiled in the pace sleep
		// before the run first calls it (web/native.js warm); PS_WARM=0
		// turns that off.
		const native = new Native({ log: (text) => postMessage({ log: text }), made: (functions) => postMessage({ compiled: functions }) });
		if (!out) postMessage({ bands: bands === null ? 0 : nBands });
		// The runtime's own raster procs go first: ps2/gs/warm_wasm.odin.
		let gsWarm = null;
		const idle = env.PS_WARM === "0" ? null : (deadline) => {
			gsWarm?.(deadline);
			native.warm(deadline);
		};
		let band = bands?.imports ?? NO_BAND;
		if (gpu && memory && (gpuLater || (await gpuReady))) {
			env.PS_GSGPU ??= gpuLater ? "later" : "1";
			const word = new Int32Array(control);
			band = { ...band, gs_attach: (block) => {
				if (block === 0) return Atomics.load(word, CONTROL.GPU_WORD);
				gpu.postMessage({ memory, control: block });
				return 1;
			} };
		}
		wasi = new Wasi({ args: [wasm.replace(/\.wasm$/, ""), ...args], env, disc: disc.disc, log, changed, idle });
		// /data from the store (readers.js), but in test mode, whose runs start
		// from an empty /data so they compare with native ones (unless useStore).
		if (seed) wasi.seed(seed);
		if ((!test || useStore) && !out && typeof navigator.storage?.getDirectory === "function") {
			try {
				const files = await dataLoad();
				stored = files.map(([path]) => path);
				wasi.seed(files, true);
				wasi.carry = carry;
				wasi.carried = (dir) => postMessage({ carried: dir });
				// A conversion that fails stores nothing (failSaves): its
				// changes wait for its end. A run's go as they are made.
				if (failSaves) {
					const run = crypto.randomUUID();
					const name = keepState && memory ? discName : undefined;
					if (name !== undefined && resume) {
						held = await stateOpen(name, resume, (text) => postMessage({ log: text }));
						if (held === null) postMessage({ continued: { ok: false } });
					}
					front = await Front.open();
					writer = await storeWorker({ journal: { run: front.run, done: front.done }, memory, disc: name, run: held?.meta.run ?? run, fresh: held === null, page });
				}
			} catch (e) {
				stored = null;
				postMessage({ log: `play: the stored data cannot be read (${e.name}: ${e.message}); this run starts without it and stores nothing\n` });
			}
		}
		if (writer !== null && keepState && discName !== undefined) {
			const busy = new Int32Array(new SharedArrayBuffer(4));
			const keep = (ptr, len, frame) => {
				const dir = wasi.discDir;
				// Without it nothing would tell the state from one older
				// than the cards.
				if (dir === "") {
					postMessage({ unkept: "the disc's directory is not known" });
					return;
				}
				Atomics.store(busy, 0, 1);
				writer.port.postMessage({ state: { ptr, len, frame, dir, cards: cardsOf(dir) }, busy });
			};
			state = new HostState({ control, held, keep, busy, every: stateMs, post: (m) => postMessage(m) });
			held = null; // the state's to close
		}
		const tee = test ? (samples) => ring.push(samples.slice()) : null;
		const sdl = out ? null : new Sdl({ control, audio, present, post: (m) => postMessage(m), tee });
		if (sdl) sdl.keeper = state;
		if (gpu && gpuLater) {
			// All else is ready: what is left of the wait.
			const left = gpuUntil - performance.timeOrigin - performance.now();
			if (left > 0) await Promise.race([gpuReady, new Promise((resolve) => setTimeout(resolve, left))]);
		}
		instance = await WebAssembly.instantiate(module, {
			...wasi.imports,
			...(memory && { env: { memory } }),
			"system:SDL2": sdl?.imports ?? NO_SDL,
			"system:ps_native": native.imports,
			"system:ps_net": net?.imports ?? NO_NET,
			"system:ps_learn": learn?.imports ?? NO_LEARN,
			"system:ps_vu": vu?.imports ?? NO_VU,
			"system:ps_band": band,
			"system:ps_state": state?.imports ?? NO_STATE,
		});
		sdl?.attach(instance);
		native.attach(instance);
		net?.attach(instance);
		learn?.attach(instance);
		vu?.attach(instance);
		state?.attach(instance);
		const warmStep = instance.exports.gs_warm;
		if (warmStep !== undefined) {
			gsWarm = (deadline) => {
				while (performance.now() < deadline) {
					if (warmStep(GS_WARM_STEP) <= 0) {
						gsWarm = null;
						return;
					}
				}
			};
		}
		t1 = performance.now();
		const code = wasi.run(instance);
		times.runMs = Math.round(performance.now() - t1);
		await save(code === 0);
		const files = written();
		postMessage({ done: { code, stats: wasi.stats, ...times }, files }, buffers(files));
	} catch (e) {
		if (t1 !== null) times.runMs = Math.round(performance.now() - t1);
		await save(false);
		const files = written();
		// The function a conversion ended at (play/convert_wasm.odin).
		const failing = instance?.exports.convert_failing?.() >>> 0;
		postMessage({ error: errorText(e), failing, times, files }, buffers(files));
	} finally {
		disc?.close();
	}
};

