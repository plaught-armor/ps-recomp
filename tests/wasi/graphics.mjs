// Who draws a PS2 disc in a test version (web/try.js, web/gs-gpu-trust.js):
// each way the page can come to the WebGPU GS or stay with the software GS,
// played in Chromium on SwiftShader with a phone's screen.
//
//   node tests/wasi/graphics.mjs <test dir> <out dir> [<case>...]
//
// <test dir> is a web build with WEB_TRY and a WEB_FREE that holds a PS2 and
// a PS1 game, on a busy machine its play.wasm built with
// WEB_FLAGS=-define:PS_GSS_PATIENCE=600 (SwiftShader can then need more than
// 20 s a frame). Cases, all of them when none
// is named, can run side by side, each in a process and an <out dir> of its
// own. PLAYWRIGHT=<its directory>.
import { mkdirSync, readFileSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { extname, join } from "node:path";
import { argv, env, exit } from "node:process";

const { chromium, devices } = createRequire(import.meta.url)(env.PLAYWRIGHT ?? "playwright");
const [dir, out, ...names] = argv.slice(2);
if (!out) {
	console.error("usage: graphics.mjs <test dir> <out dir> [<case>...]");
	exit(2);
}
mkdirSync(out, { recursive: true });
let failed = 0;
const check = (ok, what, state) => {
	if (!ok) failed++;
	console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok || state === undefined ? "" : ` ${JSON.stringify(state)}`}`);
};

const TYPES = { ".html": "text/html; charset=utf-8", ".js": "text/javascript", ".wasm": "application/wasm", ".css": "text/css", ".png": "image/png", ".jpg": "image/jpeg", ".webmanifest": "application/manifest+json" };
let fault = null; // (file's name, its text) => its text
const server = createServer((req, res) => {
	const path = decodeURIComponent(new URL(req.url, "http://x").pathname).slice(1) || "index.html";
	let body;
	try {
		body = readFileSync(join(dir, path));
	} catch {
		return res.writeHead(404).end();
	}
	if (fault && /\.(wgsl|js)$/.test(path)) body = Buffer.from(fault(path, body.toString()));
	res.writeHead(200, { "Content-Type": TYPES[extname(path)] ?? "application/octet-stream", "Content-Length": body.length }).end(req.method === "HEAD" ? undefined : body);
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const url = `http://127.0.0.1:${server.address().port}/`;
const CHIP = ["--enable-unsafe-webgpu", "--use-webgpu-adapter=swiftshader", "--enable-unsafe-swiftshader", "--enable-features=Vulkan", "--use-vulkan=swiftshader", "--use-angle=swiftshader"];
const LONG = 600000;

// SwiftShader needs seconds for a frame, which the page would take for a
// graphics chip that stopped.
const STALL = "&gpustall=60000";

let browser, context;
async function open(args = CHIP) {
	browser = await chromium.launch({ args });
	context = await browser.newContext({ viewport: { width: 393, height: 852 }, deviceScaleFactor: 1, isMobile: true, hasTouch: true, userAgent: devices["Galaxy S9+"].userAgent });
}
async function library(query = STALL) {
	const page = await context.newPage();
	page.on("pageerror", (e) => check(false, `a page's error: ${e.message}`));
	await page.goto(`${url}?launcher=0${query}`);
	await page.waitForFunction(() => window.crossOriginIsolated && document.getElementById("ph-built").textContent.includes("Built") && document.querySelector("#ph-sel h2").textContent !== "", null, { timeout: 60000 });
	return page;
}
// What "Save a report" saves, its GitHub tab kept shut.
async function report(page) {
	await page.evaluate(() => {
		window.open = () => null;
		const url = URL.createObjectURL;
		URL.createObjectURL = (blob) => {
			blob.text?.().then((t) => (window.savedReport = t));
			return url(blob);
		};
		document.getElementById("report").click();
	});
	await page.waitForFunction(() => window.savedReport, null, { timeout: LONG });
	return JSON.parse(await page.evaluate(() => window.savedReport));
}
// Plays a disc without its native code, whose making is another test's.
async function play(page, name = "Windward_Light_PS2.iso", how = "#ph-go") {
	// The chosen one's own tap would start it.
	if (how === "#ph-go" && !await page.$(`li.on[data-key="${name}"]`)) await page.click(`li[data-key="${name}"] .ph-tile`);
	await page.click(how);
	const skip = setInterval(() => page.evaluate(() => document.getElementById("skip")?.onclick?.()).catch(() => {}), 1000);
	await page.waitForFunction(() => !document.getElementById("ph-stage").hidden, null, { timeout: LONG });
	clearInterval(skip);
	return page;
}
const log = (page) => page.evaluate(() => document.getElementById("log").textContent);
const says = (page, re, ms = LONG) => page.waitForFunction((r) => new RegExp(r).test(document.getElementById("log").textContent), re.source, { timeout: ms }).then(() => true, () => false);
const draws = (page) => page.evaluate(() => document.getElementById("try-draws").textContent);
const kept = (page) => page.evaluate(() => JSON.parse(localStorage.getItem("try graphics-check")));
const pick = (page, v) => page.evaluate((v) => {
	const e = document.getElementById("try-gpu");
	e.value = v;
	e.dispatchEvent(new Event("change", { bubbles: true }));
}, v);
// Two looks at the picture, which moves while the game runs.
async function moves(page, name) {
	const at = () => page.locator("#ph-picture").screenshot({ path: join(out, `${name}.png`), timeout: LONG });
	const first = await at();
	for (let i = 0; i < 60; i++) {
		await page.waitForTimeout(1000);
		if (!(await at()).equals(first)) return true;
	}
	return false;
}
const lit = (page) => page.evaluate(async () => (await caches.open("try disc-pictures")).keys().then((k) => k.length));

const CASES = {
	// The check passes; the game, already running, changes over; a place is
	// kept and continued with the graphics chip drawing.
	async right() {
		await open();
		let page = await play(await library());
		check((await draws(page)).startsWith("Drawn by the processor "), "right: the game waits a few seconds, then begins on the processor", await draws(page));
		check(await says(page, /check's pictures are right/), "right: the check passes", await log(page));
		check(await says(page, /frame \d+: the host's GPU draws/), "right: the running game changes over", await log(page));
		await page.waitForFunction(() => document.getElementById("try-draws").textContent === "Drawn by the graphics chip.", null, { timeout: LONG });
		check(await moves(page, "right"), "right: the graphics chip's picture moves");
		check((await kept(page)).verdict === "right", "right: the check's result is kept", await kept(page));
		await page.click("#ph-menu-open");
		check(await page.waitForFunction(() => /Your place is kept/.test(document.getElementById("ph-kept").textContent), null, { timeout: LONG }).then(() => true, () => false), "right: a place to continue from is kept with the graphics chip drawing", await log(page));
		let pictures = 0;
		for (let i = 0; i < 60 && pictures === 0; i++) {
			await page.waitForTimeout(1000);
			pictures = await lit(page);
		}
		check(pictures === 1, "right: and the game's picture");
		await page.close();
		page = await library();
		await play(page, undefined, "#ph-continue");
		check(await says(page, /Continued from frame/), "right: the place is continued", await log(page));
		check(await says(page, /frame \d+: the host's GPU draws/), "right: the second run changes over too", await log(page));
		check(!(await log(page)).includes("the check's pictures"), "right: and checks nothing again");
		check(await moves(page, "right-continued"), "right: its picture moves");
		return page;
	},
	// The check ends while the game waits for it: the graphics chip draws from
	// the first frame, on the next start with no check.
	async held() {
		await open();
		let page = await library(`${STALL}&gpuhold=600000`);
		const room = page.waitForFunction(() => /Checking the graphics chip/.test(document.getElementById("ph-busy-step").textContent), null, { timeout: LONG }).then(() => true, () => false);
		await play(page);
		check(await room, "held: the room says what it waits for");
		check(await says(page, /frame 0: the host's GPU draws/, 60000), "held: the graphics chip draws from the first frame", await log(page));
		check(await moves(page, "held"), "held: its picture moves");
		await page.click("#ph-menu-open");
		await page.waitForTimeout(2500);
		const r = await report(page);
		check(r.page.paused && r.page.menuOpen && r.page.pauses.length === 1 && r.page.pauses[0][0] < r.page.now, "held: the report says the game is paused, since when, and the menu open", r.page);
		check(r.draws.state === "drawing" && r.gpu.shown && r.gpu.stream.framesSent > 0 && r.gpu.stream.framesFinished > 0 && r.gpu.stats.frames > 0, "held: who draws, and the graphics chip's frames sent and finished", r.gpu);
		check(r.gpu.ready.makeMs > 0 && r.gpu.ready.checkMs > 0, "held: how long its shaders and the check took", r.gpu.ready);
		await page.close();
		page = await play(await library(`${STALL}&gpuhold=600000`));
		check(await says(page, /frame 0: the host's GPU draws/, 60000) && !(await log(page)).includes("the check's pictures"), "held: the next start draws at once, with no check", await log(page));
		return page;
	},
	// Fast-forwarded, most frames are not drawn: the chip shows whole ones, and
	// goes on at normal speed after.
	async fast() {
		await open();
		const page = await play(await library(`${STALL}&gpuhold=600000`));
		check(await says(page, /frame 0: the host's GPU draws/, 60000), "fast: the graphics chip draws", await log(page));
		check(await moves(page, "fast-before"), "fast: its picture moves");
		const label = (l) => page.waitForFunction((l) => document.getElementById("ph-menu-open").ariaLabel === l, l, { timeout: LONG }).then(() => true, () => false);
		const frames = async () => (await report(page)).gpu.stream.framesFinished;
		await page.click("#ph-menu-open");
		await page.click("#ph-fast");
		check(await label("Normal speed"), "fast: it is fast-forwarded", await log(page));
		const from = await frames();
		check(await moves(page, "fast"), "fast: its picture moves meanwhile");
		await page.waitForTimeout(8000);
		check(await frames() > from, "fast: the chip finishes frames meanwhile", [from, await frames()]);
		await page.click("#ph-menu-open");
		check(await label("Menu"), "fast: one tap brings normal speed back", await log(page));
		check(await moves(page, "fast-after"), "fast: its picture moves after");
		check(!/software GS draws/.test(await log(page)), "fast: with the graphics chip still", await log(page));
		return page;
	},
	// A graphics chip that is slow to say it is done, and to give memory back.
	async slow() {
		fault = (name, t) => (name === "gs-gpu-worker.js"
			? t.replace("gs.device.queue.onSubmittedWorkDone()", "gs.device.queue.onSubmittedWorkDone().then(() => new Promise((r) => setTimeout(r, 400)))")
				.replace("await gs.readPages(pages, shadow);", "await new Promise((r) => setTimeout(r, 700));\n$&") : t);
		await open();
		const page = await library();
		await pick(page, "on");
		await play(page);
		check(await says(page, /frame \d+: the host's GPU draws/), "slow: it draws", await log(page));
		check(await moves(page, "slow"), "slow: its picture moves");
		await page.waitForTimeout(20000);
		await page.click("#ph-menu-open");
		check(await page.waitForFunction(() => /Your place is kept/.test(document.getElementById("ph-kept").textContent), null, { timeout: LONG }).then(() => true, () => false), "slow: a place is kept");
		await page.click("#ph-resume");
		check(await moves(page, "slow-on"), "slow: and the game goes on");
		check(!/software GS draws/.test(await log(page)), "slow: with the graphics chip still", await log(page));
		return page;
	},
	// One that stops: no frame ends any more, and the page gives it up, but
	// not while the game is paused.
	async stops() {
		fault = (name, t) => (name === "gs-gpu-worker.js"
			? t.replace("gs.device.queue.onSubmittedWorkDone()", "(frames > 3 ? new Promise(() => {}) : gs.device.queue.onSubmittedWorkDone())") : t);
		await open();
		const page = await library("&gpustall=15000");
		await page.evaluate(() => localStorage.setItem("try graphics", "on"));
		await play(page);
		await page.waitForFunction(() => document.getElementById("try-draws").textContent === "Drawn by the graphics chip.", null, { timeout: LONG });
		await page.click("#ph-menu-open");
		await page.waitForTimeout(25000);
		check(!/finished nothing/.test(await log(page)), "stops: a paused game is not taken for a stopped graphics chip", await log(page));
		await page.click("#ph-resume");
		check(await says(page, /finished nothing for \d+ ms.*: the software GS draws/), "stops: it is found and said", await log(page));
		check(await says(page, /consumer is gone: the software GS draws/), "stops: the processor takes over", await log(page));
		check(await moves(page, "stops"), "stops: and the game goes on");
		check(/finished nothing/.test(await draws(page)), "stops: Options says why", await draws(page));
		return page;
	},
	// A shader that draws a wrong picture.
	async wrong() {
		fault = (name, t) => (name === "gs-gpu-pixel.wgsl" ? t.replace("(t.a * a) >> 7u", "(t.a * a) >> 6u") : t);
		await open();
		let page = await play(await library());
		check(await says(page, /came out wrong: the software GS draws/), "wrong: the check finds it", await log(page));
		check((await kept(page)).verdict === "wrong", "wrong: which is kept", await kept(page));
		check(await moves(page, "wrong"), "wrong: the game goes on, on the processor");
		check(!(await log(page)).includes("GPU draws"), "wrong: the graphics chip never drew it");
		await page.close();
		page = await play(await library());
		check(await says(page, /the check of its pictures failed/), "wrong: the next run does not try", await log(page));
		check(/processor: the check/.test(await draws(page)), "wrong: and Options says why", await draws(page));
		return page;
	},
	// A shader the browser cannot compile.
	async fails() {
		fault = (name, t) => (name === "gs-gpu-setup.wgsl" ? `${t}\nthis is no shader` : t);
		await open();
		const page = await play(await library());
		check(await says(page, /WebGPU: .*: the software GS draws/), "fails: it is said", await log(page));
		check((await kept(page)).verdict === "wrong", "fails: and kept", await kept(page));
		check(await moves(page, "fails"), "fails: the game goes on, on the processor");
		return page;
	},
	// The browser's graphics process dies: in sight, then out of sight.
	async lost() {
		await open();
		let page = await library();
		await pick(page, "on");
		await play(page);
		check(await says(page, /frame \d+: the host's GPU draws/), "lost: On draws with no check", await log(page));
		check(!(await log(page)).includes("the check's pictures"), "lost: none was made");
		await page.waitForFunction(() => document.getElementById("try-draws").textContent === "Drawn by the graphics chip.", null, { timeout: LONG });
		const crash = async () => (await browser.newBrowserCDPSession()).send("Browser.crashGpuProcess").catch(() => {});
		await crash();
		check(await says(page, /consumer is gone: the software GS draws/), "lost: the processor takes over", await log(page));
		check(await moves(page, "lost"), "lost: and the game goes on");
		await page.close();
		page = await library();
		await play(page);
		await page.waitForFunction(() => document.getElementById("try-draws").textContent === "Drawn by the graphics chip.", null, { timeout: LONG });
		await page.evaluate(() => {
			Object.defineProperty(document, "hidden", { value: true, configurable: true });
		});
		await crash();
		check(await says(page, /consumer is gone: the software GS draws/), "lost: taken while the page is out of sight, the processor takes over", await log(page));
		await page.evaluate(() => {
			delete document.hidden;
			document.dispatchEvent(new Event("visibilitychange"));
		});
		check(await says(page, /consumer is gone[^]*frame \d+: the host's GPU draws/), "lost: back in sight, the graphics chip draws again", await log(page));
		check(await moves(page, "lost-back"), "lost: and its picture moves");
		return page;
	},
	// The browser dies of the check.
	async dies() {
		await open();
		let page = await play(await library());
		await page.waitForFunction(() => JSON.parse(localStorage.getItem("try graphics-check"))?.tries === 1, null, { timeout: LONG });
		const gone = page.waitForEvent("crash");
		(await context.newCDPSession(page)).send("Page.crash").catch(() => {});
		await gone;
		page = await library();
		check((await kept(page)).tries === 1, "dies: a check that never ended is counted", await kept(page));
		await page.evaluate(() => {
			const k = JSON.parse(localStorage.getItem("try graphics-check"));
			localStorage.setItem("try graphics-check", JSON.stringify({ ...k, tries: 3 }));
		});
		await play(page);
		check(await says(page, /did not end, 3 times: the software GS draws/), "dies: after three no more is begun", await log(page));
		await page.close();
		// One left by its player is not counted.
		page = await library();
		await page.evaluate(() => localStorage.removeItem("try graphics-check"));
		await play(page);
		await page.waitForFunction(() => JSON.parse(localStorage.getItem("try graphics-check"))?.tries === 1, null, { timeout: LONG });
		await page.goto(`${url}?launcher=0`);
		check((await kept(page)).tries === 0, "dies: a game left during its check is no fault", await kept(page));
		return page;
	},
	async off() {
		await open();
		let page = await library();
		await pick(page, "off");
		await play(page);
		await page.waitForTimeout(3000);
		check(!(await log(page)).includes("WebGPU") && /off in Options/.test(await draws(page)), "off: the processor draws, and Options says why", await draws(page));
		check((await kept(page)) === null, "off: nothing is checked");
		await page.close();
		page = await library();
		await pick(page, "auto");
		await play(page, "Windward_Light_PS1.cue");
		await page.waitForTimeout(3000);
		check(!(await log(page)).includes("WebGPU") && /a PS1 disc/.test(await draws(page)), "off: a PS1 disc is the processor's", await draws(page));
		return page;
	},
	async none() {
		await open([]);
		await context.addInitScript(() => Object.defineProperty(Navigator.prototype, "gpu", { value: undefined }));
		const page = await library();
		check(await page.evaluate(() => document.getElementById("try-gpu").disabled && /WebGPU/.test(document.getElementById("try-graphics").textContent)), "none: the switch says the browser has no WebGPU");
		await play(page);
		check(await moves(page, "none"), "none: the game plays on the processor");
		return page;
	},
};

for (const name of names.length ? names : Object.keys(CASES)) {
	fault = null;
	const t = performance.now();
	let page = null;
	try {
		page = await CASES[name]();
	} catch (e) {
		for (const p of context?.pages() ?? []) console.log((await log(p).catch(() => "")).slice(-1500));
		check(false, `${name}: ${e.message.split("\n")[0]}`);
	}
	await browser?.close();
	console.log(`     ${name}: ${Math.round((performance.now() - t) / 1000)} s`);
}
server.close();
exit(failed ? 1 : 0);
