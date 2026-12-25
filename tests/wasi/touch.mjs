// The phone's page (web/phone.js, web/pad.js) in Chromium with its touch
// emulation: several fingers at once, on four devices, sideways and upright.
// The page runs tests/wasi/host in place of play.wasm, so what the pad does
// is checked in the control buffer and in the events the module prints.
//
//   web/build.sh <page dir>
//   odin build tests/wasi/host -target:wasi_wasm32 -o:speed -out:<page dir>/host.wasm
//   node tests/wasi/touch.mjs <page dir> <out dir> [<disc.iso>]
//
// Needs the playwright package (PLAYWRIGHT=<its directory> when node does
// not find it) and python3 for serve.py's isolation headers. Screenshots
// go to <out dir>. With a disc (a homebrew one), it also goes through the
// start screen as a player does: pick, copy, convert, play, pause, quit,
// Continue. That needs a page dir built from a commit, for the conversion.
import { spawn } from "node:child_process";
import { mkdirSync } from "node:fs";
import { createRequire } from "node:module";
import { basename, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const [, , pageDir, outDir, disc] = process.argv;
if (!outDir) {
	console.error("usage: node tests/wasi/touch.mjs <page dir> <out dir> [<disc.iso>]");
	process.exit(2);
}
const { chromium, devices } = createRequire(import.meta.url)(process.env.PLAYWRIGHT ?? "playwright");
mkdirSync(outDir, { recursive: true });

let failed = 0, checks = 0;
// state: what was seen instead, shown when it fails.
const check = (ok, what, state) => {
	checks++;
	if (!ok) failed++;
	console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok || state === undefined ? "" : ` ${JSON.stringify(state)}`}`);
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const PORT = 8790;
const server = spawn("python3", [fileURLToPath(new URL("serve.py", import.meta.url)), resolve(pageDir), resolve(outDir, "result.json"), "--play", "host.wasm", "--port", String(PORT)], { stdio: ["ignore", "pipe", "ignore"] });
process.on("exit", () => server.kill());
await new Promise((resolve, reject) => {
	server.stdout.once("data", resolve);
	server.once("exit", (code) => reject(new Error(`serve.py exited with ${code}: is port ${PORT} taken?`)));
});
const base = `http://127.0.0.1:${PORT}/play.html`;

const phone = (name, w, h, dpr, ua, safe) => ({ name, safe, options: { viewport: { width: w, height: h }, deviceScaleFactor: dpr, isMobile: true, hasTouch: true, userAgent: ua } });
const IOS = devices["iPhone 15 Pro"].userAgent, IPAD = devices["iPad (gen 7)"].userAgent, ANDROID = devices["Galaxy S9+"].userAgent;
const DEVICES = [
	phone("iphone15pro-landscape", 852, 393, 3, IOS, [0, 59, 21, 59]),
	phone("iphone15pro-portrait", 393, 852, 3, IOS, [59, 0, 34, 0]),
	phone("ipad-landscape", 1080, 810, 2, IPAD, [24, 0, 20, 0]),
	phone("ipad-portrait", 810, 1080, 2, IPAD, [24, 0, 20, 0]),
	phone("android-small-landscape", 640, 360, 2, ANDROID, [0, 0, 0, 0]),
	phone("android-small-portrait", 360, 640, 2, ANDROID, [0, 0, 0, 0]),
];

const browser = await chromium.launch({ args: ["--autoplay-policy=user-gesture-required"] });
const B = { X: 0, C: 1, S: 2, T: 3, SELECT: 4, START: 6, L3: 7, R3: 8, L1: 9, R1: 10, UP: 11, DOWN: 12, LEFT: 13, RIGHT: 14 }; // SDL's
const bits = (...b) => b.reduce((m, x) => m | (1 << x), 0);

// The control buffer's pad slot 0, as web/sdl.js reads it.
const padState = (page) => page.evaluate(() => {
	const v = new DataView(window.testPhone.control), at = 64;
	return { connected: v.getInt32(at, true), buttons: v.getUint32(at + 12, true), axes: Array.from({ length: 6 }, (_, k) => v.getInt16(at + 16 + k * 2, true)) };
});
const places = (page) => page.evaluate(() => Object.fromEntries(window.testPhone.phone.pad.layout.controls.map((c) => [c.id, { x: c.x, y: c.y, r: c.hw }])));

// Fingers: set({1: [x, y], ...}) puts down, moves and lifts to match.
async function hand(context, page) {
	const cdp = await context.newCDPSession(page);
	let now = {};
	return {
		cdp,
		async set(next) {
			const list = (o, keep) => Object.entries(o).filter(([id]) => keep(id)).map(([id, [x, y]]) => ({ id: Number(id), x, y }));
			const send = (type, touchPoints) => cdp.send("Input.dispatchTouchEvent", { type, touchPoints });
			// A touchEnd names the fingers it lifts.
			const gone = list(now, (id) => !(id in next)), all = list(next, () => true);
			if (gone.length) await send("touchEnd", all.length ? gone : []);
			if (all.length) await send(Object.keys(next).some((id) => !(id in now)) ? "touchStart" : "touchMove", all);
			now = next;
			await sleep(70); // over a kept press
		},
	};
}

async function open(d, query) {
	const context = await browser.newContext(d.options);
	const page = await context.newPage();
	const problems = [];
	page.on("pageerror", (e) => problems.push(e.message));
	page.on("console", (m) => m.type() === "error" && problems.push(m.text()));
	await page.addInitScript(() => {
		window.buzz = [];
		navigator.vibrate = (ms) => window.buzz.push(ms) > 0;
	});
	// The page's own library and controls; tests/wasi/launcher.mjs has the
	// launcher's, over the same places and code.
	await page.goto(`${base}?launcher=0&${query}`);
	// Chromium's emulation has no notch: its insets are given.
	await page.evaluate((s) => ["top", "right", "bottom", "left"].forEach((side, i) => document.getElementById("ph-pad").style.setProperty(`--safe-${side}`, `${s[i]}px`)), d.safe);
	return { context, page, problems };
}

const latency = [];
const only = process.env.ONLY; // a part of a device's name
for (const d of process.env.PART === "start" ? [] : DEVICES.filter((d) => !only || d.name.includes(only))) {
	const { context, page, problems } = await open(d, "test=1&wasm=host.wasm&input=0&seconds=100&env=HOST_SECONDS=90");
	await page.waitForFunction(() => window.testPhone?.phone.state === "play");
	await page.evaluate(() => window.testPhone.phone.pad.place());
	const fingers = await hand(context, page);
	const p = await places(page);
	const d1 = 48 / 75 * p.face.r;
	const face = { T: [p.face.x, p.face.y - d1], C: [p.face.x + d1, p.face.y], X: [p.face.x, p.face.y + d1], S: [p.face.x - d1, p.face.y] };
	const say = (what) => `${d.name}: ${what}`;
	let s = await padState(page);
	check(s.connected === 1 && s.buttons === 0 && s.axes.every((v) => v === 0), say("the pad is player 1's, at rest"));

	// Both thumbs and two index fingers.
	await fingers.set({ 1: [p.lstick.x, p.lstick.y], 2: face.X, 3: [p.l1.x, p.l1.y], 4: [p.r2.x, p.r2.y] });
	await fingers.set({ 1: [p.lstick.x + p.lstick.r, p.lstick.y], 2: face.X, 3: [p.l1.x, p.l1.y], 4: [p.r2.x, p.r2.y] });
	s = await padState(page);
	check(s.buttons === bits(B.X, B.L1) && s.axes[0] === 32767 && s.axes[1] === 0 && s.axes[5] === 32767 && s.axes[4] === 0, say("4 fingers: stick right, X, L1 and R2 together"));
	await sleep(50);
	const lit = await page.evaluate(() => {
		const key = (id, k = 0) => document.querySelectorAll(`.pad [data-id=${id}] .key`)[k];
		const look = (e) => [e.classList.contains("on"), getComputedStyle(e).backgroundImage + getComputedStyle(e).boxShadow];
		const names = [...document.querySelectorAll(".pad [role=img]")].map((e) => e.getAttribute("aria-label"));
		return { l1: look(key("l1")), r1: look(key("r1")), x: look(key("face", 2)), t: look(key("face", 0)), names };
	});
	check(lit.l1[0] && lit.x[0] && !lit.r1[0] && !lit.t[0] && lit.l1[1] !== lit.r1[1] && lit.x[1] !== lit.t[1], say("the pressed buttons look pressed, the others not"), lit);
	check(["Triangle", "Circle", "Cross", "Square", "Up", "Right", "Down", "Left", "L1", "L2", "L3", "R1", "R2", "R3", "Select", "Start", "Left stick", "Right stick"].every((n) => lit.names.includes(n)), say("every control has its name for a screen reader"), lit.names);
	await page.screenshot({ path: `${outDir}/${d.name}-play.png` });
	// A PS1 disc's controller is the light one, laid out the same.
	await page.evaluate(() => window.testPhone.phone.console("ps1"));
	const same = await page.evaluate(() => Object.fromEntries(window.testPhone.phone.pad.layout.controls.map((c) => [c.id, { x: c.x, y: c.y, r: c.hw }])));
	check(JSON.stringify(same) === JSON.stringify(p) && await page.locator("#ph-stage.ps1").isVisible(), say("a PS1 disc's controller has the same places"));
	await page.screenshot({ path: `${outDir}/${d.name}-play-ps1.png` });
	await page.evaluate(() => window.testPhone.phone.console("ps2"));
	// Slide from X over the gap to C, the stick still held.
	const mid = [(face.X[0] + face.C[0]) / 2, (face.X[1] + face.C[1]) / 2], hold = [p.lstick.x + p.lstick.r, p.lstick.y];
	await fingers.set({ 1: hold, 2: mid });
	s = await padState(page);
	check(s.buttons === bits(B.X, B.C) && s.axes[5] === 0, say("between X and C holds both; L1 and R2 let go"), s);
	await fingers.set({ 1: hold, 2: face.C });
	s = await padState(page);
	check(s.buttons === bits(B.C) && s.axes[0] === 32767, say("slid onto C, X let go, the stick unmoved"), s);
	await fingers.set({});
	s = await padState(page);
	check(s.buttons === 0 && s.axes.every((v) => v === 0), say("all lifted: at rest"));

	// Every button of the pad.
	const each = { ...Object.fromEntries(["l1", "r1", "l3", "r3", "select", "start"].map((id) => [id.toUpperCase(), [p[id].x, p[id].y]])), ...face };
	let good = 0;
	for (const [name, at] of Object.entries(each)) {
		await fingers.set({ 1: at });
		if ((await padState(page)).buttons === bits(B[name])) good++;
		else console.log(`     ${name}`, await padState(page));
		await fingers.set({});
	}
	check(good === 10, say(`${good} of 10 buttons hold their own bit alone`));
	// The d-pad: round it without lifting.
	const turn = [];
	for (let a = -90; a < 270; a += 45) {
		const t = a * Math.PI / 180;
		await fingers.set({ 1: [p.dpad.x + 0.7 * p.dpad.r * Math.cos(t), p.dpad.y + 0.7 * p.dpad.r * Math.sin(t)] });
		turn.push((await padState(page)).buttons);
	}
	await fingers.set({});
	const [U, D, L, R] = [B.UP, B.DOWN, B.LEFT, B.RIGHT];
	check(turn.join() === [bits(U), bits(U, R), bits(R), bits(D, R), bits(D), bits(D, L), bits(L), bits(U, L)].join(), say("the d-pad's 8 ways in one slide"));
	// Both sticks at once, away from where they are drawn: they float.
	const lx = p.lstick.x + 0.3 * p.lstick.r, ly = p.lstick.y - 0.2 * p.lstick.r, rx = p.rstick.x - 0.3 * p.rstick.r, ry = p.rstick.y - 0.2 * p.rstick.r;
	await fingers.set({ 1: [lx, ly], 2: [rx, ry] });
	s = await padState(page);
	const still = s.axes.every((v) => v === 0);
	await fingers.set({ 1: [lx, ly - 0.5 * p.lstick.r], 2: [rx - p.rstick.r, ry] });
	const half = await padState(page);
	await fingers.set({ 1: [lx + 200, ly], 2: [rx, ry + 200] });
	const far = await padState(page);
	await fingers.set({ 1: [lx + 200 - 2 * p.lstick.r, ly], 2: [rx, ry + 200 - 2 * p.rstick.r] });
	const back = await padState(page);
	check(still && half.axes[1] < -13000 && half.axes[1] > -17000 && half.axes[2] === -32767, say(`two floating sticks: half up ${half.axes[1]}, full left ${half.axes[2]}`));
	check(Math.hypot(far.axes[0], far.axes[1]) > 32760 && Math.hypot(far.axes[2], far.axes[3]) > 32760, say("past the reach they stay full"));
	check(back.axes[0] < -30000 && back.axes[3] < -30000, say("and follow the finger, so they turn at once"));
	await fingers.set({});

	// Nothing scrolls, zooms or gets selected.
	await fingers.set({ 1: [d.options.viewport.width / 2, d.options.viewport.height / 2] });
	for (let i = 1; i <= 5; i++) await fingers.set({ 1: [d.options.viewport.width / 2, d.options.viewport.height / 2 - 30 * i] });
	await fingers.set({});
	const still2 = await page.evaluate(() => [scrollX, scrollY, document.documentElement.scrollTop, document.body.scrollTop, visualViewport.scale, String(getSelection())].join());
	check(still2 === "0,0,0,0,1," && !(await page.locator("#ph-menu").isVisible()), say("no scroll, zoom or selection, and no menu for a finger that slid off it"), still2);

	// What the module saw.
	await sleep(200);
	const log = await page.evaluate(() => document.getElementById("log").textContent);
	check(/host: pad added 0 Touch pad/.test(log) && [0, 1, 2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14].every((b) => log.includes(`host: button ${b} down`) && log.includes(`host: button ${b} up`)), say("the module got every button, down and up"));
	check(log.includes("host: axis 0 32767") && log.includes("host: axis 5 32767") && log.includes("host: axis 2 -32767"), say("and the sticks' and R2's full range"));
	const ms = await page.evaluate(() => window.testPhone.phone.pad.latency);
	latency.push(...ms);

	// A gamepad hides the pad and takes its place; unplugged, the pad is back.
	await page.evaluate(() => (window.testPad = { buttons: [], axes: [] }));
	await page.waitForFunction(() => document.querySelector(".pad").hidden);
	const added = (n) => page.waitForFunction((n) => (document.getElementById("log").textContent.match(/host: pad added/g) ?? []).length >= n, n, { timeout: 10000 }).catch(() => {});
	await added(2);
	const g = await page.evaluate(() => window.testPhone.phone.pad.active);
	await page.evaluate(() => (window.testPad = null));
	await page.waitForFunction(() => !document.querySelector(".pad").hidden);
	await added(3);
	const names = await page.evaluate(() => document.getElementById("log").textContent.match(/host: pad added.*/g).join("|"));
	check(!g && names === "host: pad added 0 Touch pad|host: pad added 0 Test pad|host: pad added 0 Touch pad", say("a gamepad hides the pad and is player 1; the pad comes back"), names);

	// The game's rumble, on the phone's motor (the page's spy, below).
	await page.evaluate(() => {
		const v = new DataView(window.testPhone.control), at = 64;
		window.testPhone.phone.pad.setActive(true);
		v.setInt32(at + 40, 0xffff, true);
		v.setInt32(at + 36, 0xffff, true);
		v.setInt32(at + 44, 500, true);
		v.setInt32(at + 32, v.getInt32(at + 32, true) + 1, true);
	});
	await sleep(300);
	const buzz = await page.evaluate(() => window.buzz);
	check(buzz.includes(8) && buzz.at(-1) === 500, say("a press ticks the motor, the game's rumble runs it"), buzz.slice(-5));

	// The menu holds the run; the editor moves a control; both are kept.
	const frames = () => page.evaluate(() => window.testState().then((t) => t.frames));
	const mb = await page.locator("#ph-menu-open").boundingBox();
	await fingers.set({ 1: [p.lstick.x, p.lstick.y] }); // a thumb still on the stick
	await fingers.set({ 1: [p.lstick.x, p.lstick.y], 2: [mb.x + 24, mb.y + 24] });
	await fingers.set({ 1: [p.lstick.x, p.lstick.y] });
	await sleep(150);
	const f0 = await frames();
	await fingers.set({});
	await sleep(400);
	check(await page.locator("#ph-menu").isVisible() && (await frames()) === f0, say("Menu, with a thumb down, holds the run"));
	await page.screenshot({ path: `${outDir}/${d.name}-menu.png` });
	await page.tap("#ph-edit-open");
	await fingers.set({ 1: [p.l3.x, p.l3.y] });
	await fingers.set({ 1: [p.l3.x + 20, p.l3.y - 30] });
	await fingers.set({});
	await page.tap("#ph-edit-more");
	const middle = () => page.evaluate(() => { const r = document.getElementById("ph-menu-open").getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2]; });
	const [mx, my] = await middle();
	await fingers.set({ 1: [mx, my] });
	await fingers.set({ 1: [mx + 15, my + 25] });
	await fingers.set({});
	const [nx, ny] = await middle();
	check(Math.abs(nx - mx - 15) < 1 && Math.abs(ny - my - 25) < 1 && await page.locator("#ph-edit-off").isDisabled() && !(await page.locator("#ph-menu").isVisible()), say("the editor moves the menu button, and does not hide it"), [mx, my, nx, ny]);
	await page.screenshot({ path: `${outDir}/${d.name}-edit.png` });
	const q = await places(page);
	check(Math.abs(q.l3.x - p.l3.x - 20) < 1 && Math.abs(q.l3.y - p.l3.y + 30) < 1 && q.l3.r > p.l3.r, say("the editor moves and sizes a control"));
	await page.tap("#ph-edit-done");
	await page.tap("#ph-resume");
	await sleep(300);
	check((await frames()) > f0, say("Resume goes on"));
	await page.reload();
	await page.waitForFunction(() => window.testPhone?.phone.state === "play");
	const kept = await places(page);
	check(Math.abs(kept.l3.x - q.l3.x) < 1 && kept.l3.r === q.l3.r, say("the layout is kept over a reload"));
	const [kx, ky] = await middle();
	check(Math.abs(kx - nx) < 1 && Math.abs(ky - ny) < 1, say("so is the menu button's place"), [kx, ky]);

	// Hidden: held, and back with the menu up.
	const f1 = await page.evaluate(async () => {
		Object.defineProperty(document, "hidden", { value: true, configurable: true });
		document.dispatchEvent(new Event("visibilitychange"));
		await new Promise((r) => setTimeout(r, 150));
		const a = (await window.testState()).frames;
		await new Promise((r) => setTimeout(r, 300));
		const b = (await window.testState()).frames;
		delete document.hidden;
		document.dispatchEvent(new Event("visibilitychange"));
		return [a, b, window.testPhone.phone.paused];
	});
	check(f1[0] === f1[1] && f1[2], say("a hidden page holds the run until Resume"));
	await page.tap("#ph-resume");
	// Back opens the menu, not the page before.
	await page.evaluate(() => history.pushState({ play: 1 }, ""));
	await page.evaluate(() => history.back());
	await sleep(300);
	check(await page.locator("#ph-menu").isVisible() && page.url().includes("play.html"), say("going back opens the menu"));
	check(problems.length === 0, say(`no page errors ${problems.join("; ")}`));
	await context.close();
}
// The wait is the browser's: from the event's time stamp to its handler, with
// the main thread also drawing in software here. The work is the pad's own.
const pct = (list, q) => list[Math.floor(q * (list.length - 1))].toFixed(2);
if (latency.length) for (const [k, what] of ["stamp to handler", "handler to control buffer"].entries()) {
	const ms = latency.map((l) => l[k]).sort((a, b) => a - b);
	console.log(`touch, ${what}, ${ms.length} events: median ${pct(ms, 0.5)} ms, 95% ${pct(ms, 0.95)} ms, most ${pct(ms, 1)} ms`);
	if (k === 1) check(Number(pct(ms, 0.95)) < 8, "the pad's own part is under half a frame for 95% of touches");
}

// The page with a mouse is as it was: no phone page, no pad.
{
	const { context, page, problems } = await open({ options: { viewport: { width: 1100, height: 900 } }, safe: [0, 0, 0, 0] }, "");
	check(await page.locator("main").isVisible() && !(await page.locator("#phone").isVisible()) && !(await page.evaluate(() => document.body.classList.contains("phone"))), "desktop: its own page, no touch pad");
	await page.screenshot({ path: `${outDir}/desktop.png` });
	check(problems.length === 0, `desktop: no page errors ${problems.join("; ")}`);
	await context.close();
}

// The start screen, as a player goes through it.
if (disc) for (const d of [DEVICES[1], DEVICES[0], DEVICES[5]].filter((d) => !only || d.name.includes(only))) {
	const say = (what) => `${d.name}: ${what}`;
	const { context, page, problems } = await open(d, "");
	await page.waitForFunction(() => document.getElementById("ph-built")?.textContent.includes("Built"));
	await page.screenshot({ path: `${outDir}/${d.name}-start-empty.png` });
	const problem = (re) => page.waitForFunction((r) => !document.getElementById("ph-problem").hidden && new RegExp(r).test(document.querySelector("#ph-problem p").textContent), re.source, { timeout: 5000 }).then(() => true, () => false);
	const small = await page.evaluate(() => [...document.querySelectorAll("#ph-home button, #ph-pick")].filter((e) => e.offsetParent).map((e) => e.getBoundingClientRect()).filter((r) => r.height < 48 || r.width < 48).length);
	check(small === 0, say("every control on the start screen is 48 px or more"));
	await page.setInputFiles("#ph-disc", [{ name: "game.zip", mimeType: "application/zip", buffer: Buffer.from("PK") }]);
	check(await problem(/packed file/), say("a zip is refused in plain words"));
	await page.tap("#ph-problem button");
	check(!(await page.locator("#ph-problem").isVisible()), say("OK closes it"));
	await page.setInputFiles("#ph-disc", [{ name: "game.cue", mimeType: "", buffer: Buffer.from('FILE "game (Track 1).bin" BINARY\n') }]);
	check(await problem(/also needs game \(Track 1\)\.bin/), say("a .cue alone says which file is missing"));
	await page.screenshot({ path: `${outDir}/${d.name}-start-problem.png` });
	await page.tap("#ph-problem button");
	await page.setInputFiles("#ph-disc", [{ name: "not a game.iso", mimeType: "", buffer: Buffer.alloc(3e6) }]);
	await page.tap("#ph-play");
	await page.waitForSelector("#ph-menu:not([hidden])", { timeout: 60000 }).catch(async (e) => {
		await page.screenshot({ path: `${outDir}/${d.name}-stuck.png` });
		console.log(await page.evaluate(() => document.getElementById("log").textContent));
		throw e;
	});
	check(/not a PS1 or PS2 game disc/.test(await page.locator("#ph-menu-text").textContent()), say("a file that is no disc ends in plain words"));
	await page.screenshot({ path: `${outDir}/${d.name}-ended.png` });
	await page.tap("#ph-resume");
	await page.waitForSelector(".ph-tile");
	await page.tap("#ph-opts-open");
	await page.tap("#ph-drop");
	await page.tap("#ph-drop-yes");
	await page.waitForFunction(() => document.querySelectorAll(".ph-tile").length === 0);
	check(true, say("and Remove takes it off the list"));

	const android = d.options.userAgent.includes("Android");
	if (android) {
		await page.evaluate(() => {
			const e = Object.assign(new Event("beforeinstallprompt", { cancelable: true }), { prompt: () => (window.prompted = true) });
			window.dispatchEvent(e);
			ScreenOrientation.prototype.lock = (o) => ((window.turned = o), Promise.resolve());
			window.testSettings = document.getElementById("ph-turn");
			window.testSettings.value = "landscape";
			window.testSettings.dispatchEvent(new Event("input"));
		});
		await page.screenshot({ path: `${outDir}/${d.name}-install.png` });
		await page.tap("#ph-install");
		check(await page.evaluate(() => window.prompted && document.getElementById("ph-hint").hidden), say("Install opens Android's own prompt"));
	}
	await page.setInputFiles("#ph-disc", resolve(disc));
	await page.screenshot({ path: `${outDir}/${d.name}-start-picked.png` });
	const steps = await page.evaluate(() => {
		const seen = (window.steps = []);
		new MutationObserver(() => {
			const t = document.getElementById("ph-busy-step").textContent;
			if (seen.at(-1) !== t) seen.push(t);
		}).observe(document.getElementById("ph-busy"), { childList: true, subtree: true, characterData: true });
		return seen;
	});
	await page.tap("#ph-play");
	await page.waitForFunction(() => /getting/i.test(document.getElementById("ph-busy-step").textContent), null, { timeout: 60000 }).catch(() => {});
	await page.screenshot({ path: `${outDir}/${d.name}-busy.png` });
	await page.waitForSelector("#ph-stage:not([hidden])", { timeout: 180000 });
	const seen = await page.evaluate(() => window.steps);
	check(steps.length === 0 && seen.some((t) => t.includes("Reading the disc")) && seen.some((t) => t.includes("Getting the game ready")), say(`the steps shown: ${seen.join(" / ")}`));
	await sleep(3000);
	await page.screenshot({ path: `${outDir}/${d.name}-game.png` });
	// The browser starts sound only from a tap, and the page says when it has none.
	const toast = await page.evaluate(() => document.getElementById("ph-toast").textContent);
	check(toast !== "Tap for sound", say("the tap on Play started the sound"), toast);
	const full = await page.evaluate(() => [document.fullscreenElement === document.documentElement, window.turned]);
	check(android ? full[0] && full[1] === "landscape" : !full[0], say(android ? "Play goes full screen and turns the screen" : "no full screen unless asked"), full);
	const mb = await page.locator("#ph-menu-open").boundingBox();
	await page.touchscreen.tap(mb.x + 24, mb.y + 24);
	await page.waitForSelector("#ph-menu:not([hidden])");
	await sleep(500);
	const loaded = page.waitForEvent("load");
	const t0 = Date.now();
	await page.tap("#ph-quit");
	await loaded;
	await page.waitForSelector("#ph-continue:not([hidden])");
	check(Date.now() - t0 < 9500, say(`Quit closes the game and comes back in ${Date.now() - t0} ms`));
	const name = basename(disc).replace(/\.iso$/, "");
	check((await page.locator("#ph-continue i").textContent()) === name, say(`Continue offers ${name}`));
	await sleep(300);
	await page.screenshot({ path: `${outDir}/${d.name}-start-discs.png` });
	await page.tap("#ph-continue");
	await page.waitForSelector("#ph-stage:not([hidden])", { timeout: 60000 });
	await sleep(1500);
	check(await page.locator(".pad").isVisible(), say("Continue plays it again, pad shown"));
	const overflow = await page.evaluate(() => document.documentElement.scrollWidth > innerWidth);
	check(!overflow, say("nothing wider than the screen"));
	check(problems.length === 0, say(`no page errors ${problems.join("; ")}`));
	await context.close();
}

await browser.close();
server.kill();
console.log(`${checks - failed} of ${checks} checks pass`);
process.exit(failed ? 1 : 0);
