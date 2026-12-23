// A port's web build (docs/porting.md, "On the web") in a browser: builds
// tests/webport/port's page and the disc of our own it is for (disc/), and
// drives the page as a player would. Prints a line a check, exits 1 on a
// failure.
//
//   node tests/webport/run.mjs <work dir> [chromium|webkit]... [--built]
//
// Needs a tree with no changes (a build with changes takes no converted
// code), clang, ld.lld, llvm-objcopy, genisoimage, and for chromium
// playwright, for webkit WebKitGTK's WebKitWebDriver and MiniBrowser on a
// display (xvfb-run). --built takes the page and discs already in the work
// dir. WEB_OPT is web/build.sh's.
//
// Each browser: the port's name, text and options are on the page; the
// other disc is refused where it is seen, and is not stored; the port's own
// is converted before its first run, whose hooks hold on the converted
// executable, on the overlay's function interpreted, and on the same once
// its learned code was loaded mid-run; an option reaches the port. Then a
// page load later, from the stored disc, the option and the port's own file
// are kept, and Forget takes the disc away. A run with no converted code at
// all is the FLAT build's of the port (docs/testing.md).
import { spawn, spawnSync } from "node:child_process";
import { createServer } from "node:http";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, extname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const args = process.argv.slice(2);
const built = args.includes("--built");
const [work, ...names] = args.filter((a) => a !== "--built");
if (!work) {
	console.error("usage: node run.mjs <work dir> [chromium|webkit]... [--built]");
	process.exit(2);
}
const out = resolve(work);
mkdirSync(out, { recursive: true });
const site = join(out, "site");
if (!built) {
	for (const cmd of [[join(here, "disc/build.sh"), join(out, "disc")], [join(here, "../../web/build.sh"), site, join(here, "port")]]) {
		if (spawnSync("sh", cmd, { stdio: ["ignore", "inherit", "inherit"] }).status !== 0) process.exit(1);
	}
}
const DISC = join(out, "disc/port.iso");
const OTHER = join(out, "disc/other.iso");
const WAIT = Number(process.env.WAIT ?? 240) * 1000;

// A static host, with the headers a page needs to be isolated.
const TYPES = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".wasm": "application/wasm", ".txt": "text/plain" };
const server = createServer((req, res) => {
	const name = new URL(req.url, "http://x").pathname.slice(1) || "index.html";
	const path = join(site, name);
	if (!/^[\w.-]+$/.test(name) || !existsSync(path)) return res.writeHead(404).end();
	res.writeHead(200, {
		"Content-Type": TYPES[extname(name)] ?? "application/octet-stream",
		"Cross-Origin-Opener-Policy": "same-origin",
		"Cross-Origin-Embedder-Policy": "require-corp",
	}).end(readFileSync(path));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const URL_ = `http://127.0.0.1:${server.address().port}/`;

let failed = 0;
function check(ok, what) {
	console.log(`${ok ? "ok  " : "FAIL"} ${what}`);
	if (!ok) failed++;
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Each browser: {go, js, pick, shot, close}; js runs a function body.
async function chromium() {
	const require = createRequire(import.meta.url);
	let pw;
	try {
		pw = require("playwright");
	} catch {
		pw = createRequire(join(dirname(process.execPath), "../lib/node_modules/"))("playwright");
	}
	const browser = await pw.chromium.launch();
	const page = await (await browser.newContext()).newPage();
	page.on("pageerror", (e) => check(false, `page error: ${e.message}`));
	return {
		go: () => page.goto(URL_),
		js: (body) => page.evaluate(`(() => { ${body} })()`),
		pick: (path) => page.setInputFiles("#disc", path),
		shot: async (path) => writeFileSync(path, await page.screenshot()),
		close: () => browser.close(),
	};
}
async function webkit() {
	const port = 4400 + (process.pid % 500);
	// WebKitGTK gives a page no SharedArrayBuffer without this.
	const driver = spawn("WebKitWebDriver", [`--port=${port}`], { stdio: "ignore", env: { ...process.env, JSC_useSharedArrayBuffer: "1" } });
	await sleep(1500);
	const rq = async (method, path, body) => {
		const r = await fetch(`http://127.0.0.1:${port}${path}`, { method, body: body && JSON.stringify(body), headers: { "Content-Type": "application/json" } });
		const { value } = await r.json();
		if (!r.ok) throw new Error(`${path}: ${JSON.stringify(value).slice(0, 300)}`);
		return value;
	};
	const binary = process.env.MINIBROWSER ?? "/usr/lib/x86_64-linux-gnu/webkit2gtk-4.1/MiniBrowser";
	const { sessionId } = await rq("POST", "/session", { capabilities: { alwaysMatch: { "webkitgtk:browserOptions": { binary, args: ["--automation"] } } } });
	const s = `/session/${sessionId}`;
	return {
		go: () => rq("POST", `${s}/url`, { url: URL_ }),
		js: (body) => rq("POST", `${s}/execute/sync`, { script: body, args: [] }),
		pick: async (path) => {
			const el = Object.values(await rq("POST", `${s}/element`, { using: "css selector", value: "#disc" }))[0];
			await rq("POST", `${s}/element/${el}/value`, { text: path });
		},
		shot: async (path) => writeFileSync(path, Buffer.from(await rq("GET", `${s}/screenshot`), "base64")),
		close: async () => {
			await rq("DELETE", s).catch(() => {});
			driver.kill();
		},
	};
}

async function drive(name, b) {
	const log = () => b.js("return document.getElementById('log').textContent");
	const until = async (what, cond) => {
		for (const end = Date.now() + WAIT; Date.now() < end; await sleep(500)) if (await cond()) return check(true, `${name}: ${what}`);
		check(false, `${name}: ${what}`);
		const lines = (await log()).split("\n");
		console.log((lines.length > 40 ? [...lines.slice(0, 25), "...", ...lines.slice(-10)] : lines).join("\n"));
	};
	const has = (text) => async () => (await log()).includes(text);
	const start = async () => {
		await until("Start can be pressed", () => b.js("return !document.getElementById('start').disabled"));
		await b.js("document.getElementById('start').click()");
	};
	const clean = async (what) => check(!/webport: FAIL/.test(await log()), `${name}: ${what}`);

	await b.go();
	await until("the page has the port's name", () => b.js("return document.title === 'Test port' && document.querySelector('h1').textContent === 'Test port'"));
	check(await b.js("return document.querySelector('#port-options select').options[0].text === 'As set in the game'"), `${name}: an option is as set in the game at first`);

	await b.pick(OTHER);
	await start();
	await until("the wrong disc is refused on the page", () => b.js("const n = document.getElementById('port-note'); return !n.hidden && n.textContent.includes('TEST-00001') && n.textContent.includes('TEST-00002')"));
	await until("the wrong disc is not kept", () => b.js("return document.getElementById('stored').hidden || document.getElementById('stored').children.length === 0"));
	await b.shot(join(out, `${name}-refused.png`));

	await b.go();
	await until("the page is back", () => b.js("return !!document.querySelector('#port-options select')"));
	await b.js("for (const [s, v] of [[0, '2000'], [1, '1800']]) { const e = document.querySelectorAll('#port-options select')[s]; e.value = v; e.dispatchEvent(new Event('change')); }");
	await b.pick(DISC);
	await start();
	await until("the option reaches the port", has("webport: run 1, extra 2000"));
	await until("the executable's hooks run converted code", async () => /Add through converted[^]*Loop through converted/.test(await log()));
	// Left out of a wasm32 blob, as it switches threads (recomp/r3000
	// switch.odin): hooked all the same, in the interpreter.
	await until("the hook on a function that switches threads runs", has("webport: Change through the interpreter"));
	await until("the overlay's hook runs the interpreter first", has("webport: Twice through the interpreter"));
	await until("the overlay's hook runs learned code after a mid-run load", has("webport: Twice through converted code"));
	await until("the port's patch holds", has("webport: the patch holds"));
	const oks = async () => ((await log()).match(/webport: ok/g) ?? []).length;
	const n = await oks();
	await until("the hooks hold after the load", async () => (await oks()) > n);
	await clean("no wrong result, converted");
	await b.shot(join(out, `${name}-converted.png`));
	// /data is stored by the run's end at the latest.
	await until("the run ends", has("Exited with code 0"));
	await clean("no wrong result to the end");
	writeFileSync(join(out, `${name}-converted.log`), await log());

	await b.go();
	await until("the disc is kept", () => b.js("return document.querySelectorAll('#stored button').length > 0"));
	check(await b.js("return document.querySelector('#port-options select').value === '2000'"), `${name}: the option is kept`);
	await b.js("document.querySelector('#stored button').click()");
	await until("the port's own file is kept", has("webport: run 2, extra 2000"));

	await until("the second run ends", has("Exited with code 0"));
	await b.go();
	await until("the disc is still kept", () => b.js("return document.querySelectorAll('#stored button').length > 0"));
	await b.js("[...document.querySelectorAll('#stored button')].find((x) => x.textContent === 'Forget').click()");
	await until("Forget takes the disc away", () => b.js("return document.getElementById('stored').hidden || document.getElementById('stored').children.length === 0"));
}

for (const [name, open] of Object.entries({ chromium, webkit })) {
	if (names.length && !names.includes(name)) continue;
	const b = await open();
	try {
		await drive(name, b);
	} catch (e) {
		check(false, `${name}: ${e.message}`);
	} finally {
		await b.close();
	}
}
server.close();
console.log(failed ? `webport: ${failed} failed` : "webport: all ok");
process.exit(failed ? 1 : 0);
