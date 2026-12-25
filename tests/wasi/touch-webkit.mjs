// The phone's page in WebKitGTK, Safari's engine on Linux (not iOS: no
// Safari bars, notch or audio session), through WebKitWebDriver. It checks
// that the page runs there: touches (events made in the page: the driver
// has no fingers, and this WebKit no Touch constructor) reach the module, the picture is laid out in both
// turns, the menu holds the run, and a disc is copied and listed.
//
//   xvfb-run -a node tests/wasi/touch-webkit.mjs <page dir> <out dir>
//
// <page dir> as for touch.mjs. MINIBROWSER names WebKitGTK's MiniBrowser.
import { spawn } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const [, , pageDir, outDir] = process.argv;
mkdirSync(outDir, { recursive: true });
const BROWSER = process.env.MINIBROWSER ?? "/usr/lib/x86_64-linux-gnu/webkit2gtk-4.1/MiniBrowser";
let failed = 0, checks = 0;
const check = (ok, what, state) => {
	checks++;
	if (!ok) failed++;
	console.log(`${ok ? "ok  " : "FAIL"} webkitgtk: ${what}${ok ? "" : ` ${JSON.stringify(state)}`}`);
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const PORT = 8791, DRIVER = 8792;
const server = spawn("python3", [fileURLToPath(new URL("serve.py", import.meta.url)), resolve(pageDir), resolve(outDir, "webkit.json"), "--play", "host.wasm", "--port", String(PORT)], { stdio: ["ignore", "pipe", "ignore"] });
// WebKitGTK gives SharedArrayBuffer only when told to (docs/testing.md).
const driver = spawn("WebKitWebDriver", [`--port=${DRIVER}`], { stdio: "ignore", env: { ...process.env, JSC_useSharedArrayBuffer: "1" } });
process.on("exit", () => [server, driver].forEach((p) => p.kill()));
await new Promise((r) => server.stdout.once("data", r));
await sleep(500);

async function call(method, path, body) {
	const r = await fetch(`http://127.0.0.1:${DRIVER}${path}`, { method, body: body && JSON.stringify(body) });
	const { value } = await r.json();
	if (!r.ok) throw new Error(`${path}: ${value?.error}: ${value?.message}`);
	return value;
}
const { sessionId } = await call("POST", "/session", { capabilities: { alwaysMatch: { "webkitgtk:browserOptions": { binary: BROWSER, args: ["--automation"] } } } });
const S = `/session/${sessionId}`;
await call("POST", `${S}/timeouts`, { script: 30000 });
// Runs an async function body in the page; `return` gives the value.
const run = (body, ...args) => call("POST", `${S}/execute/async`, { script: `const done = arguments[arguments.length - 1]; const a = arguments; (async () => { ${body} })().then((v) => done({ v }), (e) => done({ e: String(e?.stack ?? e) }));`, args })
	.then((r) => {
		if (r.e) throw new Error(r.e);
		return r.v;
	});
const until = async (what, body, ms = 20000) => {
	for (const t0 = Date.now(); Date.now() - t0 < ms; await sleep(100)) if (await run(body)) return true;
	throw new Error(`${what}: not within ${ms} ms`);
};
const shot = async (name) => writeFileSync(resolve(outDir, `webkitgtk-${name}.png`), Buffer.from(await call("GET", `${S}/screenshot`), "base64"));
const size = (width, height) => call("POST", `${S}/window/rect`, { width, height });

const FINGERS = `
	const pad = window.testPhone.phone.pad, layer = document.querySelector(".pad");
	const state = () => { const v = new DataView(window.testPhone.control); return { buttons: v.getUint32(76, true), axes: [0, 1, 2, 3, 4, 5].map((k) => v.getInt16(80 + 2 * k, true)) }; };
	const at = (id) => pad.layout.controls.find((c) => c.id === id);
	const hand = async (type, pts) => {
		const e = new Event(type, { bubbles: true, cancelable: true });
		e.targetTouches = pts.map(([identifier, clientX, clientY]) => ({ identifier, clientX, clientY }));
		layer.dispatchEvent(e);
		await new Promise((r) => setTimeout(r, 70));
		return e.defaultPrevented;
	};`;

try {
	await size(900, 480);
	await call("POST", `${S}/url`, { url: `http://127.0.0.1:${PORT}/play.html?phone=1&test=1&wasm=host.wasm&input=0&seconds=60&env=HOST_SECONDS=40` });
	console.log(`     ${await run("return navigator.userAgent")}`);
	await until("the game's first picture", `return window.testPhone?.phone.state === "play"`);
	const s = await run(`${FINGERS}
		const l = at("lstick"), f = at("face"), r2 = at("r2"), out = {};
		out.prevented = await hand("touchstart", [[1, l.x, l.y], [2, f.x, f.y + f.hw * 0.64], [3, r2.x, r2.y]]);
		await hand("touchmove", [[1, l.x, l.y - l.hw], [2, f.x, f.y + f.hw * 0.64], [3, r2.x, r2.y]]);
		out.three = state();
		await hand("touchmove", [[1, l.x, l.y - l.hw], [2, f.x + f.hw * 0.64, f.y]]);
		out.slid = state();
		await hand("touchend", []);
		out.rest = state();
		return out;`);
	check(s.prevented && s.three.buttons === 1 && s.three.axes[1] === -32767 && s.three.axes[5] === 32767, "three fingers: stick up, X and R2 together", s);
	check(s.slid.buttons === 2 && s.slid.axes[1] === -32767 && s.slid.axes[5] === 0, "a slide from X to C, the stick held", s);
	check(s.rest.buttons === 0 && s.rest.axes.every((v) => v === 0), "at rest once lifted", s);
	const log = await run(`return document.getElementById("log").textContent`);
	check(/pad added 0 Touch pad/.test(log) && /button 0 down/.test(log) && /axis 1 -32767/.test(log) && /axis 5 32767/.test(log), "the module got them", log.slice(-500));
	await shot("landscape");
	for (const [name, w, h] of [["portrait", 430, 900], ["landscape again", 900, 480]]) {
		await size(w, h);
		await sleep(400);
		const l = await run(`const p = window.testPhone.phone.pad.layout, c = document.getElementById("screen").getBoundingClientRect(); return { portrait: p.portrait, h: innerHeight, w: innerWidth, c: [c.x, c.y, c.width, c.height], bad: p.controls.filter((k) => k.x - k.hw < 0 || k.x + k.hw > innerWidth || k.y + k.hh > innerHeight).map((k) => k.id), wide: document.documentElement.scrollWidth }`);
		check(l.portrait === l.h > l.w && l.bad.length === 0 && l.wide <= l.w && (l.portrait ? l.c[3] < l.h / 2 : l.c[3] === l.h), `${name}: laid out for ${l.w} x ${l.h}`, l);
		if (l.portrait) await shot("portrait");
	}
	const held = await run(`const n = async () => (await window.testState()).frames, nap = (ms) => new Promise((r) => setTimeout(r, ms));
		document.getElementById("ph-menu-open").click();
		await nap(200); const a = await n(); await nap(300); const b = await n();
		document.getElementById("ph-resume").click();
		await nap(400); return [a, b, await n()];`);
	check(held[0] === held[1] && held[2] > held[1], "the menu holds the run, Resume goes on", held);
	await run(`document.getElementById("ph-menu-open").click()`);
	await sleep(300);
	await shot("menu");
	const errors = await run(`return (await window.testState()).errors`);
	check(errors.length === 0, "no page errors", errors);

	// The start screen: a made-up disc is copied and listed.
	await size(430, 900);
	await call("POST", `${S}/url`, { url: `http://127.0.0.1:${PORT}/play.html?phone=1` });
	await until("the launcher's library", `return !!document.querySelector("#phone.face") && [...document.querySelectorAll("#ph-list button")].some((b) => b.textContent === "Insert a disc")`);
	const seen = await run(`const c = document.getElementById("ph-launcher"), d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data; return [c.width, c.height, new Set(new Uint32Array(d.buffer)).size]`);
	check(seen[2] > 500, "the launcher draws the page's library", seen);
	await call("POST", `${S}/url`, { url: `http://127.0.0.1:${PORT}/play.html?phone=1&launcher=0` });
	await until("the start screen", `return document.getElementById("ph-built").textContent.includes("Built")`);
	await sleep(500);
	await shot("start");
	const copied = await run(`const w = new Worker("disc-worker.js", { type: "module" }), said = [];
		const end = await new Promise((r) => { w.onmessage = ({ data }) => { said.push(data); if (data.stored || data.error) r(data); }; w.onerror = (e) => r({ error: e.message });
			w.postMessage({ name: "a disc.iso", files: [new File([new Uint8Array(20e6)], "a disc.iso")] }); });
		const names = await import("./readers.js").then((r) => r.storedNames()).catch((e) => String(e));
		return { end, names };`);
	if (copied.end.stored) {
		check(copied.names.includes("a disc.iso"), "a disc is copied into the store", copied);
		await call("POST", `${S}/refresh`, {});
		check(await until("the tile", `return document.querySelector(".ph-tile b")?.textContent === "a disc"`), "and has a tile");
	} else {
		// The driver's session is a private one, which stores nothing.
		console.log(`     no store here: ${JSON.stringify(copied)}`);
		const seen = await run(`const { File: F } = window, t = new DataTransfer(); t.items.add(new F([new Uint8Array(3e6)], "a disc.iso"));
			const i = document.getElementById("ph-disc"); i.files = t.files; i.dispatchEvent(new Event("change"));
			await new Promise((r) => setTimeout(r, 300)); const text = document.getElementById("ph-chosen").textContent;
			document.getElementById("ph-play").click();
			await new Promise((r) => setTimeout(r, 4000)); return { text, end: document.getElementById("ph-menu-text").textContent };`);
		check(/private tab/.test(seen.text) && /not a PS1 or PS2/.test(seen.end), "a private tab is told so, and reads the disc from its file", seen);
	}
	await shot("tiles");
	const has = await run(`return { wakeLock: "wakeLock" in navigator, audioSession: "audioSession" in navigator, vibrate: "vibrate" in navigator, orientationLock: typeof screen.orientation?.lock, touch: typeof TouchEvent, dvh: CSS.supports("height", "100dvh"), offscreen: typeof OffscreenCanvas }`);
	console.log(`     has ${JSON.stringify(has)}`);
} catch (e) {
	check(false, e.message, "");
	await shot("failed").catch(() => {});
}
await call("DELETE", S).catch(() => {});
console.log(`${checks - failed} of ${checks} checks pass`);
process.exit(failed ? 1 : 0);
