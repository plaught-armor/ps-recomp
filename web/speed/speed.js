// The speed page: one button runs every measure in turn, each on its own
// line, then says in plain words what they mean, shows exactly what may be
// saved, and saves or copies only on a press. The readings so far are kept
// in this browser's own storage after every step, so a page the phone closed
// (the memory test can cause that) comes back with them.
import { androids, device, features, refresh } from "./device.js";
import { frameWork } from "./code.js";
import * as raster from "./raster.js";
import { best, LAYERS, load, measure, start, summary, tally, WAYS } from "./ways.js";

const $ = (id) => document.getElementById(id);
const FRAME_MS = 1000 / 60;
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
let running = null; // the longer test now under way, "heat" or "ways"
const remember = () => store.set(KEY, result);

// ---- numbers as text ----

const round = (v, digits = 3) => (Number.isFinite(v) ? Number(v.toPrecision(digits)) : null);
const say = (v, digits = 3) => (Number.isFinite(v) ? Number(v.toPrecision(digits)).toLocaleString("en-US") : "?");
const ms = (v) => !Number.isFinite(v) ? "?" : `${v < 10 ? v.toFixed(1) : Math.round(v)}\u00a0ms`;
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
			result.device = { model: d.models.length === 1 ? d.models[0] : null, modelFrom: d.models.length === 1 ? "the browser" : null, guesses: d.models, system: d.system, browser: d.browser, cores: d.cores, screen: d.screen };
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

async function gpuDevice(wanted = []) {
	if (!navigator.gpu) throw new Error("this browser has no WebGPU");
	const adapter = await navigator.gpu.requestAdapter({ powerPreference: "high-performance" });
	if (!adapter) throw new Error("WebGPU found no graphics chip");
	return { adapter, device: await adapter.requestDevice({ requiredFeatures: wanted.filter((f) => adapter.features.has(f)) }) };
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
	for (const id of ["result", "ways", "heat", "save", "more", "others"]) $(id).hidden = true;
	result = { test: "device speed check 1", version: 2, day: today(), problems: {} };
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
	const h = result.heat;
	if (h?.ended) big.push(["When warm", "heat", `${h.lastOnTime}%`, `of frames on time at the end, ${h.firstOnTime}% at the start, after ${say(h.minutes)} minutes${h.load.way ? "" : ". This was the first version of the heat test, which could make a device look slower than it is. Please run it again"}`]);
	$("big").replaceChildren(...big.map(([name, step, value, text]) => {
		const box = document.createElement("div"), dd = document.createElement("dd");
		dd.append(Object.assign(document.createElement("b"), { textContent: value || "No reading" }), Object.assign(document.createElement("span"), { textContent: value ? text : sentence(result.problems?.[step] ?? "not measured") }));
		box.append(Object.assign(document.createElement("dt"), { textContent: name }), dd);
		return box;
	}));
	const f = code?.frame;
	$("honest").textContent = `${f ? `The made-up frame is ours: ${say(f.instructions / 1e6)} million PS2 steps, ${f.vertices.toLocaleString("en-US")} points and ${LAYERS} full screens of drawing. ` : ""}We have not measured what real games ask for in the same units, so this page cannot name games that would run.`;
	for (const id of ["result", "save", "more"]) $(id).hidden = false;
	$("heat").hidden = $("ways").hidden = cpu === null || !right;
	waysShown(result.ways?.runs);
	waysSaid();
	models();
	exact();
	saved();
}

// ---- save and copy ----

function models() {
	const d = result?.device;
	// Results from before modelFrom was kept: one guess was the browser's word.
	if (d && d.modelFrom === undefined) d.modelFrom = d.model ? (d.guesses[0] === d.model ? "the browser" : "chosen by hand") : null;
	if (d && d.modelFrom !== "the browser" && d.guesses.length === 0) d.guesses = androids(d, result.drawing?.chip ?? "");
	const g = d?.guesses ?? [], now = d?.model;
	const names = [...new Set([...g, "iPhone", "iPad", "Android phone", "Android tablet", "Steam Deck", "Windows PC", "Mac", "Linux PC", "Chromebook", "Another device"])];
	if (now && !names.includes(now)) names.unshift(now);
	const told = now && d.modelFrom === "the browser";
	$("model").replaceChildren(...(told ? [] : [new Option("Choose, if you know", "")]), ...names.map((n) => new Option(n, n)));
	$("model").value = now ?? "";
	$("model-said").textContent = !d || told ? "" : `The browser does not say which model this is.${g.length > 0 ? ` By its screen${/Android/.test(d.system) ? " and chip" : ""} it looks like ${g.length > 1 ? "one of these: " : ""}${g.join(", ")}.` : ""}`;
}
$("model").onchange = () => {
	result.device.model = $("model").value || null;
	result.device.modelFrom = result.device.model ? "chosen by hand" : null;
	models();
	remember();
	exact();
	changed();
};
const exact = () => ($("exact").textContent = JSON.stringify(result, null, 2));

let db = null, savedAs = null;
// Why there is no Save button, said in its place.
let unsaved = "Checking whether this page can keep results. That can take a minute.";
function saved() {
	$("keep").hidden = db === null;
	$("copy").className = db === null ? "go" : "line";
	$("unsaved").hidden = db !== null;
	$("unsaved").textContent = unsaved;
}
const unfinished = () => (running === "heat" ? "The heat test is still running, so its part is not final." : running === "ways" ? "The best way test is still running and is not in it yet." : "");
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
		$("said").textContent = running ? `Saved so far. ${unfinished()} Save again when it ends.` : "Saved. Thank you.";
		$("keep").textContent = "Saved";
	} catch {
		$("said").textContent = "It could not be saved from here. Copy the result and send it instead.";
		$("keep").disabled = false;
	}
};
$("copy").onclick = async () => {
	const c = result.code, head = `Device speed check, ${result.device?.model ?? "device not named"}, ${result.device?.browser ?? ""}: code ${c?.frameMs ? ms(c.frameMs) : "?"}, drawing ${result.drawing?.frameMs ? ms(result.drawing.frameMs) : "?"} a frame${running ? `. NOT FINISHED: ${unfinished()}` : ""}`;
	try {
		await navigator.clipboard.writeText(`${head}\n${JSON.stringify(result)}`);
		$("said").textContent = running ? `Copied so far. ${unfinished()} Copy again when it ends.` : "Copied. Paste it into a message.";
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
	const no = (why) => ((unsaved = `There is no Save button because ${why} Copy the result and send it instead.`), saved());
	const use = globalThis.claude?.use;
	if (!use) return no("this copy of the page has nowhere to keep results.");
	let store_, user;
	try {
		[store_, user] = await Promise.all([globalThis.claude.use("db"), globalThis.claude.use("user").catch(() => null)]);
	} catch (e) {
		return no(`asking claude.ai for a place to keep results failed (${String(e?.message ?? e).slice(0, 100)}).`);
	}
	if (!store_) return no("claude.ai gave this page no place to keep results. Either you are not signed in to Claude here, or the page was published without one.");
	if ((await user?.can?.("data.write").catch(() => undefined)) === false) no("you may look at this page's saved results but not add to them. Its owner can change that.");
	else (db = store_), saved();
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

// ---- the longer tests ----

const lock = (on, but) => {
	for (const id of ["start", "ways-go", "heat-go", "memory-go"]) if (id !== but) $(id).disabled = on;
};
const back = () => new Promise((r) => {
	const see = () => document.hidden || (document.removeEventListener("visibilitychange", see), r());
	document.addEventListener("visibilitychange", see);
	see();
});

// What a way runs on: the code's Workers, warmed until they are compiled in
// full, and the drawing with the chip's own clock where there is one.
async function makeRig(threads) {
	const { share, laps, layers } = load(result.code.frameMs, result.drawing?.exact ? result.drawing.frameMs : null);
	const rig = { share, laps, layers, workers: [], r: null, device: null };
	rig.draws = async () => {
		if (layers === 0 || rig.r) return;
		const { device } = await gpuDevice(["timestamp-query"]);
		rig.r = await raster.create(device, raster.makeScene(layers));
		rig.device = device;
		device.lost.then(() => rig.device === device && (rig.r = rig.device = null));
	};
	rig.end = () => {
		const { device } = rig;
		rig.r = rig.device = null;
		device?.destroy();
		for (const w of rig.workers) w.terminate();
	};
	const add = async () => {
		const w = await worker("code-worker.js");
		rig.workers.push(w);
		await ask(w, { do: "load", url: new URL("speed.wasm", import.meta.url).href }, did("load"));
		await ask(w, { do: "time", id: "frame", ms: 1500 }, did("time"));
	};
	try {
		await add();
		if (threads > 1) await add().catch((e) => ((rig.noSecond = e.message), rig.workers.splice(1).forEach((w) => w.terminate())));
		await rig.draws().catch((e) => (rig.noDraws = e.message));
		rig.waits = (await ask(rig.workers[0], { do: "ways" }, did("ways"))).wait;
	} catch (e) {
		rig.end();
		throw e;
	}
	return rig;
}

// ---- the best way to run ----

async function findWay() {
	running = "ways";
	lock(true);
	$("ways-go").textContent = "Testing";
	$("ways-said").textContent = "Getting ready";
	const awake = await stayAwake();
	let rig = null;
	try {
		rig = await makeRig(2);
		const skipped = {};
		const can = WAYS.filter((way) => {
			const why = way.code === "wait" && !rig.waits ? "this browser gives the page no memory to share, which it needs"
				: way.split && rig.workers.length < 2 ? `a second thread did not start: ${rig.noSecond}`
				: way.depth && !rig.r ? (rig.noDraws ?? (result.drawing?.frameMs ? "drawing is too slow here to repeat" : "drawing did not work here"))
				: null;
			if (why) skipped[way.id] = why;
			return !why;
		});
		const order = can.map((way) => [Math.random(), way]).sort((a, b) => a[0] - b[0]).map(([, way]) => way);
		const runs = {};
		let again = null;
		waysShown(runs, skipped);
		for (let k = 0; k <= order.length; ) {
			const way = order[k % order.length];
			$("ways-said").textContent = `${k + 1} of ${order.length + 1}: ${way.name}${k === order.length ? ", once more" : ""}`;
			await back();
			let left = false;
			const leave = () => (left ||= document.hidden);
			document.addEventListener("visibilitychange", leave);
			const s = await measure(rig, way);
			document.removeEventListener("visibilitychange", leave);
			if (left) continue; // the page went away: that run again
			if (way.depth && !rig.r) throw new Error("the graphics chip stopped answering");
			if (k === order.length) again = { way: way.id, ...s };
			else runs[way.id] = s;
			waysShown(runs, skipped);
			k++;
			await rest(250);
		}
		result.ways = { load: { ofTheFrame: round(rig.share, 2), layers: rig.layers }, order: order.map((w) => w.id), runs, again, skipped, best: best(runs) };
		delete result.problems.ways;
	} catch (e) {
		result.problems.ways = String(e?.message ?? e).slice(0, 200);
	}
	rig?.end();
	awake?.release().catch(() => {});
	running = null;
	lock(false);
	$("ways-go").textContent = "Test the ways again";
	remember();
	changed();
	finish();
}
$("ways-go").onclick = () => findWay();

// A row a way: its usual time, its slowest 5%, and the frames that kept up.
function waysShown(runs = {}, skipped = result.ways?.skipped ?? {}) {
	const b = running === "ways" ? null : result.ways?.best;
	const isBest = (w) => b && ((w.depth && !w.code && runs.draw1 && runs.draw2 && w.depth === b.depth) || w.id === b.code);
	const top = Math.max(FRAME_MS * 1.25, ...Object.values(runs).map((s) => Math.max(s.codeSlowMs ?? 0, s.drawSlowMs ?? 0)));
	$("ways-list").replaceChildren(...WAYS.filter((w) => runs[w.id] || skipped[w.id]).map((w) => {
		const li = document.createElement("li"), s = runs[w.id];
		li.append(Object.assign(document.createElement("b"), { textContent: w.name }));
		const note = (t) => li.append(Object.assign(document.createElement("span"), { textContent: t }));
		if (!s) return note(`Left out: ${skipped[w.id]}.`), li;
		if (isBest(w)) li.className = "best";
		for (const [what, usual, slow] of [["Code", s.codeMs, s.codeSlowMs], ["Drawing", s.drawMs, s.drawSlowMs]]) {
			if (usual === undefined) continue;
			const t = document.createElement("div");
			t.className = "track";
			t.style.setProperty("--limit", `${(FRAME_MS / top) * 100}%`);
			for (const v of [slow, usual]) t.append(Object.assign(document.createElement("i"), { style: `width:${((v ?? 0) / top) * 100}%` }));
			li.append(t);
			note(usual === null ? `${what}: no frame finished` : `${what} ${ms(usual)}, slowest frames ${ms(slow)}${what === "Drawing" && s.gpuMs ? `. The graphics chip itself worked ${ms(s.gpuMs)}` : ""}`);
		}
		note(w.code === "flat" ? `${s.onTime}% of frames done within 16.7\u00a0ms` : `${s.onTime}% of frames kept up`);
		return li;
	}));
}

function waysSaid() {
	const w = result.ways;
	if (!w) return void ($("ways-said").textContent = result.problems.ways ? `The test stopped: ${result.problems.ways}` : "");
	const { runs } = w, way = (id) => WAYS.find((x) => x.id === id).name.replace(/^Code( on|, )?/, (m) => (m === "Code on" ? "on" : "")).trim();
	const said = [`Best for the code: ${way(w.best.code)}.`];
	const quick = runs[w.best.code], times = runs.sleep?.codeMs / quick?.codeMs;
	if (w.best.code !== "sleep" && times >= 1.25) said.push(`Sleeping by timer between frames made the same work take ${say(times, 2)} times as long: ${ms(runs.sleep.codeMs)} against ${ms(quick.codeMs)}.`);
	else if (times < 1.25 && times > 0.8) said.push("Sleeping between frames cost little here.");
	if (quick?.onTime < 95) said.push(`Even so, only ${quick.onTime}% of frames kept up.`);
	if (runs.both) said.push(`With code and drawing together, ${runs.both.onTime}% of frames kept up.`);
	const first = runs[w.again?.way], key = first?.codeMs ? "codeMs" : "drawMs";
	const drift = w.again?.[key] / first?.[key];
	if (drift > 1.2 || drift < 1 / 1.2) said.push(`The first way took ${ms(first[key])} at the start and ${ms(w.again[key])} at the end, so take small differences lightly.`);
	if (w.load.ofTheFrame < 1 || (w.load.layers > 0 && w.load.layers < LAYERS)) said.push("The made\u2011up frame was cut down to what this device can do, so these times are not those above.");
	$("ways-said").textContent = said.join(" ");
}

// ---- heat ----

const PART = 30; // seconds a bar
const PARTS = 40;
let heat = null;

$("heat-go").onclick = () => (heat ? heat.stop("stopped by hand") : warm().catch((e) => {
	$("heat-note").textContent = $("heat-ms").textContent = "";
	$("heat-text").textContent = `The heat test stopped: ${e.message}`;
	heat = running = null;
	lock(false);
	$("heat-go").textContent = "Start the heat test";
}));

// Only an ended test has a first and a last to compare.
function heatEnds(h, why) {
	delete h.status;
	Object.assign(h, { ended: why, firstOnTime: h.parts[0].onTime, lastOnTime: h.parts.at(-1).onTime });
}

async function warm() {
	if (!result.ways) {
		$("ways").scrollIntoView({ block: "start" });
		await findWay();
		if (!result.ways) throw new Error(`the best way to run could not be found: ${result.problems.ways}`);
		$("heat").scrollIntoView({ block: "start" });
	}
	running = "heat";
	lock(true);
	let awake = await stayAwake();
	const way = { ...WAYS.find((w) => w.id === result.ways.best.code), depth: result.ways.best.depth };
	const rig = await makeRig(way.split ? 2 : 1);
	if (way.split && rig.workers.length < 2) {
		rig.end();
		throw new Error(`a second thread did not start: ${rig.noSecond}`);
	}

	const parts = [];
	let part = tally(), secs = 0, last = performance.now(), pauses = 0, run = null;
	const minutes = () => (parts.reduce((n, p) => n + p.secs, 0) + secs) / 60;
	delete result.heat;
	exact();
	$("heat-live").hidden = false;
	$("heat-go").disabled = false;
	$("heat-go").textContent = "Stop the heat test";
	$("heat-now").textContent = "...";
	$("heat-note").textContent = "starting";
	chart(parts);
	const close = () => {
		const { codeOnTime, drawOnTime, onTime, ...times } = summary(part);
		if (part.code.length + part.codeDropped > 0) parts.push({ onTime, ...times, secs: Math.round(secs) });
		part = tally();
		secs = 0;
		if (parts.length === 0) return;
		result.heat = {
			status: "still running, not a final result", minutes: round(minutes()),
			load: { ofTheFrame: round(rig.share, 2), layers: rig.r ? rig.layers : 0, way: way.id, drawsUnderWay: way.depth }, pauses, parts,
		};
		remember();
		exact();
		changed();
		chart(parts);
	};
	const paint = () => {
		if (part.code.length + part.codeDropped < 60) return;
		const s = summary(part);
		$("heat-now").textContent = `${Math.round(s.onTime)}%`;
		$("heat-note").textContent = `of frames kept up. Still running, ${say(minutes(), 2)} of 20 minutes`;
		$("heat-ms").textContent = `Code ${s.codeMs === null ? "did not finish a frame" : ms(s.codeMs)}${s.drawMs ? `, drawing ${ms(s.drawMs)}${s.gpuMs ? ` with ${ms(s.gpuMs)} of work in the graphics chip` : ""}` : ""}. Each has 16.7\u00a0ms.`;
	};
	const go = () => {
		last = performance.now();
		run = start(rig, way, 0, () => part);
		run.done.catch((e) => heat?.stop(e.message));
	};
	const second = setInterval(() => {
		const now = performance.now(), gap = (now - last) / 1000;
		last = now;
		if (document.hidden || !run) return;
		if (gap > 3) return void pauses++; // asleep: that time does not count
		if (rig.layers > 0 && !rig.r && !rig.noDraws) {
			run.stop(); // the graphics chip was taken away: ask for it again
			run = null;
			return void seen();
		}
		secs += gap;
		paint();
		if (secs >= PART) close();
		if (parts.length >= PARTS) heat.stop("finished");
	}, 1000);
	const seen = async () => {
		if (document.hidden) {
			pauses++;
			run?.stop();
			run = null;
			$("heat-note").textContent = "paused while the page is away";
			return;
		}
		awake = await stayAwake();
		try {
			if (!rig.noDraws) await rig.draws();
		} catch (e) {
			return heat?.stop(`drawing did not come back: ${e.message}`);
		}
		if (heat && !run && !document.hidden) go();
	};
	document.addEventListener("visibilitychange", seen);
	heat = {
		stop(why) {
			heat = running = null;
			clearInterval(second);
			document.removeEventListener("visibilitychange", seen);
			run?.stop();
			rig.end();
			awake?.release().catch(() => {});
			if (secs >= 5) close();
			lock(false);
			$("heat-go").textContent = "Run the heat test again";
			$("heat-now").textContent = "";
			$("heat-note").textContent = "Stopped too early for a result.";
			$("heat-ms").textContent = "";
			if (parts.length > 0) {
				heatEnds(result.heat, why);
				remember();
				const [a, b] = [parts[0], parts.at(-1)];
				const slower = a.onTime - b.onTime >= 2 || b.codeMs > a.codeMs * 1.15 || b.gpuMs > a.gpuMs * 1.15;
				$("heat-now").textContent = `${b.onTime}%`;
				$("heat-note").textContent = `kept up at the end, ${a.onTime}% at the start. ${slower ? "It slowed down as it ran." : result.heat.minutes < 10 ? "No slowdown yet, but the test was short." : "It kept its speed."}`;
				$("heat-ms").textContent = `Code ${ms(a.codeMs)} at the start, ${ms(b.codeMs)} at the end.${a.drawMs && b.drawMs ? ` Drawing ${ms(a.drawMs)}, then ${ms(b.drawMs)}.` : ""}`;
			} else delete result.heat;
			changed();
			finish();
		},
	};
	if (!document.hidden) go();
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
new ResizeObserver(() => result?.heat && !$("heat-live").hidden && chart(result.heat.parts ?? [])).observe($("chart"));

// ---- start ----

$("start").onclick = () => quick().catch((e) => {
	$("now").textContent = `The test stopped: ${e.message}`;
	$("start").disabled = false;
});
$("memory-go").onclick = async () => {
	lock(true);
	try {
		await memory([256, 512, 1024, 1280, 1536, 1792, 2048, 2560, 3072, 3584, 4032], (t) => ($("memory-said").textContent = t));
		$("memory-said").textContent = result.memory.refusedMB ? `The limit is between ${size(result.memory.heldMB)} and ${size(result.memory.refusedMB)}.` : `No limit found up to ${size(result.memory.heldMB)}.`;
		changed();
		finish();
	} catch (e) {
		$("memory-said").textContent = e.message;
	}
	lock(false);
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
		if (result.heat && (!result.heat.ended || result.heat.ended === "still running")) heatEnds(result.heat, "the page closed"), remember();
		$("kept").hidden = false;
		$("kept").textContent = trying ? `The browser closed this page while it was trying ${size(trying)} of memory. That is a real answer, and the other readings were kept.` : `Your last result, from ${result.day}.`;
		$("start").textContent = "Test again";
		finish();
		if (trying) $("result").scrollIntoView({ block: "start" });
	}
}
