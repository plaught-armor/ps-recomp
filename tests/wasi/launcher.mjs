// The launcher on the page (web/launcher.js) against the native one: the
// page is used in Chromium, every call it made of launcher.wasm is made
// again of the same launcher built natively (tests/launcher/replay), and
// its picture has to be the one on the page's canvas, every point. Then what
// a canvas alone would lose: the list a screen reader and the tab key use,
// the file picker, the page's own panels, and the HTML library when the
// module does not come.
//
//   node tests/wasi/launcher.mjs <test dir> <replay program> <out dir>
//
// <test dir> is a web build with WEB_TRY and WEB_FREE (docs/browser.md).
// PLAYWRIGHT=<its directory>, as for tests/wasi/kill.mjs.
import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { extname, join, normalize } from "node:path";
import { argv, env, exit } from "node:process";
import { inflateSync } from "node:zlib";

const { chromium } = createRequire(import.meta.url)(env.PLAYWRIGHT ?? "playwright");
const [dir, replay, out] = argv.slice(2);
if (!out) {
	console.error("usage: launcher.mjs <test dir> <replay program> <out dir>");
	exit(2);
}
mkdirSync(out, { recursive: true });
let failed = 0, checks = 0;
const check = (ok, what, state) => {
	checks++;
	if (!ok) failed++;
	console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok || state === undefined ? "" : ` ${JSON.stringify(state)}`}`);
};

const TYPES = { ".html": "text/html; charset=utf-8", ".js": "text/javascript", ".wasm": "application/wasm", ".css": "text/css", ".png": "image/png", ".jpg": "image/jpeg", ".webmanifest": "application/manifest+json" };
let without = false; // the module is not on the host
const server = createServer((req, res) => {
	const path = normalize(decodeURIComponent(new URL(req.url, "http://x").pathname)).slice(1) || "index.html";
	let body;
	try {
		if (without && path === "launcher.wasm") throw new Error("not there");
		body = readFileSync(join(dir, path));
	} catch {
		return res.writeHead(404).end("404");
	}
	res.writeHead(200, { "Content-Type": TYPES[extname(path)] ?? "application/octet-stream", "Content-Length": body.length }).end(body);
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const url = `http://127.0.0.1:${server.address().port}/`;

// In the page, before its own code: writes down each call of the module.
function record() {
	const calls = (window.calls = []);
	const real = WebAssembly.instantiate;
	WebAssembly.instantiate = async (bytes, imports) => {
		const made = await real.call(WebAssembly, bytes, imports), m = made.instance?.exports;
		if (!m?.pixels) return made;
		let at = 0, size = 0;
		const exports = {};
		for (const [name, f] of Object.entries(m)) {
			exports[name] = typeof f !== "function" ? f : (...args) => {
				if (name === "input") {
					at = f(...args);
					size = args[0];
					return at;
				}
				// Asked, not told: nothing of the picture hangs on it.
				if (["pixels", "rects", "get", "words", "words_len", "words_rev", "needs_font", "fault", "pad", "place", "width", "height"].includes(name)) return f(...args);
				if (name === "next" && window.still) return -1;
				if (name === "draw" && window.broken) throw new Error("broken for the test");
				calls.push({ name, args, bytes: size ? new Uint8Array(m.memory.buffer, at, size).slice() : null });
				size = 0;
				if (name !== "draw") return f(...args);
				const t = performance.now(), n = f(...args), d = (window.drawing ??= { ms: 0, frames: 0 });
				d.ms += performance.now() - t;
				d.frames++;
				return n;
			};
		}
		window.launcher = m;
		return { instance: { exports } };
	};
}

// An 8-bit PNG's points, red, green, blue.
function png(b) {
	const parts = [];
	let w, h, n;
	for (let i = 8; i < b.length; ) {
		const len = b.readUInt32BE(i), type = b.toString("latin1", i + 4, i + 8), at = i + 8;
		if (type === "IHDR") [w, h, n] = [b.readUInt32BE(at), b.readUInt32BE(at + 4), b[at + 9] === 6 ? 4 : 3];
		if (type === "IDAT") parts.push(b.subarray(at, at + len));
		i = at + len + 4;
	}
	const raw = inflateSync(Buffer.concat(parts)), row = w * n, px = Buffer.alloc(row * h), rgb = Buffer.alloc(w * h * 3);
	for (let y = 0; y < h; y++) {
		const f = raw[y * (row + 1)];
		for (let x = 0; x < row; x++) {
			const a = x >= n ? px[y * row + x - n] : 0, up = y ? px[(y - 1) * row + x] : 0, c = x >= n && y ? px[(y - 1) * row + x - n] : 0;
			const p = a + up - c, pa = Math.abs(p - a), pb = Math.abs(p - up), pc = Math.abs(p - c);
			px[y * row + x] = raw[y * (row + 1) + 1 + x] + [0, a, up, (a + up) >> 1, pa <= pb && pa <= pc ? a : pb <= pc ? up : c][f];
		}
	}
	for (let i = 0; i < w * h; i++) px.copy(rgb, 3 * i, n * i, n * i + 3);
	return { w, h, rgb };
}

const browser = await chromium.launch();
const problems = [];
const SIZES = {
	"a phone upright": { viewport: { width: 393, height: 786 }, deviceScaleFactor: 2, isMobile: true, hasTouch: true },
	"a phone sideways": { viewport: { width: 852, height: 393 }, deviceScaleFactor: 2.5, isMobile: true, hasTouch: true },
	"a desktop window": { viewport: { width: 1366, height: 768 } },
};

async function open(size, query = "") {
	const context = await browser.newContext(SIZES[size]);
	const page = await context.newPage();
	page.on("pageerror", (e) => problems.push(`${size}: ${e.stack}`));
	await page.addInitScript(record);
	await page.goto(url + query);
	await page.waitForSelector("#phone:is(.face, .html)", { timeout: 60000, state: "attached" });
	return { context, page };
}

// The page as it is now, and the native launcher's picture after the same
// calls: how many points differ.
async function same(page, size, name) {
	await page.evaluate(() => {
		window.still = true;
	});
	await page.waitForTimeout(400);
	await page.screenshot({ path: join(out, `${size.replaceAll(" ", "-")}-${name}.png`) });
	const shot = png(Buffer.from(await page.evaluate(() => document.getElementById("ph-launcher").toDataURL().split(",")[1]), "base64"));
	const calls = await page.evaluate(() => window.calls.map((c) => [c.name, c.args, c.bytes && btoa(Array.from(c.bytes, (b) => String.fromCharCode(b)).join(""))]));
	let at = 0;
	const lines = [], bytes = [];
	for (const [n, args, b64] of calls) {
		const b = Buffer.from(b64 ?? "", "base64");
		lines.push([n, at, b.length, ...args].join(" "));
		bytes.push(b);
		at += b.length;
	}
	const base = join(out, `${size.replaceAll(" ", "-")}-${name.replaceAll(" ", "-")}`);
	writeFileSync(`${base}.txt`, lines.join("\n"));
	writeFileSync(`${base}.bin`, Buffer.concat(bytes));
	execFileSync(replay, [`${base}.txt`, `${base}.bin`, `${base}.ppm`]);
	const want = readFileSync(`${base}.ppm`), head = `P6\n${shot.w} ${shot.h}\n255\n`;
	let differ = want.subarray(0, head.length).toString() === head ? 0 : shot.w * shot.h;
	if (!differ) for (let i = 0; i < shot.rgb.length; i++) if (shot.rgb[i] !== want[head.length + i]) differ++;
	check(differ === 0, `${size}, ${name}: the page is the native launcher's picture, all ${shot.w}x${shot.h} points`, `${differ} values differ`);
	await page.evaluate(() => {
		window.still = false;
	});
}

// What the module shows, as the page's list has it.
const words = (page) => page.evaluate(() => [...document.querySelectorAll("#ph-list > *")].map((e) => ({ is: e.localName, label: e.textContent, off: !!e.disabled, chosen: e.hasAttribute("aria-current") })));
const shows = (page, label, ms = 10000) => page.waitForFunction((l) => [...document.querySelectorAll("#ph-list > *")].some((e) => e.textContent.startsWith(l)), label, { timeout: ms }).then(() => true, () => false);

// A finger, or the mouse, on the picture where the module has that word.
async function tap(page, label) {
	if (!await shows(page, label)) throw new Error(`nothing says ${label}: ${JSON.stringify(await words(page))}`);
	const [x, y] = await page.evaluate((l) => {
		const m = window.launcher, at = m.words(), text = new TextDecoder().decode(new Uint8Array(m.memory.buffer, at, m.words_len()).slice());
		const w = text.split("\n").map((r) => r.split("\t")).find((r) => r[1] !== "0" && r[2]?.startsWith(l));
		return [(+w[3] + w[5] / 2) * innerWidth / m.width(), (+w[4] + w[6] / 2) * innerHeight / m.height()];
	}, label);
	if (await page.evaluate(() => navigator.maxTouchPoints > 0)) await page.touchscreen.tap(x, y);
	else await page.mouse.click(x, y);
	await page.waitForTimeout(150);
}

for (const size of Object.keys(SIZES)) {
	const touch = SIZES[size].hasTouch;
	const { context, page } = await open(size);
	const shot = (name) => page.screenshot({ path: join(out, `${size.replaceAll(" ", "-")}-${name}.png`) });
	await page.waitForTimeout(2000);
	await same(page, size, "library");
	const list = await words(page), client = await context.newCDPSession(page);
	check(list.some((w) => w.is === "h2" && w.label === "Your games") && ["Windward Light, PS2 disc", "Windward Light, PS1 disc", "Insert a disc", "Play", "Options", "Saves"].every((l) => list.some((w) => w.is === "button" && w.label === l)), `${size}: a screen reader has the library's words and buttons`, list);

	await tap(page, "Options");
	await same(page, size, "options");
	const chip = "Graphics chip draws PS2 discs", has = await page.evaluate(() => !!navigator.gpu);
	await tap(page, "Graphics");
	check(await shows(page, `${chip}: ${has ? "Automatic" : "Off"}`), `${size}: a panel of the page's own`, await words(page));
	await tap(page, chip);
	check(await shows(page, `${chip}: On`) || !has, `${size}: its switch turns`, await words(page));
	await same(page, size, "graphics");
	for (const now of ["On", "Off"]) if (has && (await shows(page, `${chip}: ${now}`, 100))) await tap(page, chip);
	await tap(page, "Back");
	check(await shows(page, "Your games"), `${size}: and closes`, await words(page));
	await tap(page, "Options");
	await tap(page, "Help");
	await same(page, size, "help");
	await page.goBack();
	check(await shows(page, "Your games"), `${size}: the browser's Back closes a panel`, await words(page));
	await tap(page, "Saves");
	check(await shows(page, "Memory card 1"), `${size}: the saves`, await words(page));
	await same(page, size, "saves");
	await page.keyboard.press("Escape");
	check(await shows(page, "Your games"), `${size}: Escape closes them`, await words(page));

	// The picker, from the picture itself.
	const picker = page.waitForEvent("filechooser", { timeout: 5000 }).catch(() => null);
	await tap(page, "Insert a disc");
	const files = await picker;
	check(files !== null, `${size}: Insert a disc opens the file picker`);
	await files?.setFiles({ name: "game.zip", mimeType: "application/zip", buffer: Buffer.from("PK") });
	check(await shows(page, "game.zip is a packed file"), `${size}: a file that is no disc is refused in plain words`, await words(page));
	await same(page, size, "refused");
	await page.keyboard.press("Escape");

	// A message that comes as the page goes back to its library stays there
	// when the library has been read again.
	await page.evaluate(() => {
		window.net = window.fetch;
		window.fetch = (u, ...a) => String(u?.url ?? u).includes("free/Windward") ? Promise.reject(new TypeError("no network")) : window.net(u, ...a);
	});
	await tap(page, "Windward Light, PS1");
	await tap(page, "Play");
	await shows(page, "The game was not fetched");
	await page.waitForTimeout(1500);
	check(await shows(page, "The game was not fetched", 100), `${size}: what went wrong stays on the screen`, await words(page));
	await page.evaluate(() => {
		window.fetch = window.net;
	});
	await tap(page, "OK");

	// The tab key alone: a ring on the picture, and Enter.
	if (!touch) {
		for (let i = 0; i < 12 && await page.evaluate(() => document.activeElement.textContent) !== "Saves"; i++) await page.keyboard.press("Tab");
		await page.waitForTimeout(100);
		check(await page.evaluate(() => document.activeElement.textContent === "Saves" && !document.getElementById("ph-ring").hidden), `${size}: the tab key goes through the buttons, with a ring where each is`);
		await page.keyboard.press("Enter");
		check(await shows(page, "Memory card 1"), `${size}: Enter presses the one it is on`, await words(page));
		await page.keyboard.press("Escape");
	}

	// A free disc: made ready, played, paused, and gone on from.
	await tap(page, "Windward Light, PS1");
	await tap(page, "Play");
	check(await shows(page, "Getting the game ready", 60000), `${size}: the loading room`, await words(page));
	await same(page, size, "room");
	const playing = await page.waitForFunction(() => !document.getElementById("ph-stage").hidden && document.getElementById("ph-launcher").hidden, null, { timeout: 240000 }).then(() => true, () => false);
	check(playing, `${size}: the game is shown`, await words(page));
	await page.waitForTimeout(22000); // no place is kept in a run's first 20 s
	await shot("game");
	if (touch) {
		// Each control answers where its picture is.
		const wrong = [];
		for (const name of ["Cross", "Circle", "Square", "Triangle", "Up", "Right", "Down", "Left", "L1", "R1", "L2", "R2", "L3", "R3", "Select", "Start"]) {
			const [x, y] = await page.evaluate((n) => { const r = document.querySelector(`.art[aria-label="${n}"]`).getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2]; }, name);
			await client.send("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: [{ x, y }] });
			await page.waitForTimeout(120);
			const on = await page.evaluate(() => [...document.querySelectorAll(".art.on")].map((e) => [e.ariaLabel, e.lastChild.checkVisibility(), e.firstChild.checkVisibility()]));
			if (JSON.stringify(on) !== JSON.stringify([[name, true, false]])) wrong.push([name, on]);
			if (name === "Cross") await shot("held");
			await client.send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] });
			await page.waitForTimeout(80);
		}
		check(wrong.length === 0, `${size}: every control answers where its picture is, and shows it`, wrong);
	}
	const { frames } = await page.evaluate(() => ({ frames: window.calls.filter((c) => c.name === "draw").length }));
	await page.waitForTimeout(1000);
	check(await page.evaluate((n) => window.calls.filter((c) => c.name === "draw").length === n, frames), `${size}: the launcher draws nothing while a game runs`);
	const menu = async () => {
		if (touch) await page.touchscreen.tap(...await page.evaluate(() => { const r = document.getElementById("ph-menu-open").getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2]; }));
		else await page.click("#ph-menu-open");
	};
	await menu();
	check(await shows(page, "Paused"), `${size}: the game's menu`, await words(page));
	// Fast-forward from the menu: MENU says so, and brings back normal speed.
	const says = (l) => page.waitForFunction((l) => document.getElementById("ph-menu-open").ariaLabel === l && document.getElementById("ph-launcher").hidden, l, { timeout: 10000 }).then(() => true, () => false);
	await tap(page, "Fast forward");
	check(await says("Normal speed"), `${size}: the game is fast-forwarded`, await words(page));
	await shot("fast");
	await menu();
	check(await says("Menu"), `${size}: MENU brings back normal speed`, await words(page));
	await menu();
	check(await shows(page, "Paused"), `${size}: then MENU is the game's menu again`, await words(page));
	// A slow machine may hold the run before its state is written: once more.
	if (!await shows(page, "Your place is kept", 8000)) {
		await tap(page, "Resume");
		await page.waitForTimeout(3000);
		await menu();
	}
	check(await shows(page, "Your place is kept", 8000), `${size}: which says the place is kept`, await words(page));
	await shot("menu");
	if (touch) {
		// Sideways it is under the menu's edge: a finger drags it into sight.
		const { width, height } = SIZES[size].viewport;
		if (width > height) {
			const at = (k) => [{ x: width / 2, y: height * (0.8 - 0.4 * k) }];
			await client.send("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: at(0) });
			for (let k = 1; k <= 10; k++) {
				await client.send("Input.dispatchTouchEvent", { type: "touchMove", touchPoints: at(k / 10) });
				await page.waitForTimeout(30);
			}
			await page.waitForTimeout(300);
			await client.send("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] });
			await page.waitForTimeout(600);
			await shot("menu-dragged");
		}
		await tap(page, "Stick dead zone");
		check((await words(page)).some((w) => /^Stick dead zone: (?!30)/.test(w.label)), `${size}: a slider of the menu moves`, await words(page));
	}
	await tap(page, "Quit game");
	check(await shows(page, "Continue Windward Light", 30000), `${size}: the library has the place to go on from`, await words(page));
	await page.waitForTimeout(1500);
	await same(page, size, "continue");
	await page.waitForTimeout(100);
	await context.close();
}

// Offline, from what the service worker keeps; what a picture costs.
{
	const { context, page } = await open("a phone upright");
	await page.waitForFunction(() => navigator.serviceWorker.controller, null, { timeout: 30000 });
	await page.waitForTimeout(2000);
	const { ms, frames } = await page.evaluate(() => window.drawing);
	console.log(`     the turning case: ${(ms / frames).toFixed(1)} ms a picture in the module, ${frames} pictures`);
	await context.setOffline(true);
	await page.reload();
	check(await shows(page, "Insert a disc", 30000), "the launcher comes offline too");
	await context.close();
}

// No module: the page's own library.
without = true;
const { context, page } = await open("a phone upright");
check(await page.locator("#ph-go").isVisible() && await page.evaluate(() => document.getElementById("ph-launcher").hidden), "without launcher.wasm the page's own library is there");
await page.tap("#ph-opts-open");
check(await page.locator("#ph-opts").isVisible(), "and answers");
await page.goto("about:blank");
without = false;
await page.goto(url);
await page.waitForSelector("#phone.face", { timeout: 60000, state: "attached" });
await page.evaluate(() => {
	window.broken = true;
	dispatchEvent(new Event("resize"));
});
check(await page.waitForSelector("#phone.html #ph-go", { timeout: 60000 }).then(() => true, () => false), "a module that breaks gives way to the page's own library");
await context.close();

check(problems.length === 0, "no page errors", problems);
console.log(`${checks - failed} of ${checks} checks pass`);
await browser.close();
server.close();
exit(failed ? 1 : 0);
