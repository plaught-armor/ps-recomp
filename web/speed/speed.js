// The speed page: one button plays six recorded scenes on the player's own
// WebGPU GS, in each of the ways it can draw them (WAYS), and says which is
// fastest and how long a PS2 frame takes this device to draw, after checking
// every way's pictures. For tests, the query may hold scenes and ways (names,
// comma between), frames (of each scene) and secs (a paced run).
import { cut, makeRig, SLOT } from "./rig.js";
import { SHADERS } from "./shaders.js";
import { BASE, fetchStream } from "./streams.js";

const $ = (id) => document.getElementById(id);
const q = new URLSearchParams(location.search);
const SECS = +(q.get("secs") ?? 4);
const ROUNDS = 3; // how often each way is timed
const SCENES = [
	["windward", "A walk along the coast, from a small game"],
	["field", "The coast, interlaced"],
	["rtt", "Shadows, heat haze and glow"],
	["fill", "The coast under 16 see-through layers"],
	["ct16", "The coast in 16-bit colour"],
	["heavy", "A crowd in fog, made up to be heavy"],
].filter(([id]) => !q.has("scenes") || q.get("scenes").split(",").includes(id));
// Ways to draw the same picture (web/gs-gpu.js's options): the size of the
// tiles a frame is cut into, whether a tile is walked in rows or in squares of
// 4x4 pixels, and "all colours", which colours what later shapes hide too.
const WAYS = [
	["16 rows", {}],
	["16 squares", { quads: true }],
	["8 rows", { tile: 8 }],
	["8 squares", { tile: 8, quads: true }],
	["16 all colours", { late: false }],
].filter(([id]) => !q.has("ways") || q.get("ways").split(",").includes(id));
// Shares of the work, to learn what the rest costs, in the scenes that differ
// most: each needs shaders of its own.
const APART = ["windward", "fill", "heavy"];
const SHARES = [["shapes only", 3], ["and tiles", 1], ["and what is seen", 2]];
const KEY = "speed-check-4";

const n1 = (v) => (v === null || !Number.isFinite(v) ? "?" : v < 100 ? v.toFixed(1) : String(Math.round(v)));
const ms = (v) => `${n1(v)}\u00a0ms`;

function browser() {
	const ua = navigator.userAgent, m = (re) => ua.match(re)?.[1];
	for (const [name, re] of [["Edge", /Edg(?:A|iOS)?\/(\d+)/], ["Opera", /OPR\/(\d+)/], ["Samsung Internet", /SamsungBrowser\/(\d+)/], ["Chrome on Safari's engine", /CriOS\/(\d+)/], ["Firefox on Safari's engine", /FxiOS\/(\d+)/], ["Firefox", /Firefox\/(\d+)/], ["Chrome", /Chrome\/(\d+)/]]) if (re.test(ua)) return `${name} ${m(re)}`;
	const v = m(/Version\/([\d.]+)/);
	return v ? `${/Linux/.test(ua) ? "WebKit" : "Safari"} ${v}` : "not told";
}

// ---- the test ----

let result = null, rig = null, busy = false;
const loaded = new Map();
async function load(id) {
	if (!loaded.has(id)) loaded.set(id, await fetchStream(new URL(`${id}.bin`, import.meta.url), id === BASE ? null : (await load(BASE)).before));
	return loaded.get(id);
}
const note = (t) => ($("note").textContent = t);
const progress = (v) => {
	$("bar").firstElementChild.style.width = `${v * 100}%`;
	$("bar").setAttribute("aria-valuenow", Math.round(v * 100));
};
const rest = (s) => new Promise((r) => setTimeout(r, s * 1000));
const lock = (on) => ($("start").disabled = $("heat-go").disabled = busy = on);
const awake = async () => navigator.wakeLock?.request("screen").catch(() => null) ?? null;

async function paced(scene, way) {
	const run = rig.pace(scene, way);
	await rest(1);
	run.taken(); // the chip finds its pace first
	await rest(SECS);
	try {
		return run.taken();
	} finally {
		await run.stop();
	}
}

const middle = (list) => [...list].sort((a, b) => a - b)[list.length >> 1];

async function measure(id, step) {
	const all = await load(id);
	const scene = cut(all, Math.min(+(q.get("frames") ?? 1000), all.frames.length));
	const r = { id, prims: Math.round(all.prims), wrong: [], ways: [], parts: [] };
	step("making its shaders and checking the pictures");
	for (const [name, way] of WAYS) {
		const seconds = await rig.warm(scene, way);
		const once = await rig.once(scene, way);
		if (once.wrong) r.wrong.push({ how: name, what: once.wrong, ...(await rig.diagnose(scene, way).catch((e) => ({ error: e.message }))) });
		r.ways.push({ name, seconds, gpu: [once.gpuMs], cpu: [once.cpuMs], method: once.method });
	}
	step("timing");
	// Round by round, so a chip that changes its pace does so for all.
	for (let k = 1; k < ROUNDS; k++) {
		for (const [i, [, way]] of WAYS.entries()) {
			const once = await rig.once(scene, way, false);
			r.ways[i].gpu.push(once.gpuMs);
			r.ways[i].cpu.push(once.cpuMs);
		}
	}
	for (const w of r.ways) [w.gpu, w.cpu] = [middle(w.gpu), middle(w.cpu)];
	const best = r.ways.indexOf([...r.ways].sort((a, b) => a.gpu - b.gpu)[0]);
	r.own = { name: r.ways[best].name, gpuMs: r.ways[best].gpu, cpuMs: r.ways[best].cpu, method: r.ways[best].method };
	for (const [name, part] of APART.includes(id) ? SHARES : []) {
		const way = { ...WAYS[best][1], part };
		await rig.warm(scene, way);
		r.parts.push([name, (await rig.once(scene, way, false)).gpuMs]);
	}
	step("drawing 60 a second");
	await rig.once(scene, WAYS[best][1], false); // memory as the scene leaves it
	r.paced = await paced(scene, WAYS[best][1]);
	if (id !== BASE) loaded.delete(id); // tens of megabytes
	return r;
}

async function test() {
	lock(true);
	for (const id of ["result", "send", "heat"]) $(id).hidden = true;
	$("start").textContent = "Testing";
	$("hero").scrollIntoView({ block: "start" });
	$("bar").hidden = false;
	progress(0);
	result = { browser: browser(), scenes: [] };
	const light = await awake();
	let away = false;
	const see = () => (away ||= document.hidden);
	document.addEventListener("visibilitychange", see);
	try {
		if (!navigator.gpu) result.none = "This browser has no WebGPU.";
		else {
			note("Getting the graphics chip ready");
			rig?.end();
			rig = null;
			// A canvas gives its context once: a new one for each run.
			const fresh = $("picture").cloneNode();
			$("picture").replaceWith(fresh);
			rig = await makeRig(fresh, SHADERS);
			Object.assign(result, { chip: rig.name, software: rig.software, soft: rig.soft, clock: rig.clock });
		}
	} catch (e) {
		result.none = `WebGPU did not start: ${e.message}.`;
	}
	for (const [k, [id, name]] of result.none ? [] : SCENES.entries()) {
		let part = 0;
		const step = (what) => {
			note(`${k + 1} of ${SCENES.length}: ${name}: ${what}`);
			progress((k + part++ / 4) / SCENES.length);
		};
		step("loading");
		try {
			result.scenes.push(await measure(id, step));
		} catch (e) {
			result.scenes.push({ id, error: String(e?.message ?? e).slice(0, 200) });
			if (/lost|stopped answering|WebGPU/.test(e?.message)) break;
		}
	}
	document.removeEventListener("visibilitychange", see);
	if (away) result.away = true;
	light?.release().catch(() => {});
	$("bar").hidden = true;
	$("start").textContent = "Test again";
	note("Nothing was sent anywhere.");
	lock(false);
	keep();
	show();
	$("result").scrollIntoView({ block: "start" });
}

// ---- what it says ----

const names = Object.fromEntries(SCENES);
const done = () => result.scenes.filter((s) => !s.error);

// {title, why}: one plain sentence and what it rests on.
function verdict() {
	if (result.none) return { title: "The drawing could not be tested in this browser.", why: `${result.none} On Android and computers, try the newest Chrome. On an iPhone, Safari from iOS 26 has it.` };
	const good = done(), bad = good.filter((s) => s.wrong.length > 0);
	if (bad.length > 0) {
		const w = bad[0].wrong[0];
		return {
			title: `${bad.length} of ${good.length} pictures came out wrong on this graphics chip.`,
			why: `This matters more than any time below, so please copy and send the result. First in "${names[bad[0].id]}"${w.pixels ? `: ${w.pixels.toLocaleString("en-US")} of ${w.of.toLocaleString("en-US")} pixels of frame ${w.frame}` : ""}.`,
		};
	}
	if (good.length === 0) return { title: "No scene could be drawn on this device.", why: `The first reason: ${result.scenes[0]?.error ?? "not known"}` };
	const times = good.map((s) => s.own.gpuMs), on = Math.min(...good.map((s) => s.paced.onTime ?? 0));
	const least = Math.min(...times), most = Math.max(...times);
	const title = `A PS2 frame took this device ${n1(least) === n1(most) ? "" : `${n1(least)} to `}${ms(most)} to draw, and ${ms(SLOT)} is the most it may take.`;
	return {
		title,
		why: `${on >= 99 ? "Every scene ran at 60 frames a second" : `At 60 frames a second, ${on}% of frames were ready in time in the hardest case`}, and ${good.length < SCENES.length ? `${good.length} of ${SCENES.length} scenes were drawn, all of them right` : "every picture was right"}.${result.software ? " This browser drew with the processor and not a graphics chip, so the times say nothing about the device." : ""}${result.away ? " The page was not on screen all the time, so test again to be sure." : ""}`,
	};
}

// Each way's times added up over the scenes, fastest first.
const overall = () => {
	const good = done();
	return good.length === 0 ? [] : good[0].ways.map((w, i) => [w.name, good.reduce((n, s) => n + s.ways[i].gpu, 0)]).sort((a, b) => a[1] - b[1]);
};

const wrongs = (s) => s.wrong.map((w) => `WRONG ${w.what}, ${w.how}${w.pixels ? `: frame ${w.frame}, ${w.pixels} of ${w.of} pixels, by up to ${w.most} of 255` : w.error ? `: ${w.error}` : ""}`);

function text() {
	const v = verdict(), lines = ["PS2 drawing check 3", `Browser: ${result.browser}`];
	if (result.chip) lines.push(`Graphics chip: ${result.chip}${result.software ? " (processor, not a chip)" : ""}`);
	lines.push(v.title, v.why);
	if (result.scenes.length > 0) {
		const timed = done()[0]?.own.method;
		lines.push("", `Times are the middle frame's${timed ? `, ${timed === "clock" ? "by the graphics chip's own clock" : "from sending to finished, as this browser hides the chip's clock"}` : ""}.${result.soft ? " Exact arithmetic was done in whole numbers." : ""}`);
	}
	for (const s of result.scenes) {
		lines.push("", `${s.id}${s.prims ? `, ${s.prims} shapes a frame` : ""}`);
		if (s.error) {
			lines.push(`  stopped: ${s.error}`);
			continue;
		}
		lines.push(...wrongs(s).map((w) => `  ${w}`));
		const pace = (p) => `${p.onTime ?? "?"}% of ${p.frames} frames ready in time, chip ${n1(p.gpuMs)} ms (slow ones ${n1(p.slowMs)}), processor ${n1(p.cpuMs)} ms`;
		lines.push(`  chip ms: ${s.ways.map((w) => `${w.name} ${n1(w.gpu)}`).join(", ")}`);
		lines.push(`  processor ${n1(s.own.cpuMs)} ms${s.parts.length > 0 ? `; chip ms of ${s.own.name}: ${s.parts.map(([name, v]) => `${name} ${n1(v)}`).join(", ")}, all ${n1(s.own.gpuMs)}` : ""}`);
		lines.push(`  at 60 a second: ${pace(s.paced)}`);
		lines.push(`  shaders took ${n1(Math.max(...s.ways.map((w) => w.seconds)))} s to make at most`);
	}
	const sum = overall();
	if (sum.length > 1) lines.push("", `All scenes together, chip ms: ${sum.map(([name, v]) => `${name} ${n1(v)}`).join(", ")}`);
	const h = result.heat;
	if (h) lines.push("", `Warm test, ${h.id}${h.running ? " (STILL RUNNING)" : ""}: ${n1((h.parts.length * h.secs) / 60)} minutes`, `  ready in time: ${h.parts.map((p) => `${p.onTime}%`).join(" ")}`, `  chip ms: ${h.parts.map((p) => n1(p.gpuMs)).join(" ")}`);
	return lines.join("\n").replaceAll("\u00a0", " ");
}

function show() {
	const v = verdict();
	$("verdict").textContent = v.title;
	$("why").textContent = v.why;
	const top = Math.max(SLOT, ...done().map((s) => s.own.gpuMs));
	const make = (tag, props, ...kids) => {
		const e = Object.assign(document.createElement(tag), props);
		e.append(...kids);
		return e;
	};
	$("scenes").replaceChildren(...result.scenes.map((s) => {
		const li = make("li", {}, make("b", { textContent: names[s.id] ?? s.id }));
		if (s.error) return li.append(make("span", { className: "bad", textContent: `Stopped: ${s.error}` })), li;
		for (const w of wrongs(s)) li.append(make("span", { className: "bad", textContent: w.replace("WRONG", "Wrong") }));
		const track = make("div", { className: s.own.gpuMs > SLOT ? "track over" : "track" }, make("i", { style: `width:${(s.own.gpuMs / top) * 100}%` }));
		track.style.setProperty("--limit", `${(SLOT / top) * 100}%`);
		li.append(track, make("span", { textContent: `${ms(s.own.gpuMs)} to draw. ${s.paced.onTime ?? "?"}% of frames ready in time at 60 a second` }));
		return li;
	}));
	$("how").textContent = done().length === 0 ? "" : `The line marks ${ms(SLOT)}, a 60th of a second.`;
	$("result").hidden = $("send").hidden = false;
	$("heat").hidden = !rig || done().length === 0;
	$("text").textContent = text();
}

function keep() {
	try {
		localStorage.setItem(KEY, JSON.stringify(result));
	} catch {}
}

$("copy").onclick = async () => {
	try {
		await navigator.clipboard.writeText($("text").textContent);
		$("said").textContent = result.heat?.running ? "Copied so far. The warm test is still running: copy again when it ends." : "Copied. Paste it into a message.";
	} catch {
		const r = document.createRange();
		r.selectNodeContents($("text"));
		getSelection().removeAllRanges();
		getSelection().addRange(r);
		$("said").textContent = "The browser would not copy it. The result is selected: copy it by hand.";
	}
};
$("start").onclick = test;

// ---- warm ----

const PART = +(q.get("part") ?? 30); // seconds
const PARTS = 20;
let heat = null;
$("heat-go").onclick = () => (heat ? heat() : warm());

async function warm() {
	const id = [...done()].sort((a, b) => b.own.gpuMs - a.own.gpuMs)[0].id;
	const h = (result.heat = { id, secs: PART, running: true, parts: [] });
	lock(true);
	$("heat-go").disabled = false;
	$("heat-go").textContent = "Stop the warm test";
	$("heat-said").textContent = "Running";
	$("heat-bars").replaceChildren();
	$("picture").scrollIntoView({ block: "nearest" });
	const light = await awake();
	let run = null, stop = false;
	heat = () => (stop = true);
	try {
		const way = WAYS.find(([name]) => name === overall()[0][0])[1];
		await rig.warm(await load(id), way);
		run = rig.pace(await load(id), way);
		while (h.parts.length < PARTS && !stop) {
			for (let s = 0; s < PART && !stop; s++) await rest(1);
			const p = run.taken();
			if (stop && p.frames < 300) break;
			if (p.frames === 0) continue; // the page was away
			h.parts.push(p);
			const li = document.createElement("li");
			li.style.height = `${p.onTime}%`;
			if (p.onTime < 99) li.className = "low";
			$("heat-bars").append(li);
			$("heat-said").textContent = `Running, ${n1((h.parts.length * PART) / 60)} of 10 minutes: ${p.onTime}% of frames ready in time, ${ms(p.gpuMs)} to draw one`;
			keep();
			$("text").textContent = text();
		}
	} catch (e) {
		h.error = e.message;
	}
	await run?.stop();
	light?.release().catch(() => {});
	heat = null;
	delete h.running;
	const [a, b] = [h.parts[0], h.parts.at(-1)];
	if (!a) delete result.heat;
	$("heat-said").textContent = h.error ? `It stopped: ${h.error}` : !a ? "Stopped too early for a result."
		: `${b.onTime < a.onTime - 2 || (a.gpuMs && b.gpuMs > a.gpuMs * 1.15) ? "It slowed down as it got warm" : h.parts.length * PART < 300 ? "No slowdown, but the test was short" : "It kept its speed"}: ${a.onTime}% of frames ready in time at the start, ${b.onTime}% at the end, and ${ms(a.gpuMs)} then ${ms(b.gpuMs)} to draw one.`;
	$("heat-go").textContent = "Run the warm test again";
	lock(false);
	keep();
	show();
}

// ---- start ----

if (!navigator.gpu) {
	result = { browser: browser(), scenes: [], none: "This browser has no WebGPU." };
	$("start").disabled = true;
	note("This browser has no WebGPU, which the drawing needs.");
	$("picture").hidden = true;
	show();
} else {
	try {
		const old = JSON.parse(localStorage.getItem(KEY));
		if (old?.scenes) {
			result = old;
			if (result.heat) delete result.heat.running;
			$("kept").hidden = false;
			$("kept").textContent = "Your last result.";
			show();
		}
	} catch {}
}
