// A test version of the player (web/build.sh WEB_TRY) in a folder beside
// the normal one, on one plain static host, in Chromium with a phone's
// screen and finger: each keeps its own discs, memory cards, settings,
// caches and service worker, whatever is done in the other.
//
//   node tests/wasi/try.mjs <normal dir> <test dir> <out dir> [<port dir>]
//
// <normal dir> is the normal player's web build, an older one too, served at
// /ps-recomp/; <test dir> one with WEB_TRY=try and WEB_FREE, served at
// /ps-recomp/try/; <port dir> a port's with another WEB_TRY, served at
// /ps-recomp/try/port/. The host is as GitHub Pages: no isolation headers,
// files kept for 10 minutes, a folder's index.html. <out dir>/save.iso is
// the disc tests/wasi/save.mjs makes, a program that saves through the BIOS
// and says what it loaded: it plays in both, under one name. After each
// step in one, every file, setting and cached file of the other has to be
// as it was. PLAYWRIGHT=<its directory>, as for tests/wasi/kill.mjs.
import { cpSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { extname, join, normalize } from "node:path";
import { argv, env, exit } from "node:process";

const { chromium, devices } = createRequire(import.meta.url)(env.PLAYWRIGHT ?? "playwright");
const [normalDir, tryDir, work, portDir] = argv.slice(2);
if (!work) {
	console.error("usage: try.mjs <normal dir> <test dir> <out dir> [<port dir>]");
	exit(2);
}
const disc = join(work, "save.iso");
let failed = 0, checks = 0;
const check = (ok, what, state) => {
	checks++;
	if (!ok) failed++;
	console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok || state === undefined ? "" : ` ${JSON.stringify(state)}`}`);
};

// ---- the host ----

const TYPES = { ".html": "text/html; charset=utf-8", ".js": "text/javascript", ".wasm": "application/wasm", ".css": "text/css", ".png": "image/png", ".jpg": "image/jpeg", ".webmanifest": "application/manifest+json" };
const mounts = new Map([["/ps-recomp/try/", tryDir], ["/ps-recomp/", normalDir]]);
if (portDir) mounts.set("/ps-recomp/try/port/", portDir);
const server = createServer((req, res) => {
	const path = normalize(decodeURIComponent(new URL(req.url, "http://x").pathname));
	if (mounts.has(`${path}/`)) return res.writeHead(301, { Location: `${path}/` }).end();
	const at = [...mounts.keys()].filter((m) => path.startsWith(m)).sort((a, b) => b.length - a.length)[0];
	let body;
	try {
		body = path === "/save.iso" ? readFileSync(disc) : readFileSync(join(mounts.get(at), path.slice(at.length) || "index.html"));
	} catch {
		return res.writeHead(404, { "Content-Type": "text/html" }).end("404");
	}
	res.writeHead(200, { "Content-Type": TYPES[extname(path) || ".html"] ?? "application/octet-stream", "Content-Length": body.length, "Cache-Control": "max-age=600" }).end(req.method === "HEAD" ? undefined : body);
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const root = `http://127.0.0.1:${server.address().port}/ps-recomp/`;

// A page here, a test version's with its HTML library: what each keeps does
// not hang on who draws it (tests/wasi/launcher.mjs has the launcher).
const html = (at) => root + at + (at.startsWith("try/") ? "?launcher=0" : "");

// The same build of another commit: what an update deploys.
function update(at) {
	const from = mounts.get(at), to = mkdtempSync(join(work, "update-"));
	cpSync(from, to, { recursive: true });
	const old = readFileSync(join(to, "commit.txt"), "utf8").trim(), now = old.replace(/^.{8}/, "0123abcd");
	for (const f of ["commit.txt", "sw.js"]) writeFileSync(join(to, f), readFileSync(join(to, f), "utf8").replace(old, now));
	mounts.set(at, to);
	return now;
}

// ---- the browser ----

const profile = mkdtempSync(join(work, "try-"));
const context = await chromium.launchPersistentContext(profile, { viewport: { width: 393, height: 852 }, deviceScaleFactor: 2, isMobile: true, hasTouch: true, userAgent: devices["Galaxy S9+"].userAgent });
const problems = [];
context.on("page", (p) => p.on("pageerror", (e) => problems.push(`${p.url()}: ${e.message}`)));
const names = ["try", ...(portDir ? [/name: "([^"]+)"/.exec(readFileSync(join(portDir, "own.js"), "utf8"))[1]] : [])];

// All the origin keeps, by whose it is: {path or key: a hash}. A test
// version's names start with its own.
async function kept(page) {
	const all = await page.evaluate(async () => {
		const out = {};
		const hash = async (b) => [...new Uint8Array(await crypto.subtle.digest("SHA-1", b))].slice(0, 6).map((x) => x.toString(16).padStart(2, "0")).join("");
		const walk = async (dir, at) => {
			for await (const [name, h] of dir.entries()) {
				if (h.kind === "directory") await walk(h, `${at}${name}/`);
				else out[`opfs ${at}${name}`] = await hash(await (await h.getFile()).arrayBuffer());
			}
		};
		await walk(await navigator.storage.getDirectory(), "");
		for (const k of Object.keys(localStorage)) out[`local ${k}`] = localStorage.getItem(k);
		for (const name of await caches.keys()) {
			const cache = await caches.open(name);
			for (const r of await cache.keys()) out[`cache ${name}: ${new URL(r.url).pathname}`] = await hash(await (await cache.match(r)).arrayBuffer());
		}
		for (const r of await navigator.serviceWorker.getRegistrations()) out[`worker ${new URL(r.scope).pathname}`] = r.active?.state;
		return out;
	});
	const whose = (k) => {
		const folder = /^(?:cache ps-port-|worker )\/ps-recomp\/(try\/)?(port\/)?/.exec(k);
		if (folder) return folder[2] ? names[1] : folder[1] ? names[0] : "normal";
		return names.find((n) => k.startsWith(`opfs ${n}/`) || k.startsWith(`local ${n} `) || k.startsWith(`cache ${n} `)) ?? "normal";
	};
	const by = Object.fromEntries(["normal", ...names].map((n) => [n, {}]));
	for (const [k, v] of Object.entries(all)) by[whose(k)][k] = v;
	return by;
}
function same(a, b, what) {
	const odd = [...new Set([...Object.keys(a), ...Object.keys(b)])].filter((k) => a[k] !== b[k]);
	check(odd.length === 0 && Object.keys(a).length > 0, `${what} (${Object.keys(a).length} things)`, odd.slice(0, 8));
}

// The normal player plays the disc for a while in its own store: test mode
// with convert=1, which an older build has too. Gives what the disc said.
async function normal() {
	const page = await context.newPage();
	await page.goto(`${root}play.html?phone=0&test=1&convert=1&disc=${encodeURIComponent("/save.iso")}&env=PS_FRAMES=400&seconds=60&input=0`);
	await page.waitForFunction(() => /Exited with code/.test(document.getElementById("log").textContent), null, { timeout: 120000 });
	await page.waitForTimeout(500);
	return { page, said: await page.evaluate(() => document.getElementById("log").textContent.match(/save: .*/g)) };
}

const ready = (page) => page.waitForFunction(() => window.crossOriginIsolated && document.getElementById("ph-built").textContent.includes("Built") && document.querySelector("#ph-sel h2").textContent !== "", null, { timeout: 60000 });
async function openTry(at = "try/") {
	const page = await context.newPage();
	await page.goto(html(at));
	await ready(page);
	return page;
}
const tiles = (page) => page.evaluate(() => [...document.querySelectorAll(".ph-item[data-key]")].map((e) => e.dataset.key));
const worker = (page, at) => page.waitForFunction((at) => navigator.serviceWorker.controller?.scriptURL.endsWith(`${at}sw.js`), at, { timeout: 30000 }).then(() => true, () => false);
const playing = (page) => page.waitForSelector("#ph-stage:not([hidden])", { timeout: 240000 });
async function quit(page) {
	await page.tap("#ph-menu-open");
	const load = page.waitForEvent("load");
	await page.tap("#ph-quit");
	await load;
	await ready(page);
}
// The test version plays the save disc: what it said.
async function saves(page, start) {
	await start();
	await playing(page);
	await page.waitForFunction(() => /save: saved/.test(document.getElementById("log").textContent), null, { timeout: 60000 });
	const said = await page.evaluate(() => document.getElementById("log").textContent.match(/save: .*/g));
	await quit(page);
	return said;
}

try {
	// The normal player first: it has its worker, its disc and a save.
	let n = await normal();
	check(n.said?.[0] === "save: none" && n.said[1] === "save: saved 1", "the normal player plays its disc and saves", n.said);
	check(await worker(n.page, "/ps-recomp/"), "and has its own service worker");
	const n1 = (await kept(n.page)).normal;

	// The test version, first load: the normal one's worker covers its folder.
	let page = await openTry();
	check(await worker(page, "/ps-recomp/try/"), "the test version's first load ends with its own service worker");
	check(/^Test version [0-9a-f]{7}\b/.test(await page.locator("#ph-version").textContent()), "it says it is a test version, and its commit", await page.locator("#ph-version").textContent());
	const own = async (p) => new Set(Object.keys((await kept(p)).try).map((k) => /^opfs try\/discs\/([^/]+)/.exec(k)?.[1]).filter(Boolean)).size;
	check((await own(page)) === 0 && !(await tiles(page)).includes("save.iso"), "it sees none of the normal player's discs", await tiles(page));
	check((await page.locator("#ph-count").textContent()) === "1 PS2, 1 PS1", "and offers the two free ones", await page.locator("#ph-count").textContent());
	await page.waitForTimeout(1500); // the shell's fetches
	await page.reload();
	await ready(page);
	check(await worker(page, "/ps-recomp/try/"), "a reload keeps it");
	await page.screenshot({ path: join(work, "try-first.png") });

	// A free game: Play is the one tap.
	const [free, free1] = await tiles(page);
	await page.tap("#ph-go");
	await playing(page);
	check(true, `one tap plays ${free}`);
	await page.waitForTimeout(3000);
	await quit(page);
	check((await tiles(page)).includes(free) && (await own(page)) === 1, "and it is stored", await own(page));
	await page.tap(`[data-key="${free1}"] .ph-tile`);
	await page.tap(`[data-key="${free1}"] .ph-tile`);
	await playing(page);
	check(await page.locator("#ph-stage.ps1").isVisible(), `two taps play ${free1}, with the light controller`);
	await page.waitForTimeout(3000);
	await quit(page);

	// The same disc as the normal player's, by name too.
	let said = await saves(page, async () => {
		await page.setInputFiles("#ph-disc", disc);
		await page.tap("#ph-play");
	});
	check(said[0] === "save: none" && said[1] === "save: saved 1", "the disc's memory card there is a new one", said);
	await page.tap("#ph-saves-open");
	await page.waitForFunction(() => document.getElementById("ph-save-card1").textContent !== "");
	check(/^1 save, last written Today/.test(await page.locator("#ph-save-card1").textContent()), "Saves says when it was written", await page.locator("#ph-save-card1").textContent());
	await page.tap("#ph-saves-close");
	said = await saves(page, async () => {
		await page.tap("#ph-opts-open");
		if (await page.locator("#ph-anew").isVisible()) return page.tap("#ph-anew");
		await page.tap("#ph-opts-close");
		await page.tap("#ph-go");
	});
	check(said[0] === "save: loaded 1" && said[1] === "save: saved 2", "and is kept", said);
	let all = await kept(page);
	same(n1, all.normal, "nothing of the normal player changed while the test version was used");
	const t1 = all.try;

	await n.page.close();
	n = await normal();
	check(n.said?.[0] === "save: loaded 1" && n.said[1] === "save: saved 2", "the normal player goes on from its own save", n.said);
	all = await kept(n.page);
	same(t1, all.try, "nothing of the test version changed meanwhile");
	const n2 = all.normal;

	// Forget in the test version.
	await page.reload();
	await ready(page);
	if ((await page.locator(".ph-item.on").getAttribute("data-key")) !== "save.iso") await page.tap('[data-key="save.iso"] .ph-tile');
	await page.tap("#ph-opts-open");
	await page.tap("#ph-drop");
	await page.tap("#ph-drop-yes");
	await page.waitForFunction(() => !document.querySelector('[data-key="save.iso"]'));
	all = await kept(page);
	check(!Object.keys(all.try).some((k) => k.startsWith("opfs try/discs/save.iso")), "Remove takes the disc out of the test version");
	same(n2, all.normal, "and nothing out of the normal player");

	// Forget in the normal player.
	const t2 = all.try;
	await n.page.goto(`${root}play.html?phone=0`);
	await n.page.waitForSelector("#stored li");
	const listed = await n.page.locator("#stored li").allTextContents();
	check(listed.length === 1 && listed[0].includes("save.iso"), "the normal player lists its own disc alone", listed);
	await n.page.getByRole("button", { name: "Forget" }).click();
	await n.page.waitForFunction(() => document.querySelectorAll("#stored li").length === 0);
	all = await kept(n.page);
	check(!Object.keys(all.normal).some((k) => k.startsWith("opfs discs/")), "Forget takes the disc out of the normal player");
	same(t2, all.try, "and nothing out of the test version");

	// An update of either. A worker takes its new build at a page's load.
	const settled = async (at, commit) => {
		const p = await context.newPage();
		for (let i = 0; i < 20; i++) {
			await p.goto(html(at));
			await p.waitForTimeout(1500);
			const keys = (await p.evaluate(() => caches.keys())).filter((k) => k.startsWith(at.startsWith("try/") ? "ps-port-" : "ps-recomp-"));
			if (keys.length === 1 && keys[0].endsWith(commit)) return p;
		}
		check(false, `the update of /ps-recomp/${at} is taken`, await p.evaluate(() => caches.keys()));
		return p;
	};
	let p = await settled("play.html?phone=0", update("/ps-recomp/"));
	all = await kept(p);
	check(true, "an update of the normal player replaces its own cache alone");
	same(t2, all.try, "and leaves the test version, its cache and its worker");
	const n3 = all.normal;
	p = await settled("try/", update("/ps-recomp/try/"));
	all = await kept(p);
	check(true, "an update of the test version replaces its own cache alone");
	same(n3, all.normal, "and leaves the normal player, its cache and its worker");
	const files = (o) => Object.fromEntries(Object.entries(o).filter(([k]) => k.startsWith("opfs")));
	same(files(t2), files(all.try), "the test version's discs and saves are there after its update");

	// A port's test version, below both.
	if (portDir) {
		const before = all;
		const q = await openTry("try/port/");
		check(await worker(q, "/ps-recomp/try/port/"), "the port's test version has its own service worker");
		check((await tiles(q)).length === 0, `and a store of its own: ${await q.locator("#ph-home h1").textContent()}, ${await q.locator("#ph-count").textContent()}`);
		await q.waitForTimeout(2500);
		await q.screenshot({ path: join(work, "port-first.png") });
		await q.setInputFiles("#ph-disc", disc);
		await q.tap("#ph-play");
		await q.waitForSelector("#ph-problem:not([hidden])", { timeout: 60000 });
		check(/Not this game/.test(await q.locator("#ph-problem").textContent()), "it refuses another disc", await q.locator("#ph-problem").textContent());
		await q.waitForTimeout(1500);
		all = await kept(q);
		same(before.normal, all.normal, "nothing of the normal player changed");
		same(before.try, all.try, "nothing of the other test version changed");
		await q.close();
	}

	// A browser that cannot play is told why.
	const cannot = await context.newPage();
	await cannot.addInitScript(() => Object.defineProperty(window, "crossOriginIsolated", { value: false }));
	await cannot.goto(html("try/"));
	check(await cannot.waitForSelector("#ph-refused:not([hidden])", { timeout: 20000 }).then(() => cannot.locator("#ph-foot button >> visible=true").count()) === 0, "a browser that cannot play is told why, with nothing to press");
	await cannot.close();

	// Each is an app of its own to the browser.
	const ids = [];
	for (const at of ["play.html?phone=0", "try/", ...(portDir ? ["try/port/"] : [])]) {
		const q = await context.newPage();
		await q.goto(html(at));
		await q.waitForTimeout(500);
		const cdp = await context.newCDPSession(q);
		const { url, data } = await cdp.send("Page.getAppManifest");
		const m = data && JSON.parse(data);
		// As a browser makes it: the id against the site, not the folder.
		ids.push(m ? [new URL(m.id, new URL(m.start_url, url).origin).href, m.name] : ["none", "an older build"]);
		await q.close();
	}
	check(new Set(ids.map(([id]) => id)).size === ids.length, `the installed apps are apart: ${ids.map((i) => i.join(" ")).join(", ")}`);

	// No network, and nothing in the browser's own HTTP cache: every page
	// starts, and a stored game plays.
	await (await context.newCDPSession(p)).send("Network.clearBrowserCache");
	for (const q of context.pages().slice(1)) await q.close();
	server.closeAllConnections();
	await new Promise((resolve) => server.close(resolve));
	page = await openTry();
	check((await own(page)) === 2 && (await page.locator("#ph-count").textContent()) === "1 PS2, 1 PS1", "with no network the test version starts, its discs there", await page.locator("#ph-count").textContent());
	check(await page.evaluate(async () => {
		const i = new Image();
		i.src = "free/cover-ps2.jpg";
		await i.decode().catch(() => {});
		return i.naturalWidth > 0;
	}), "and its covers");
	await page.tap(`[data-key="${free}"] .ph-tile`);
	if (await page.locator("#ph-home").isVisible()) await page.tap("#ph-go");
	await playing(page);
	check(true, "and a stored game plays");

	// The library by keyboard, then by a controller.
	const at = (p) => p.evaluate(() => document.querySelector(".ph-item.on")?.dataset.key ?? "disc");
	const front = (p) => p.evaluate(() => ["opts", "saves", "remove"].find((id) => !document.getElementById(`ph-${id}`).hidden) ?? "");
	const caps = (p) => p.evaluate(() => [...document.querySelectorAll("#ph-foot button:not([hidden]) kbd")].map((e) => e.textContent || e.querySelector("svg").getAttribute("class")).join(" "));
	const lib = await context.newPage();
	await lib.addInitScript(() => {
		window.pads = [];
		navigator.getGamepads = () => window.pads;
	});
	await lib.goto(html("try/"));
	await ready(lib);
	const first = await at(lib);
	check((await caps(lib)) === "cro tri squ", "the foot has a touch screen's shapes", await caps(lib));
	await lib.keyboard.press("ArrowRight");
	const next = await at(lib);
	check(next !== first && (await caps(lib)) === "Enter S A", "an arrow key moves on, and the foot has the keys", [first, next, await caps(lib)]);
	await lib.keyboard.press("s");
	const opened = [await front(lib)];
	await lib.keyboard.press("Escape");
	opened.push(await front(lib));
	await lib.keyboard.press("a");
	opened.push(await front(lib));
	await lib.keyboard.press("Escape");
	check(opened.join() === "opts,,saves", "S, A and Escape open and close the panels", opened);
	const press = async (id, b) => {
		for (const down of [true, false]) {
			await lib.evaluate(([id, b, down]) => (window.pads = [{ id, index: 0, connected: true, mapping: "standard", axes: [0, 0, 0, 0], buttons: Array.from({ length: 17 }, (_, i) => ({ pressed: down && i === b, touched: down && i === b, value: down && i === b ? 1 : 0 })) }]), [id, b, down]);
			await lib.waitForTimeout(120);
		}
	};
	const XBOX = "Xbox Wireless Controller (STANDARD GAMEPAD Vendor: 045e Product: 0b13)", SONY = "DualSense Wireless Controller (STANDARD GAMEPAD Vendor: 054c Product: 0ce6)";
	await press(XBOX, 14);
	check((await at(lib)) === first && (await caps(lib)) === "A Y X", "an Xbox pad's d-pad moves back, and the foot has its letters", [await at(lib), await caps(lib)]);
	await press(SONY, 3);
	check((await front(lib)) === "opts" && (await caps(lib)) === "cro tri squ", "a PlayStation pad's Triangle is Options, with its shapes", [await front(lib), await caps(lib)]);
	await press(SONY, 1);
	check((await front(lib)) === "", "and its Circle is Back");
	await press(SONY, 0);
	await playing(lib);
	check(true, "and its Cross plays");
	const off = await context.newPage();
	await off.goto(`${root}play.html?phone=0`);
	check(await off.waitForFunction(() => window.crossOriginIsolated && document.getElementById("sha").textContent.length > 6).then(() => true, () => false), "the normal player starts with no network too");
	if (portDir) {
		const q = await openTry("try/port/");
		check(await q.locator("#ph-discs").isVisible(), "and the port's");
	}
	check(problems.length === 0, `no page errors ${problems.join("; ")}`);
} catch (e) {
	check(false, e.stack);
	for (const [i, p] of context.pages().entries()) await p.screenshot({ path: join(work, `failed-${i}.png`) }).catch(() => {});
}
await context.close();
server.close();
console.log(`${checks - failed} of ${checks} checks pass`);
exit(failed ? 1 : 0);
