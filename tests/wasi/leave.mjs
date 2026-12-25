// Leaving the phone's page in the middle of a game, in Chromium: the run is
// held only once its state is kept, and goes on from there after the page
// was ended.
//
//   node tests/wasi/leave.mjs <page dir> <out dir> <disc image>...
//
// <page dir> is web/build.sh's out dir, <disc image> free discs that draw.
// For each, on a page of a phone's size with a finger: it picks the disc,
// plays it, and leaves in one of four ways (hidden; pagehide; the menu
// opened, then hidden while the run is held; hidden while the state before
// is still written), sends SIGKILL to the page's process, opens the page
// again and taps the disc. The game has to go on from the frame it was held
// at. PLAYWRIGHT=<its directory>, as for tests/wasi/kill.mjs.
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { basename, extname, join, normalize } from "node:path";
import { argv, env, exit, kill } from "node:process";

const { chromium } = createRequire(import.meta.url)(env.PLAYWRIGHT ?? "playwright");
const [pageDir, work, ...discs] = argv.slice(2);
if (discs.length === 0) {
	console.error("usage: leave.mjs <page dir> <out dir> <disc image>...");
	exit(2);
}
mkdirSync(work, { recursive: true });
const TYPES = { ".html": "text/html", ".js": "text/javascript", ".wasm": "application/wasm", ".css": "text/css", ".png": "image/png", ".webmanifest": "application/manifest+json" };
const server = createServer((req, res) => {
	const path = normalize(new URL(req.url, "http://x").pathname);
	let body;
	try {
		body = readFileSync(join(pageDir, path));
	} catch {
		res.writeHead(404).end();
		return;
	}
	res.writeHead(200, {
		"Content-Type": TYPES[extname(path)] ?? "application/octet-stream", "Cache-Control": "no-store",
		"Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Embedder-Policy": "require-corp", "Cross-Origin-Resource-Policy": "same-origin",
	}).end(body);
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const base = `http://127.0.0.1:${server.address().port}/play.html`;

let failed = 0, checks = 0;
const check = (ok, what, state) => {
	checks++;
	if (!ok) failed++;
	console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok ? "" : ` ${JSON.stringify(state)}`}`);
};

// The renderer processes below the browser with this profile.
function renderers(profile) {
	const all = [];
	for (const pid of readdirSync("/proc")) {
		if (!/^\d+$/.test(pid)) continue;
		try {
			const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
			all.push([Number(pid), Number(stat.slice(stat.lastIndexOf(")") + 2).split(" ")[1]), readFileSync(`/proc/${pid}/cmdline`, "utf8")]);
		} catch {}
	}
	const mine = new Set(all.filter(([, , cmd]) => cmd.includes(`--user-data-dir=${profile}`)).map(([pid]) => pid));
	for (let n = -1; n !== mine.size;) {
		n = mine.size;
		for (const [pid, parent] of all) if (mine.has(parent)) mine.add(pid);
	}
	return all.filter(([pid, , cmd]) => mine.has(pid) && cmd.includes("--type=renderer")).map(([pid]) => pid);
}

const open = async (context) => {
	const page = await context.newPage();
	// keep: states from the start of a run on, which a player's first 20
	// seconds have none of, and none by the clock.
	await page.goto(`${base}?phone=1&launcher=0&keep=600`);
	await page.waitForFunction(() => window.crossOriginIsolated && document.getElementById("ph-built").textContent.includes("Built"));
	return page;
};
const playing = (page) => page.waitForSelector("#ph-stage:not([hidden])", { timeout: 180000 });
// What the page is told, and the frames shown.
const hide = (how) => {
	if (how === "pagehide") return void dispatchEvent(new Event("pagehide"));
	for (const [k, value] of [["hidden", true], ["visibilityState", "hidden"]]) Object.defineProperty(document, k, { value, configurable: true });
	document.dispatchEvent(new Event("visibilitychange"));
};
const spy = () => {
	// The page's control buffer, taken as the play Worker gets it.
	const post = Worker.prototype.postMessage;
	Worker.prototype.postMessage = function (m, ...rest) {
		if (m?.control && m.keepState) window.control = new Int32Array(m.control);
		return post.call(this, m, ...rest);
	};
};

for (const disc of discs) for (const how of ["hidden", "pagehide", "menu", "busy"]) {
	const name = basename(disc);
	const say = (what) => `${name}, ${how}: ${what}`;
	const profile = mkdtempSync(join(work, "leave-"));
	const context = await chromium.launchPersistentContext(profile, { viewport: { width: 393, height: 852 }, deviceScaleFactor: 2, isMobile: true, hasTouch: true });
	await context.addInitScript(spy);
	let page = await open(context);
	await page.setInputFiles("#ph-disc", disc);
	await page.tap("#ph-play");
	await playing(page);
	await page.waitForTimeout(1500);
	const seen = await page.evaluate(async ([how, hide]) => {
		hide = eval(hide);
		const SAVE = 12, PAUSE = 6, HELD = 7; // web/layout.js CONTROL
		const kept = document.getElementById("kept"), t0 = performance.now(), out = { keptMs: null, heldMs: null };
		const look = new MutationObserver(() => (out.keptMs ??= Math.round(performance.now() - t0)));
		if (how === "busy") {
			Atomics.add(window.control, SAVE, 1); // a state, and at once the next
			await new Promise((r) => setTimeout(r, 40));
		}
		if (how === "menu") {
			document.getElementById("ph-menu-open").click();
			while (!window.control[HELD]) await new Promise((r) => setTimeout(r, 5));
		}
		look.observe(kept, { childList: true, characterData: true, subtree: true });
		hide(how);
		while (performance.now() - t0 < 6000 && (!window.control[HELD] || kept.hidden)) await new Promise((r) => setTimeout(r, 5));
		out.heldMs = Math.round(performance.now() - t0);
		out.held = window.control[HELD] === 1 && window.control[PAUSE] === 1;
		await new Promise((r) => setTimeout(r, how === "menu" ? 0 : 700)); // the state's write
		out.note = document.getElementById("ph-kept").textContent;
		return out;
	}, [how, `(${hide})`]);
	check(seen.held && /Your place is kept/.test(seen.note), say(`held after ${seen.heldMs} ms, its place kept`), seen);
	for (const pid of renderers(profile)) try { kill(pid, "SIGKILL"); } catch {}
	const old = page;
	page = await open(context);
	await old.close().catch(() => {});
	await page.waitForSelector("#ph-continue:not([hidden])");
	const note = await page.locator("#ph-sel-note").textContent();
	const big = await page.locator("#ph-continue b").textContent();
	await page.tap("#ph-opts-open");
	const over = await page.locator("#ph-anew").isVisible();
	await page.tap("#ph-opts-close");
	check(note.startsWith("Kept Today") && big === "Continue" && over, say("the start screen offers Continue and Start over"), { note, big, over });
	if (how === "hidden") await page.screenshot({ path: join(work, `${name}-continue.png`), fullPage: true });
	await page.tap(".ph-tile");
	await playing(page).catch(() => {});
	// A PS2 state is loaded at the vblank after the first picture.
	await page.waitForFunction(() => /Continued from|not be continued/.test(document.getElementById("log").textContent), null, { timeout: 20000 }).catch(() => {});
	const log = await page.evaluate(() => document.getElementById("log").textContent);
	check(/Continued from frame [1-9]/.test(log), say(`${/Continued from frame \d+/.exec(log)?.[0] ?? "not continued"}`), log.slice(-600));
	if (how === "hidden") {
		await page.waitForTimeout(1000);
		await page.screenshot({ path: join(work, `${name}-continued.png`) });
	}
	await context.close();
	rmSync(profile, { recursive: true, force: true });
}
server.close();
console.log(`${checks - failed} of ${checks} checks pass`);
exit(failed ? 1 : 0);
