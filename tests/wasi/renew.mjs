// A stored free game of a test version (web/try.js) of which the site has a
// newer version: it takes the old one's place, with the saves on its memory
// card, and the player is asked first when a place in the game would be lost.
//
//   node tests/wasi/renew.mjs <test dir> <old disc> <out dir>
//
// <test dir> is a web build with WEB_TRY and a WEB_FREE whose first game has
// <old disc>'s hash in its "was". PLAYWRIGHT=<its directory>.
import { mkdirSync, readFileSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { extname, join } from "node:path";
import { argv, env, exit } from "node:process";

const { chromium, devices } = createRequire(import.meta.url)(env.PLAYWRIGHT ?? "playwright");
const [dir, oldDisc, out] = argv.slice(2);
if (!out) {
	console.error("usage: renew.mjs <test dir> <old disc> <out dir>");
	exit(2);
}
mkdirSync(out, { recursive: true });
let failed = 0;
const check = (ok, what, state) => {
	if (!ok) failed++;
	console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok || state === undefined ? "" : ` ${JSON.stringify(state)}`}`);
};
const TRY = readFileSync(join(dir, "own.js"), "utf8").split("\n")[0];
const game = new Function(`${TRY} return TRY;`)().free[0];
const TYPES = { ".html": "text/html; charset=utf-8", ".js": "text/javascript", ".wasm": "application/wasm", ".css": "text/css", ".jpg": "image/jpeg" };
let site = "old", fetched = 0; // or "new", or "down": the disc is not to be had
const server = createServer((req, res) => {
	const path = decodeURIComponent(new URL(req.url, "http://x").pathname).slice(1) || "index.html";
	const disc = path === `free/${game.disc}`;
	if (disc) fetched++;
	if (disc && site === "down") return res.writeHead(503).end();
	let body;
	try {
		body = readFileSync(disc && site === "old" ? oldDisc : join(dir, path));
	} catch {
		return res.writeHead(404).end();
	}
	res.writeHead(200, { "Content-Type": TYPES[extname(path)] ?? "application/octet-stream", "Content-Length": body.length, "Cache-Control": "max-age=600" }).end(req.method === "HEAD" ? undefined : body);
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const url = `http://127.0.0.1:${server.address().port}/`;
const browser = await chromium.launch();
const context = await browser.newContext({ viewport: { width: 393, height: 852 }, isMobile: true, hasTouch: true, userAgent: devices["Galaxy S9+"].userAgent });
await context.addInitScript(() => localStorage.setItem("try graphics", "off"));
async function library() {
	const page = await context.newPage();
	page.on("pageerror", (e) => check(false, `a page's error: ${e.message}`));
	await page.goto(`${url}?launcher=0&keep=3`);
	await page.waitForFunction(() => window.crossOriginIsolated && document.getElementById("ph-built").textContent.includes("Built") && document.querySelector("#ph-sel h2").textContent !== "", null, { timeout: 60000 });
	return page;
}
const running = (page) => page.waitForFunction(() => !document.getElementById("ph-stage").hidden, null, { timeout: 300000 });
const tiles = (page) => page.locator(`li[data-key="${game.disc}"]`).count();
const size = (page) => page.evaluate(async (disc) => {
	const all = {};
	const walk = async (d, at) => {
		for await (const [n, h] of d.entries()) {
			if (h.kind === "directory") await walk(h, `${at}${n}/`);
			else all[`${at}${n}`] = await (await h.getFile()).text();
		}
	};
	const root = await (await navigator.storage.getDirectory()).getDirectoryHandle("try");
	await walk(root, "");
	const card = Object.entries(all).filter(([p]) => /^data\/discs\/[^/]+\/cards\//.test(p));
	const bytes = await (await (await (await (await root.getDirectoryHandle("discs")).getDirectoryHandle(disc)).getFileHandle(disc)).getFile()).arrayBuffer();
	const sum = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
	return { hash: [...sum.subarray(0, 8)].map((b) => b.toString(16).padStart(2, "0")).join(""), cards: card.map(([p, t]) => [p, t]), dirs: [...new Set(Object.keys(all).filter((p) => p.startsWith("data/discs/")).map((p) => p.split("/")[2]))] };
}, game.disc);

// The old version is played, a place kept, and its card holds a save.
let page = await library();
await page.click(`li[data-key="${game.disc}"] .ph-tile`);
if (await page.evaluate(() => document.getElementById("ph-stage").hidden)) await page.click("#ph-go").catch(() => {});
await running(page);
await page.waitForTimeout(8000);
await page.click("#ph-menu-open");
await page.waitForFunction(() => /Your place is kept/.test(document.getElementById("ph-kept").textContent), null, { timeout: 60000 });
await page.close();
page = await library();
let s = await size(page);
const was = s.hash;
check(game.was.includes(was) && s.dirs.length === 1, "the old version is stored and played", s.dirs);
await page.evaluate(async ([id, disc]) => {
	let d = await (await navigator.storage.getDirectory()).getDirectoryHandle("try");
	for (const n of `data/discs/${id}/cards/memcard0/BAPS-00001WINDWARD`.split("/")) d = await d.getDirectoryHandle(n, { create: true });
	const w = await (await d.getFileHandle("kept-by-test", { create: true })).createWritable();
	await w.write("ten shards");
	await w.close();
	const all = JSON.parse(localStorage.getItem("try ps-recomp-discs"));
	all[disc].dir = `discs/${id}`;
	localStorage.setItem("try ps-recomp-discs", JSON.stringify(all));
}, [s.dirs[0], game.disc]);

// The new one is out. It says so, and does nothing unasked.
site = "new";
fetched = 0;
await page.close();
page = await library();
await page.click(`li[data-key="${game.disc}"]:not(.on) .ph-tile`, { timeout: 1000 }).catch(() => {});
const ask = () => page.waitForFunction(() => /There is a new version/.test(document.getElementById("ph-problem").textContent) && !document.getElementById("ph-problem").hidden, null, { timeout: 20000 }).then(() => true, () => false);
await page.click("#ph-go");
check(await ask(), "a place in the game: the player is asked");
await page.screenshot({ path: join(out, "asked.png") });
check(fetched === 0 && (await size(page)).hash === was, "and nothing is replaced yet");
await page.click("#ph-problem button:has-text('Play the old one for now')");
await running(page);
await page.waitForFunction(() => /Continued from frame/.test(document.getElementById("log").textContent), null, { timeout: 60000 }).then(() => check(true, "the old one goes on where it was"), () => check(false, "the old one goes on where it was"));
await page.close();

// The new one cannot be fetched: the old one plays.
site = "down";
page = await library();
await page.click("#ph-go");
await ask();
await page.click("#ph-problem button:has-text('Get it')");
await running(page);
check(fetched > 0 && (await size(page)).hash === was, "no connection: the old one plays, and is kept");
await page.close();

site = "new";
page = await library();
await page.click("#ph-go");
await ask();
await page.click("#ph-problem button:has-text('Get it')");
await running(page);
await page.waitForTimeout(3000);
s = await size(page);
check(s.hash !== was, "asked for, the new one is in the old one's place");
const carried = s.cards.filter(([p, t]) => p.endsWith("/BAPS-00001WINDWARD/kept-by-test") && t === "ten shards");
check(carried.length === 2 && s.dirs.length === 2, "its memory card has the old one's save, and the old one's still has it", s.cards.map(([p]) => p));
check(!/Continued from/.test(await page.evaluate(() => document.getElementById("log").textContent)), "it starts from the beginning");
await page.close();
page = await library();
check((await tiles(page)) === 1, "the library has one of it", await tiles(page));
fetched = 0;
await page.click("#ph-go");
await running(page);
check(fetched === 0, "the next start fetches and asks nothing");
await browser.close();
server.close();
console.log(`${failed} failed`);
exit(failed ? 1 : 0);
