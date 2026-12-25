// The parts of the play page's touch pad on a PS1 disc (web/pad.js setHas):
// both sticks while the game has the DualShock in analog mode, else the left
// one, which walks as the d-pad does, and ANALOG while the game leaves the mode
// to the player, by the app's own rule
// (psx/host/touch.odin pad_mode_follow).
//
//   node tests/wasi/sticks.mjs <page dir> <out dir> <locked> <free> <PS2 disc>
//
// <page dir> is web/build.sh's out dir. <locked> is a PS1 disc that sets
// analog mode and holds it (command 0x44, 1 and 3), <free> one that leaves the
// pad as it is; each a .cue, its .bin beside it. PLAYWRIGHT=<its directory>.
import { existsSync, mkdirSync, readFileSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { extname, join, normalize } from "node:path";
import { argv, env, exit } from "node:process";

const { chromium } = createRequire(import.meta.url)(env.PLAYWRIGHT ?? "playwright");
const [pageDir, out, locked, free, ps2] = argv.slice(2);
if (!ps2) {
	console.error("usage: sticks.mjs <page dir> <out dir> <locked .cue> <free .cue> <PS2 disc>");
	exit(2);
}
mkdirSync(out, { recursive: true });
let failed = 0, checks = 0;
const check = (ok, what, state) => {
	checks++;
	if (!ok) failed++;
	console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok ? "" : ` ${JSON.stringify(state)}`}`);
};
const TYPES = { ".html": "text/html", ".js": "text/javascript", ".wasm": "application/wasm", ".css": "text/css" };
const server = createServer((req, res) => {
	let body;
	try {
		body = readFileSync(join(pageDir, normalize(new URL(req.url, "http://x").pathname)));
	} catch {
		return res.writeHead(404).end();
	}
	res.writeHead(200, { "Content-Type": TYPES[extname(req.url.split("?")[0])] ?? "application/octet-stream", "Cache-Control": "no-store", "Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Embedder-Policy": "require-corp" }).end(body);
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const browser = await chromium.launch();
const spy = () => {
	const post = Worker.prototype.postMessage;
	Worker.prototype.postMessage = function (m, ...rest) {
		if (m?.control && m.keepState) window.control = m.control;
		return post.call(this, m, ...rest);
	};
};
// What the pad shows: a control's middle by its id; lit, ANALOG's lamp.
const shown = (page) => page.evaluate(() => Object.fromEntries([...document.querySelectorAll(".pad .ctl")].filter((e) => e.getClientRects().length > 0).map((e) => {
	const r = e.getBoundingClientRect();
	return [e.dataset.id, { x: r.x + r.width / 2, y: r.y + r.height / 2, r: r.width / 2, lit: e.classList.contains("lit") }];
})));
const axes = (page) => page.evaluate(() => Array.from({ length: 4 }, (_, k) => new DataView(window.control).getInt16(64 + 16 + 2 * k, true)));
const has = (s, both, analog) => ["rstick", "l3", "r3"].every((id) => id in s === both) && "analog" in s === analog && (!analog || s.analog.lit === both) && ["lstick", "dpad", "face", "l1", "r2", "select", "start"].every((id) => id in s);
// Whether every part of a is where b has it.
const same = (a, b) => Object.keys(a).every((id) => ["x", "y", "r"].every((k) => Math.abs(a[id][k] - b[id]?.[k]) < 0.01));
// The pad once it is so, or as it is after a while.
async function until(page, both, analog, ms = 8000) {
	for (const end = Date.now() + ms; ; await page.waitForTimeout(50)) {
		const s = await shown(page);
		if (has(s, both, analog) || Date.now() > end) return s;
	}
}
const SHAPES = [["upright", 393, 780], ["sideways", 780, 360]];
// The player has the d-pad elsewhere, and smaller.
const MOVED = { x: 0.25, y: 0.62, s: 0.9 };

for (const [face, query] of [["the launcher's pad", ""], ["the page's own", "&launcher=0"]]) for (const [kind, disc] of [["free", free], ["locked", locked], ["ps2", ps2]]) {
	const say = (what) => `${face}, ${kind}: ${what}`;
	const context = await browser.newContext({ viewport: { width: 393, height: 780 }, deviceScaleFactor: 2, isMobile: true, hasTouch: true });
	await context.route(/github/, (r) => r.abort());
	await context.addInitScript(spy);
	await context.addInitScript((m) => localStorage.setItem("ps-recomp-pad", JSON.stringify({ layout: { landscape: { dpad: m }, portrait: { dpad: m } } })), MOVED);
	const page = await context.newPage();
	page.on("pageerror", (e) => check(false, say(`a page's error: ${e.message}`)));
	await page.goto(`http://127.0.0.1:${server.address().port}/play.html?phone=1${query}`);
	await page.waitForFunction(() => window.crossOriginIsolated && document.getElementById("ph-built").textContent.includes("Built"));
	const bin = disc.replace(/\.cue$/, ".bin");
	await page.setInputFiles("#ph-disc", bin !== disc && existsSync(bin) ? [disc, bin] : [disc]);
	await page.waitForFunction(() => !document.getElementById("ph-chosen").hidden);
	await page.evaluate(() => document.getElementById("ph-play").click());
	await page.waitForSelector("#ph-stage:not([hidden])", { timeout: 180000 });
	const cdp = await context.newCDPSession(page);
	const send = (type, touchPoints) => cdp.send("Input.dispatchTouchEvent", { type, touchPoints });
	const touch = (type, ...at) => send(type, at.map(([x, y], id) => ({ id, x, y })));
	const tap = async (c) => {
		await touch("touchStart", [c.x, c.y]);
		await page.waitForTimeout(60);
		await touch("touchEnd");
	};
	// A finger lands at c, leans right and is there while f looks.
	const lean = async (c) => {
		await touch("touchStart", [c.x, c.y]);
		await touch("touchMove", [c.x + 50, c.y]);
		await page.waitForTimeout(100);
		const a = await axes(page);
		await touch("touchEnd");
		await page.waitForTimeout(100);
		return a;
	};
	// The game's picture, small and grey, and how far two are apart.
	const look = async () => {
		const png = (await page.screenshot({ clip: { x: 0, y: 0, width: 393, height: 290 } })).toString("base64");
		return page.evaluate(async (png) => {
			const c = new OffscreenCanvas(98, 72).getContext("2d");
			c.drawImage(await createImageBitmap(new Blob([Uint8Array.from(atob(png), (x) => x.charCodeAt(0))])), 0, 0, 98, 72);
			const { data } = c.getImageData(0, 0, 98, 72);
			return Array.from({ length: 98 * 72 }, (_, i) => (data[4 * i] + data[4 * i + 1] + data[4 * i + 2]) / 3);
		}, png);
	};
	const apart = (a, b) => a.reduce((n, v, i) => n + Math.abs(v - b[i]), 0) / a.length;
	// The PS1 game walks with the left stick, in either mode of the pad.
	async function walks(s) {
		await tap(s.start);
		await page.waitForTimeout(2500);
		const a = await look();
		await page.waitForTimeout(1500);
		const b = await look();
		await touch("touchStart", [s.lstick.x, s.lstick.y]);
		await touch("touchMove", [s.lstick.x, s.lstick.y - 50]);
		await page.waitForTimeout(1500);
		await touch("touchEnd");
		await page.waitForTimeout(100);
		const c = await look(), d = [apart(a, b), apart(b, c)].map((v) => +v.toFixed(1));
		await page.screenshot({ path: join(out, `${kind}-walked${query ? "-own" : ""}.png`) });
		check(d[1] > 8 && d[1] > 3 * d[0], say(`the left stick walks, the picture ${d[1]} apart, ${d[0]} standing`), d);
	}
	for (const [shape, width, height] of SHAPES) {
		await page.setViewportSize({ width, height });
		await page.waitForTimeout(300);
		const now = (what) => say(`${shape}, ${what}`);
		const picture = (name) => page.screenshot({ path: join(out, `${kind}-${shape}-${name}${query ? "-own" : ""}.png`) });
		const there = (s) => Math.abs(s.dpad.x - MOVED.x * width) < 1 && Math.abs(s.dpad.y - MOVED.y * height) < 1;
		if (kind !== "free") {
			const s = await until(page, true, false);
			check(has(s, true, false), now("both sticks, and no ANALOG"), Object.keys(s));
			const a = await lean(s.lstick);
			check(a[0] > 20000, now("the left stick leans"), a);
			check(there(s), now("the player's own d-pad is where it was put"), s.dpad);
			await picture("sticks");
			if (kind === "locked" && shape === "upright") await walks(s);
			continue;
		}
		let s = await until(page, false, true);
		check(has(s, false, true), now("the left stick alone, and ANALOG dark"), s);
		check(there(s), now("the player's own d-pad is where it was put"), s.dpad);
		await picture("digital");
		if (shape === "upright") await walks(s);
		const digital = s;
		check((await lean({ x: width * 0.8, y: height - 20 })).every((v) => v === 0), now("a finger where the right stick is not steers nothing"));
		check((await lean(s.lstick))[0] > 20000, now("the left stick leans"));
		// Lifted elsewhere, ANALOG is not pressed.
		await touch("touchStart", [s.analog.x, s.analog.y]);
		await touch("touchMove", [width / 2, 60]);
		await touch("touchEnd");
		await page.waitForTimeout(300);
		check(has(await shown(page), false, true), now("a finger that slides off ANALOG does not press it"));
		await tap(s.analog);
		s = await until(page, true, true, 1500);
		check(has(s, true, true), now("ANALOG pressed: both sticks, and its lamp lit"), s);
		check(same(digital, s), now("no part moved for it"), [digital, s]);
		check((await lean(s.rstick))[2] > 20000, now("the right stick leans"));
		await picture("analog");
		await tap(s.analog);
		const t0 = Date.now();
		s = await until(page, false, true, 3000);
		check(has(s, false, true) && Date.now() - t0 < 700, now("pressed again: the left stick alone, at once"), [Date.now() - t0, s]);
		// A finger holds the left stick while another presses ANALOG, twice.
		const hold = [s.lstick.x + 50, s.lstick.y], held = () => page.evaluate(() => document.querySelector('.pad [data-id="lstick"]').classList.contains("on"));
		await touch("touchStart", [s.lstick.x, s.lstick.y]);
		await touch("touchMove", hold);
		for (const both of [true, false]) {
			await touch("touchStart", hold, [s.analog.x, s.analog.y]);
			await page.waitForTimeout(60);
			await send("touchEnd", [{ id: 1, x: s.analog.x, y: s.analog.y }]); // it names the finger it lifts
			const n = await until(page, both, true, 1500), a = await axes(page);
			check(has(n, both, true) && a[0] > 20000 && (await held()), now(`a finger on the left stick keeps it as ${both ? "the others come" : "they go"}`), [Object.keys(n), a, await held()]);
		}
		await touch("touchEnd");
		await page.waitForTimeout(100);
		check((await axes(page)).every((v) => v === 0) && !(await held()), now("lifted, it is let go"));
	}
	await context.close();
}
await browser.close();
server.close();
console.log(`${checks - failed} of ${checks} checks pass`);
exit(failed ? 1 : 0);
