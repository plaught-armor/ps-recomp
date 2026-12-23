// The speed page: one button runs every measure in turn, each on its own
// line, then says in plain words what they mean, shows exactly what may be
// saved, and saves or copies only on a press. The readings so far are kept
// in this browser's own storage after every step, so a page the phone closed
// (the memory test can cause that) comes back with them.
import { device, features, refresh } from "./device.js";
import { FRAME, frameWork } from "./code.js";
import * as raster from "./raster.js";

const $ = (id) => document.getElementById(id);
const FRAME_MS = 1000 / 60;
const LAYERS = 8;
const KEY = "speed-check-1";
const TRYING = "speed-check-1-trying";

// ---- what this browser remembers ----

const store = {
	works: false,
	get(k) {
		try {
			return JSON.parse(localStorage.getItem(k));
		} catch {
			return null;
		}
	},
	set(k, v) {
		try {
			if (v === null) localStorage.removeItem(k);
			else localStorage.setItem(k, JSON.stringify(v));
			return true;
		} catch {
			return false;
		}
	},
};
store.works = store.set("speed-check-probe", 1) && store.get("speed-check-probe") === 1;
store.set("speed-check-probe", null);

let result = null; // all readings of this run, what is shown, saved and copied
const remember = () => store.set(KEY, result);

// ---- numbers as text ----

const round = (v, digits = 3) => (Number.isFinite(v) ? Number(v.toPrecision(digits)) : null);
const say = (v, digits = 3) => (Number.isFinite(v) ? Number(v.toPrecision(digits)).toLocaleString("en-US") : "?");
const ms = (v) => `${v < 10 ? v.toFixed(1) : Math.round(v)}\u00a0ms`;
const sentence = (t) => t[0].toUpperCase() + t.slice(1);
const size = (mb) => (mb >= 1024 ? `${say(mb / 1024, 3)} GB` : `${mb} MB`);

// ---- workers ----

// A module Worker from the page's own files, once it says it is ready. Where
// the page may not start one by address, a small blob that imports it.
async function worker(file) {
	const url = new URL(file, import.meta.url).href;
	const start = (from) =>
		new Promise((resolve, reject) => {
			const w = new Worker(from, { type: "module" });
			const quit = setTimeout(() => no("it did not start"), 15000);
			const no = (why) => {
				clearTimeout(quit);
				w.terminate();
				reject(new Error(`${file}: ${why}`));
			};
			w.onerror = (e) => no(e.message || "refused");
			w.onmessage = ({ data }) => {
				if (!data.ready) return;
				clearTimeout(quit);
				w.onerror = w.onmessage = null;
				resolve(w);
			};
		});
	try {
		return await start(url);
	} catch (first) {
		const blob = URL.createObjectURL(new Blob([`import ${JSON.stringify(url)};`], { type: "text/javascript" }));
		try {
			return await start(blob);
		} catch {
			throw first;
		} finally {
			URL.revokeObjectURL(blob);
		}
	}
}

// Send m and wait for the message that until picks; others go to also.
function ask(w, m, until, also = () => {}, limit = 60000) {
	return new Promise((resolve, reject) => {
		const end = (f, v) => {
			clearTimeout(quit);
			w.onmessage = w.onerror = null;
			f(v);
		};
		const quit = setTimeout(() => end(reject, new Error("it took too long")), limit);
		w.onerror = (e) => end(reject, new Error(e.message || "it stopped"));
		w.onmessage = ({ data }) => {
			if (data.fail) end(reject, new Error(data.message ?? data.fail));
			else if (until(data)) end(resolve, data);
			else also(data);
		};
		w.postMessage(m);
	});
}
const did = (what) => (d) => d.done === what;

// ---- the steps ----

let codeWorker = null;
const line = (id) => $("steps").querySelector(`[data-id="${id}"]`);
const tell = (id, text) => (line(id).lastElementChild.textContent = text);

async function timed(id, runMs) {
	codeWorker ??= await worker("code-worker.js");
	return ask(codeWorker, { do: "time", id, ms: runMs }, did("time"), (d) => {
		if (d.progress === "vertex") tell(id, `${say(d.rate / 60e3)} thousand points a frame`);
		else if (d.progress === "frame") tell(id, ms(1000 / d.rate));
		else if (d.progress) tell(id, `${say(d.rate / 1e6)} million a second`);
	});
}

const STEPS = [
	{
		id: "device", name: "This device and browser", secs: 2,
		async run() {
			const d = await device();
			result.device = { model: d.models.length === 1 ? d.models[0] : null, guesses: d.models, system: d.system, browser: d.browser, cores: d.cores, screen: d.screen };
			result.device.refresh = await refresh();
			result.browser = features();
			models();
			return `${d.browser}, ${d.system}`;
		},
	},
	{
		id: "load", name: "Converting PS2 code", secs: 5,
		async run() {
			codeWorker = await worker("code-worker.js");
			const { check, memoryBytes } = await ask(codeWorker, { do: "load", url: new URL("speed.wasm", import.meta.url).href }, did("load"));
			result.code = { convertMs: round(check.convertMs), startMs: round(check.loadMs + check.setupMs), memoryMB: memoryBytes >> 20, exact: true };
			result.code.frame = frameWork(check);
			return "done, and the answers match";
		},
	},
	{
		id: "logic", name: "Game logic", secs: 6,
		async run() {
			const t = await timed("logic", 4500);
			result.code.logic = { perSecond: round(t.rate), slowest: round(t.worst), firstMs: round(t.firstMs), settledAfterS: round(t.seconds) };
			return `${say(t.rate / 1e6)} million steps a second`;
		},
	},
	{
		id: "maths", name: "Game maths", secs: 6,
		async run() {
			const t = await timed("maths", 4500);
			result.code.maths = { perSecond: round(t.rate), slowest: round(t.worst), firstMs: round(t.firstMs), settledAfterS: round(t.seconds) };
			return `${say(t.rate / 1e6)} million steps a second`;
		},
	},
	{
		id: "vertex", name: "3D points moved and lit", secs: 6,
		async run() {
			const t = await timed("vertex", 4500);
			result.code.vertices = { perSecond: round(t.rate), slowest: round(t.worst), perFrameAt60: round(t.rate / 60), firstMs: round(t.firstMs), settledAfterS: round(t.seconds) };
			return `${say(t.rate / 60)} in each 60th of a second`;
		},
	},
	{
		id: "frame", name: "One made-up game frame", secs: 5,
		async run() {
			const t = await timed("frame", 3500);
			const { wrong } = await ask(codeWorker, { do: "check" }, did("check"));
			result.code.exact = wrong === 0;
			result.code.frameMs = round(1000 / t.rate);
			result.code.frameMsSlowest = round(1000 / t.worst);
			if (wrong !== 0) throw new Error("some answers came out wrong");
			return ms(1000 / t.rate);
		},
	},
	{ id: "gpu", name: "Drawing", secs: 11, run: drawing },
	{
		id: "storage", name: "Storage", secs: 6,
		async run() {
			const e = await navigator.storage?.estimate?.().catch(() => null);
			result.storage = { allowedGB: e?.quota ? round(e.quota / 2 ** 30) : null };
			if (navigator.storage?.getDirectory === undefined) throw new Error("not offered by this browser");
			const w = await worker("store-worker.js");
			try {
				const t = await new Promise((resolve, reject) => {
					let end = null;
					const quit = setTimeout(() => reject(new Error("it took too long")), 40000);
					w.onmessage = ({ data }) => {
						if (data.progress) tell("storage", `${data.progress === "write" ? "wrote" : "read"} ${data.mb} MB`);
						else if (data.closed) clearTimeout(quit), end.done ? resolve(end) : reject(new Error(end.fail));
						else end = data;
					};
					w.postMessage({ go: true });
				});
				Object.assign(result.storage, { testedMB: t.mb, writeMBs: round(t.writeMBs), readMBs: round(t.readMBs) });
				return `writes ${say(t.writeMBs)}, reads ${say(t.readMBs)} MB a second`;
			} finally {
				w.terminate();
			}
		},
	},
	{
		id: "memory", name: "Memory", secs: 8,
		async run() {
			codeWorker?.terminate(); // gives its memory back
			codeWorker = null;
			// Without a note that lasts, a page closed here would come back with
			// nothing: stay well under what phones are known to allow.
			const steps = [128, 256, 384, 512, 640, 768, 896, 1024];
			if (store.works) steps.push(1280, 1536);
			await memory(steps, (t) => tell("memory", t));
			return `${size(result.memory.heldMB)} worked${result.memory.refusedMB ? `, ${size(result.memory.refusedMB)} did not` : ""}`;
		},
	},
];

async function memory(steps, progress) {
	const w = await worker("memory-worker.js");
	try {
		const { limits } = await ask(w, { limits: true }, (d) => d.limits);
		result.memory = { heldMB: 0, refusedMB: null, closedAtMB: null, mayDeclareMB: limits.plain, mayDeclareSharedMB: limits.shared };
		for (const mb of steps) {
			progress(`trying ${size(mb)}`);
			remember();
			store.set(TRYING, mb);
			await rest(120);
			let r;
			try {
				r = await ask(w, { try: mb }, (d) => d.held || d.refused, undefined, 30000);
			} catch {
				r = { refused: mb }; // the Worker was ended for it
			}
			if (r.refused) {
				result.memory.refusedMB = mb;
				break;
			}
			result.memory.heldMB = mb;
			await rest(200); // a phone short of memory acts a moment later
		}
	} finally {
		w.terminate();
		store.set(TRYING, null);
		remember();
	}
}
const rest = (t) => new Promise((r) => setTimeout(r, t));

// ---- drawing ----

async function gpuDevice() {
	if (!navigator.gpu) throw new Error("this browser has no WebGPU");
	const adapter = await navigator.gpu.requestAdapter({ powerPreference: "high-performance" });
	if (!adapter) throw new Error("WebGPU found no graphics chip");
	return { adapter, device: await adapter.requestDevice() };
}

// Milliseconds a frame: batches sent and waited for, long against a coarse
// clock, the middle one of those after the first.
async function frameTime(device, r, budget, progress) {
	const batch = async (n) => {
		const t = performance.now();
		for (let k = 0; k < n; k++) r.frame();
		await device.queue.onSubmittedWorkDone();
		return (performance.now() - t) / n;
	};
	let n = 1, each = await batch(1);
	const end = performance.now() + budget;
	const all = [each];
	while (performance.now() < end) {
		n = Math.max(1, Math.min(n * 4, Math.round(200 / Math.max(each, 0.05))));
		each = await batch(n);
		all.push(each);
		progress(each);
	}
	const settled = all.slice(all.length > 3 ? all.length >> 1 : all.length > 1 ? 1 : 0).sort((a, b) => a - b);
	return settled[settled.length >> 1];
}

async function drawing() {
	result.drawing = { frameMs: null };
	const { adapter, device } = await gpuDevice();
	const info = adapter.info ?? {};
	const l = device.limits;
	result.drawing = {
		chip: [info.vendor, info.architecture, info.description].filter(Boolean).join(" ") || "not told",
		software: info.isFallbackAdapter === true || /swiftshader|llvmpipe|basic render/i.test(`${info.architecture} ${info.description}`),
		program: raster.NAME, frameMs: null,
		limits: Object.fromEntries(["maxStorageBufferBindingSize", "maxBufferSize", "maxStorageBuffersPerShaderStage", "maxComputeInvocationsPerWorkgroup", "maxComputeWorkgroupStorageSize"].map((k) => [k, adapter.limits[k] ?? l[k]])),
		features: [...adapter.features].sort(),
	};
	const wrong = [];
	device.onuncapturederror = (e) => wrong.push(e.error.message);
	try {
		const times = {};
		for (const layers of [LAYERS, 2 * LAYERS]) {
			const scene = raster.makeScene(layers);
			const r = await raster.create(device, scene);
			if (layers === LAYERS) {
				r.frame();
				const got = await r.picture();
				show(got);
				const want = raster.reference(scene);
				let off = 0;
				for (let k = 0; k < want.length; k++) if (want[k] !== got[k]) off++;
				Object.assign(result.drawing, { exact: off === 0, wrongPixels: off, compileMs: round(r.info.compileMs), triangles: scene.triangles, layers });
				await rest(30);
			}
			times[layers] = await frameTime(device, r, 3000, (t) => tell("gpu", `${ms(t)} for ${layers} layers`));
			r.destroy();
		}
		const pixels = raster.WIDTH * raster.HEIGHT;
		result.drawing.frameMs = round(times[LAYERS]);
		result.drawing.frameMs16 = round(times[2 * LAYERS]);
		result.drawing.megapixelsPerSecond = round((pixels * 2 * LAYERS) / times[2 * LAYERS] / 1000);
		if (wrong.length > 0) throw new Error(wrong[0].slice(0, 120));
		if (!result.drawing.exact) throw new Error(`${result.drawing.wrongPixels} pixels came out wrong`);
		return `${ms(times[LAYERS])} a frame, every pixel right`;
	} finally {
		device.destroy();
	}
}

function show(px) {
	const image = new ImageData(new Uint8ClampedArray(px.buffer.slice(0)), raster.WIDTH, raster.HEIGHT);
	for (let k = 3; k < image.data.length; k += 4) image.data[k] = 255;
	$("picture").getContext("2d").putImageData(image, 0, 0);
}

// ---- the quick test ----

async function quick() {
	const awake = await stayAwake();
	$("start").disabled = true;
	$("start").textContent = "Testing";
	for (const id of ["result", "heat", "save", "more", "others"]) $(id).hidden = true;
	result = { test: "device speed check 1", day: today(), problems: {} };
	store.set(TRYING, null);
	$("steps").replaceChildren(...STEPS.map((s) => {
		const li = document.createElement("li");
		li.dataset.id = s.id;
		li.append(Object.assign(document.createElement("b"), { textContent: s.name }), document.createElement("span"));
		return li;
	}));
	$("running").hidden = false;
	$("running").scrollIntoView({ block: "start" });
	const total = STEPS.reduce((n, s) => n + s.secs, 0);
	let before = 0, hiddenIn = null;
	const away = () => document.hidden && (hiddenIn ??= document.querySelector("#steps .on")?.dataset.id);
	document.addEventListener("visibilitychange", away);
	for (const s of STEPS) {
		$("now").textContent = s.name;
		line(s.id).className = "on";
		const began = performance.now();
		const move = () => {
			const part = Math.min(0.96, (performance.now() - began) / 1000 / s.secs);
			const at = Math.round(((before + part * s.secs) / total) * 100);
			$("bar").firstElementChild.style.width = `${at}%`;
			$("bar").setAttribute("aria-valuenow", at);
		};
		const timer = setInterval(move, 200);
		try {
			tell(s.id, await s.run());
			line(s.id).className = "ok";
		} catch (e) {
			result.problems[s.id] = String(e?.message ?? e).slice(0, 200);
			tell(s.id, result.problems[s.id]);
			line(s.id).className = "bad";
		}
		clearInterval(timer);
		before += s.secs;
		remember();
	}
	document.removeEventListener("visibilitychange", away);
	if (hiddenIn) result.problems.away = `the page was not on screen during: ${hiddenIn}`;
	codeWorker?.terminate();
	codeWorker = null;
	awake?.release().catch(() => {});
	$("running").hidden = true;
	$("start").disabled = false;
	$("start").textContent = "Test again";
	remember();
	finish();
	$("result").scrollIntoView({ block: "start" });
}

const today = () => {
	const d = new Date();
	return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
};
const stayAwake = async () => navigator.wakeLock?.request("screen").catch(() => null) ?? null;

// ---- what it means ----

function finish() {
	const { code, drawing: d, memory: m, storage: s } = result;
	const cpu = code?.frameMs ?? null, gpu = d?.frameMs ?? null;
	const right = code?.exact !== false && d?.exact !== false;
	const slow = Math.max(cpu ?? 0, gpu ?? 0);
	const times = FRAME_MS / slow;
	let verdict, why;
	if (cpu === null) {
		verdict = "The main test could not run here.";
		why = "This browser stopped the converted PS2 code, so there is no speed to judge. The reason is in the result below.";
	} else if (!right) {
		verdict = "It ran, but some answers were wrong.";
		why = "The speeds below do not count until that is understood. Please save or copy this result: it is a useful one.";
	} else if (gpu === null) {
		verdict = cpu <= FRAME_MS ? "The code side is fast enough. Drawing could not be tested." : "The code side is too slow for 60 frames a second, and drawing could not be tested.";
		why = `Our made-up game frame took ${ms(cpu)} of the 16.7\u00a0ms that 60 frames a second allows. ${navigator.gpu ? "Drawing failed here; the reason is in the result below." : "Drawing needs WebGPU, which this browser does not offer."}`;
	} else {
		verdict = times >= 2 ? "Fast, with room to spare on our made-up frame."
			: times >= 1.25 ? "Fast enough for our made-up frame, with some room."
			: times >= 1 ? "Only just fast enough for our made-up frame."
			: "Too slow for our made-up frame at 60 a second.";
		why = `Code and drawing run side by side, so the slower one counts: ${ms(slow)} of the 16.7\u00a0ms that 60 frames a second allows.${d.software ? " This browser drew with the processor, not a graphics chip, so the drawing number is far below what the device can do." : ""}`;
	}
	$("verdict").textContent = verdict.replaceAll("made-up", "made\u2011up");
	$("why").textContent = why;

	const scale = Math.max(FRAME_MS, slow);
	const bar = (name, took) => {
		const p = document.createElement("p"), t = document.createElement("div"), i = document.createElement("i");
		p.textContent = took === null ? `${name}: not measured` : `${name}: ${ms(took)}`;
		t.className = took > FRAME_MS ? "track over" : "track";
		i.style.width = `${((took ?? 0) / scale) * 100}%`;
		t.style.setProperty("--limit", `${(FRAME_MS / scale) * 100}%`);
		t.append(i);
		return [p, t];
	};
	const axis = document.createElement("div");
	axis.className = "axis";
	axis.append(...["0", scale > FRAME_MS ? `${ms(scale)}. The line marks 16.7\u00a0ms` : "16.7\u00a0ms, the limit"].map((x) => Object.assign(document.createElement("span"), { textContent: x })));
	$("budget").replaceChildren(...bar("Code", cpu), ...bar("Drawing", gpu), axis);

	const big = [
		["PS2 code", "logic", code?.logic && `${say(code.logic.perSecond / 1e6)} million`, `steps a second in game logic, ${code?.maths ? say(code.maths.perSecond / 1e6) : "?"} million in game maths`],
		["3D points", "vertex", code?.vertices && say(code.vertices.perFrameAt60), "moved, lit and packed in each 60th of a second, with nothing else running"],
		["Drawing", "gpu", d?.megapixelsPerSecond && (d.megapixelsPerSecond >= 1000 ? `${say(d.megapixelsPerSecond / 1000)} billion` : `${say(d.megapixelsPerSecond)} million`), `textured pixels a second at the PS2's own picture size${d?.software ? ", drawn by the processor and not a graphics chip" : ""}`],
		["Memory", "memory", m && (m.heldMB ? size(m.heldMB) : null), m?.closedAtMB ? `held safely. The browser closed the page at ${size(m.closedAtMB)}` : m?.refusedMB ? `held safely. ${size(m.refusedMB)} was refused` : "held safely. The test stopped there by choice"],
		["Storage", "storage", s?.writeMBs && `${say(s.writeMBs)} MB/s`, `writing, ${s ? say(s.readMBs) : "?"} MB/s reading back${s?.allowedGB ? `. This page may use ${say(s.allowedGB)} GB` : ""}`],
	];
	if (result.heat) big.push(["When warm", "heat", `${result.heat.lastOnTime}%`, `of frames on time at the end, ${result.heat.firstOnTime}% at the start, after ${say(result.heat.minutes)} minutes`]);
	$("big").replaceChildren(...big.map(([name, step, value, text]) => {
		const box = document.createElement("div"), dd = document.createElement("dd");
		dd.append(Object.assign(document.createElement("b"), { textContent: value || "No reading" }), Object.assign(document.createElement("span"), { textContent: value ? text : sentence(result.problems?.[step] ?? "not measured") }));
		box.append(Object.assign(document.createElement("dt"), { textContent: name }), dd);
		return box;
	}));
	const f = code?.frame;
	$("honest").textContent = `${f ? `The made-up frame is ours: ${say(f.instructions / 1e6)} million PS2 steps, ${f.vertices.toLocaleString("en-US")} points and ${LAYERS} full screens of drawing. ` : ""}We have not measured what real games ask for in the same units, so this page cannot name games that would run.`;
	for (const id of ["result", "save", "more"]) $(id).hidden = false;
	$("heat").hidden = cpu === null || !right;
	models();
	exact();
	saved();
}

// ---- save and copy ----

function models() {
	const g = result?.device?.guesses ?? [];
	const names = [...new Set([...g, "iPhone", "iPad", "Android phone", "Android tablet", "Steam Deck", "Windows PC", "Mac", "Linux PC", "Chromebook", "Another device"])];
	const now = result?.device?.model;
	if (now && !names.includes(now)) names.unshift(now);
	$("model").replaceChildren(...(g.length === 1 ? [] : [new Option(g.length > 1 ? "Choose, if you know" : "Not told", "")]), ...names.map((n) => new Option(n, n)));
	$("model").value = now ?? "";
}
$("model").onchange = () => {
	result.device.model = $("model").value || null;
	remember();
	exact();
	changed();
};
const exact = () => ($("exact").textContent = JSON.stringify(result, null, 2));

let db = null, savedAs = null;
function saved() {
	$("keep").hidden = db === null;
	$("copy").className = db === null ? "go" : "line";
}
function changed() {
	$("keep").disabled = false;
	$("keep").textContent = savedAs ? "Save the new readings" : "Save this result";
}

$("keep").onclick = async () => {
	$("keep").disabled = true;
	$("said").textContent = "Saving";
	try {
		// A random name for the entry, not one from the device or the person.
		savedAs ??= Array.from(crypto.getRandomValues(new Uint8Array(8)), (b) => b.toString(16).padStart(2, "0")).join("");
		await db.doc(`results/${savedAs}`).set(JSON.parse($("exact").textContent));
		$("said").textContent = "Saved. Thank you.";
		$("keep").textContent = "Saved";
	} catch {
		$("said").textContent = "It could not be saved from here. Copy the result and send it instead.";
		$("keep").disabled = false;
	}
};
$("copy").onclick = async () => {
	const c = result.code, head = `Device speed check, ${result.device?.model ?? "device not named"}, ${result.device?.browser ?? ""}: code ${c?.frameMs ? ms(c.frameMs) : "?"}, drawing ${result.drawing?.frameMs ? ms(result.drawing.frameMs) : "?"} a frame`;
	try {
		await navigator.clipboard.writeText(`${head}\n${JSON.stringify(result)}`);
		$("said").textContent = "Copied. Paste it into a message.";
	} catch {
		const r = document.createRange();
		r.selectNodeContents($("exact"));
		getSelection().removeAllRanges();
		getSelection().addRange(r);
		$("said").textContent = "The browser would not copy it. The result is selected: copy it by hand.";
	}
};

// The artifact's own store, where the page has one and this visitor may
// write to it. Absent on any other host.
(async () => {
	const claude = globalThis.claude;
	const [store_, user] = await Promise.all([claude?.use?.("db"), claude?.use?.("user")]).catch(() => []);
	if (!store_) return;
	const may = await user?.can?.("data.write");
	if (may !== false) db = store_;
	saved();
	try {
		store_.collection("results").onSnapshot((snap) => rows(snap.docs.map((d) => d.data())), () => {});
	} catch {}
})().catch(() => {});

function rows(all) {
	if (all.length === 0) return;
	$("others").hidden = false;
	$("rows").replaceChildren(...all.map((r) => {
		const tr = document.createElement("tr");
		const cells = [
			`${r.device?.model ?? r.device?.system ?? "Unknown"}, ${r.device?.browser ?? ""}`,
			r.code?.frameMs ? ms(Number(r.code.frameMs)) : "none",
			r.drawing?.frameMs ? ms(Number(r.drawing.frameMs)) : "none",
			r.memory?.heldMB ? size(Number(r.memory.heldMB)) : "none",
		];
		tr.append(...cells.map((c) => Object.assign(document.createElement("td"), { textContent: c })));
		return tr;
	}));
}

// ---- heat ----

const PART = 30; // seconds a bar
const PARTS = 40;
let heat = null;

$("heat-go").onclick = () => (heat ? heat.stop("stopped by hand") : warm().catch((e) => {
	$("heat-text").textContent = `The heat test stopped: ${e.message}`;
	heat = null;
	$("heat-go").textContent = "Start the heat test";
}));

async function warm() {
	$("heat-go").disabled = true;
	$("start").disabled = $("memory-go").disabled = true;
	let awake = await stayAwake();
	const w = await worker("code-worker.js");
	await ask(w, { do: "load", url: new URL("speed.wasm", import.meta.url).href }, did("load"));
	await ask(w, { do: "time", id: "frame", ms: 1500 }, did("time")); // compiled in full first
	// Aim at 11 of the 16.7 ms at most, so a device that cannot do the whole
	// frame still shows whether it slows down.
	const share = Math.min(1, 11 / result.code.frameMs);
	const laps = Object.fromEntries(Object.entries(FRAME).map(([k, n]) => [k, Math.max(1, Math.round(n * share))]));
	// No drawing at all where even one layer would be late.
	const layers = result.drawing?.frameMs ? Math.min(LAYERS, Math.floor((LAYERS * 11) / result.drawing.frameMs)) : 0;
	let gpu = null, busy = 0;
	const makeGpu = async () => {
		if (layers === 0) return;
		const { device } = await gpuDevice();
		const r = await raster.create(device, raster.makeScene(layers));
		gpu = { device, r };
		device.lost.then(() => gpu?.device === device && (gpu = null));
	};
	await makeGpu();

	const parts = [];
	const fresh = () => ({ asked: 0, onTime: 0, cpu: 0, cpuN: 0, gpu: 0, gpuN: 0, secs: 0 });
	let part = fresh(), late = new Set(), last = performance.now(), pauses = 0;
	const clock = () => performance.timeOrigin + performance.now();
	$("heat-live").hidden = false;
	$("heat-go").disabled = false;
	$("heat-go").textContent = "Stop the heat test";
	const close = () => {
		if (part.asked > 0) {
			parts.push({ onTime: Math.round((1000 * part.onTime) / part.asked) / 10, codeMs: round(part.cpu / part.cpuN), drawMs: part.gpuN ? round(part.gpu / part.gpuN) : null, secs: Math.round(part.secs) });
		}
		part = fresh();
		record();
	};
	const record = (why) => {
		if (parts.length === 0) return;
		result.heat = {
			minutes: round(parts.reduce((n, p) => n + p.secs, 0) / 60), firstOnTime: parts[0].onTime, lastOnTime: parts.at(-1).onTime,
			load: { ofTheFrame: round(share, 2), layers }, pauses, ended: why ?? "still running", parts,
		};
		remember();
		chart(parts);
	};
	const paint = () => {
		if (part.asked < 60) return;
		$("heat-now").textContent = `${Math.round((100 * part.onTime) / part.asked)}%`;
		$("heat-note").textContent = `of frames on time. ${say((parts.reduce((n, p) => n + p.secs, 0) + part.secs) / 60, 2)} of 20 minutes`;
		$("heat-ms").textContent = `Code ${ms(part.cpu / Math.max(1, part.cpuN))}${part.gpuN ? `, drawing ${ms(part.gpu / part.gpuN)}` : ""}, of 16.7\u00a0ms.`;
	};
	const settle = (k, onTime) => {
		// A frame counts once both halves are in: late when either was.
		if (late.has(k)) {
			part.onTime += late.has(-k - 1) && onTime ? 1 : 0;
			late.delete(k);
			late.delete(-k - 1);
		} else {
			late.add(k);
			if (onTime) late.add(-k - 1);
		}
	};
	w.onmessage = ({ data }) => {
		if (data.fail) return heat?.stop(data.message);
		if (data.tick !== undefined) {
			part.asked++;
			if (!gpu || busy > 1) return settle(data.tick, layers === 0);
			const t = clock();
			busy++;
			gpu.r.frame();
			gpu.device.queue.onSubmittedWorkDone().then(() => {
				const now = clock();
				part.gpu += now - t;
				part.gpuN++;
				settle(data.tick, now <= data.end + 1);
			}, () => settle(data.tick, false)).finally(() => busy--);
		} else if (data.frame !== undefined) {
			part.cpu += data.ms;
			part.cpuN++;
			part.asked += data.skipped;
			settle(data.frame, data.onTime);
		}
	};
	const second = setInterval(() => {
		const now = performance.now(), gap = (now - last) / 1000;
		last = now;
		if (gap > 3) return void pauses++; // asleep: that time does not count
		if (document.hidden) return;
		part.secs += gap;
		paint();
		if (part.secs >= PART) close();
		if (parts.length >= PARTS) heat.stop("finished");
	}, 1000);
	const seen = async () => {
		if (document.hidden) {
			pauses++;
			w.postMessage({ do: "pause" });
			$("heat-note").textContent = "paused while the page is away";
			return;
		}
		last = performance.now();
		late.clear();
		awake = await stayAwake();
		try {
			if (!gpu) await makeGpu();
		} catch (e) {
			return heat?.stop(`drawing did not come back: ${e.message}`);
		}
		w.postMessage({ do: "heat", laps });
	};
	document.addEventListener("visibilitychange", seen);
	heat = {
		stop(why) {
			clearInterval(second);
			document.removeEventListener("visibilitychange", seen);
			w.terminate();
			const g = gpu;
			gpu = null;
			g?.device.destroy();
			awake?.release().catch(() => {});
			if (part.secs >= 5) close();
			record(why);
			heat = null;
			$("start").disabled = $("memory-go").disabled = false;
			$("heat-go").textContent = "Run the heat test again";
			if (parts.length > 0) {
				const [a, b] = [parts[0], parts.at(-1)];
				$("heat-now").textContent = `${b.onTime}%`;
				const drop = a.onTime - b.onTime;
				$("heat-note").textContent = `on time at the end, ${a.onTime}% at the start. ${drop >= 2 ? "It slowed down as it ran." : result.heat.minutes < 10 ? "No slowdown yet, but the test was short." : "It kept its speed."}`;
			}
			changed();
			finish();
		},
	};
	w.postMessage({ do: "heat", laps });
}

// Frames on time, a bar for each 30 seconds of the 20 minutes.
function chart(parts) {
	const svg = $("chart"), w = svg.clientWidth || 320, h = 190, left = 44, foot = 26, top = 10;
	const y = (v) => top + (h - top - foot) * (1 - v / 100);
	const step = (w - left) / PARTS;
	let s = "";
	for (const v of [0, 50, 100]) s += `<line x1="${left}" x2="${w}" y1="${y(v)}" y2="${y(v)}" stroke="#ffffff33"/><text x="${left - 8}" y="${y(v) + 5}" text-anchor="end">${v}%</text>`;
	parts.forEach((p, k) => (s += `<rect x="${left + k * step + 1}" y="${y(p.onTime)}" width="${Math.max(1, step - 2)}" height="${Math.max(1, y(0) - y(p.onTime))}" fill="${p.onTime >= 99 ? "#f4f1e8" : "#ff6a33"}"/>`));
	for (const m of [0, 5, 10, 15, 20]) s += `<text x="${left + m * 2 * step}" y="${h - 6}" text-anchor="${m === 20 ? "end" : m === 0 ? "start" : "middle"}">${m}${m === 20 ? " min" : ""}</text>`;
	svg.innerHTML = s;
}
new ResizeObserver(() => result?.heat && !$("heat-live").hidden && chart(result.heat.parts)).observe($("chart"));

// ---- start ----

$("start").onclick = () => quick().catch((e) => {
	$("now").textContent = `The test stopped: ${e.message}`;
	$("start").disabled = false;
});
$("memory-go").onclick = async () => {
	$("memory-go").disabled = true;
	try {
		await memory([256, 512, 1024, 1280, 1536, 1792, 2048, 2560, 3072, 3584, 4032], (t) => ($("memory-said").textContent = t));
		$("memory-said").textContent = result.memory.refusedMB ? `The limit is between ${size(result.memory.heldMB)} and ${size(result.memory.refusedMB)}.` : `No limit found up to ${size(result.memory.heldMB)}.`;
		changed();
		finish();
	} catch (e) {
		$("memory-said").textContent = e.message;
	}
	$("memory-go").disabled = false;
};
if (window.top !== window) $("pass").textContent = "Know someone with a different phone? Use this page's Share button and send them the link. They press Start, then Copy the result, and paste it back to you.";

show(raster.reference(raster.makeScene(LAYERS)));
{
	const kept = store.get(KEY), trying = store.get(TRYING);
	if (kept?.device && kept.test === "device speed check 1") {
		result = kept;
		if (trying) {
			result.memory = { heldMB: 0, refusedMB: null, ...result.memory, closedAtMB: trying };
			store.set(TRYING, null);
			remember();
		}
		if (result.heat?.ended === "still running") result.heat.ended = "the page closed", remember();
		$("kept").hidden = false;
		$("kept").textContent = trying ? `The browser closed this page while it was trying ${size(trying)} of memory. That is a real answer, and the other readings were kept.` : `Your last result, from ${result.day}.`;
		$("start").textContent = "Test again";
		finish();
		if (trying) $("result").scrollIntoView({ block: "start" });
	}
}
