// A port's web build (docs/porting.md, "On the web") in a browser: builds
// tests/webport/port's page and the disc of our own it is for (disc/), and
// drives the page as a player would. Prints a line a check, exits 1 on a
// failure.
//
//   node tests/webport/run.mjs <work dir> [chromium|webkit]... [--built]
//
// Needs a tree with no changes (a build with changes takes no converted
// code), clang, ld.lld, llvm-objcopy, genisoimage, and for chromium
// playwright, for webkit WebKitGTK's MiniBrowser on a display (xvfb-run; its
// screenshots want ImageMagick's import). --built takes the page and discs already in the work
// dir. WEB_OPT is web/build.sh's.
//
// Each browser: the port's name, text and options are on the page; the
// other disc is refused where it is seen, and is not stored; the port's own
// is converted before its first run, whose hooks hold on the converted
// executable, on the overlay's function interpreted, and on the same once
// its learned code was loaded mid-run; an option reaches the port. Then a
// page load later, from the stored disc, the option and the port's own file
// are kept, and Forget takes the disc away. In Chromium the browser is also
// killed in the middle of a run, which must cost nothing the port wrote, and
// the phone's page shows the port and refuses the other disc. A run with no converted code at
// all is the FLAT build's of the port (docs/testing.md).
import { spawn, spawnSync } from "node:child_process";
import { createServer } from "node:http";
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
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
const ISOLATED = { "Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Embedder-Policy": "require-corp" };
// webkit()'s own paths while it runs: name -> (req, res).
const drives = new Map();
const server = createServer((req, res) => {
	const name = new URL(req.url, "http://x").pathname.slice(1) || "index.html";
	const drive = drives.get(name) ?? (/^cmd-\d+\.js$/.test(name) ? drives.get("cmd-") : undefined);
	if (drive) {
		if (name.endsWith(".js")) res.setHeader("Content-Type", "text/javascript");
		for (const [k, v] of Object.entries(ISOLATED)) res.setHeader(k, v);
		return drive(req, res);
	}
	const path = join(site, name);
	if (!/^[\w.-]+$/.test(name) || !existsSync(path)) return res.writeHead(404).end();
	let body = readFileSync(path);
	if (drives.size && name === "index.html") body = String(body).replace("</body>", '<script type="module" src="drive.js"></script></body>');
	res.writeHead(200, { "Content-Type": TYPES[extname(name)] ?? "application/octet-stream", ...ISOLATED }).end(body);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const URL_ = `http://127.0.0.1:${server.address().port}/`;

let failed = 0;
let skipped = 0;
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
	const profile = join(out, "chromium-profile");
	rmSync(profile, { recursive: true, force: true });
	let browser, page;
	const open = async () => {
		browser = await pw.chromium.launchPersistentContext(profile);
		page = await browser.newPage();
		page.on("pageerror", (e) => check(false, `page error: ${e.message}`));
	};
	await open();
	return {
		go: (query = "") => page.goto(URL_ + query),
		js: (body) => page.evaluate(`(() => { ${body} })()`),
		pick: (path, input = "#disc") => page.setInputFiles(input, path),
		shot: async (path) => writeFileSync(path, await page.screenshot()),
		// The browser dies as a phone ends one, and is opened again.
		kill: async () => {
			const gone = new Promise((r) => browser.once("close", r));
			for (const pid of readdirSync("/proc").filter((n) => /^\d+$/.test(n))) {
				try {
					if (readFileSync(`/proc/${pid}/cmdline`, "utf8").includes(`--user-data-dir=${profile}`)) process.kill(Number(pid), "SIGKILL");
				} catch {}
			}
			await gone;
			await open();
		},
		close: () => browser.close(),
	};
}
// A WebKitWebDriver session is private and has no storage, so this is a
// MiniBrowser with a profile of its own, driven by a script this server adds
// to the page: it asks for /cmd, runs it as a module (the page's CSP allows
// no eval) and posts what it gave.
async function webkit() {
	const home = join(out, "webkit-home");
	rmSync(home, { recursive: true, force: true });
	mkdirSync(home);
	let asked = null; // the page's open /cmd request
	let next = null; // the command for it: {id, body}
	let waiting = null; // its {id, resolve, reject}
	let ids = 0;
	let loads = 0;
	const hand = () => {
		if (!asked || !next) return;
		asked.writeHead(200, { "Content-Type": "text/plain", ...ISOLATED }).end(String(next.id));
		asked = null;
	};
	drives.set("drive.js", (req, res) => {
		loads++;
		res.end(`for (;;) {
			const id = await (await fetch("cmd", { cache: "no-store" })).text();
			let r;
			try { r = { value: await (await import("./cmd-" + id + ".js")).default() }; } catch (e) { r = { error: String(e) }; }
			await fetch("did", { method: "POST", body: JSON.stringify({ id: Number(id), ...r }) });
		}`);
	});
	drives.set("cmd", (req, res) => {
		asked = res;
		hand();
	});
	drives.set("cmd-", (req, res) => {
		const { body } = next;
		next = null;
		res.end(`export default async () => { ${body} }`);
	});
	drives.set("disc.bin", (req, res) => res.end(readFileSync(picked)));
	drives.set("did", (req, res) => {
		let text = "";
		req.on("data", (d) => (text += d)).on("end", () => {
			res.end();
			const r = JSON.parse(text);
			if (r.id !== waiting?.id) return;
			if (r.error) waiting.reject(new Error(r.error));
			else waiting.resolve(r.value);
		});
	});
	let picked = null;
	const js = (body) => new Promise((resolve, reject) => {
		const id = ++ids;
		waiting = { id, resolve, reject };
		next = { id, body };
		setTimeout(() => reject(new Error("the page does not answer")), 60000).unref();
		hand();
	});
	const binary = process.env.MINIBROWSER ?? "/usr/lib/x86_64-linux-gnu/webkit2gtk-4.1/MiniBrowser";
	// WebKitGTK gives a page no SharedArrayBuffer without JSC's option.
	const env = { ...process.env, JSC_useSharedArrayBuffer: "1", HOME: home, XDG_DATA_HOME: `${home}/d`, XDG_CACHE_HOME: `${home}/c`, XDG_CONFIG_HOME: `${home}/g` };
	const features = "--features=+FileSystem,+StorageAPI,+StorageAPIEstimate,+FileSystemWritableStream,+AccessHandle";
	let browser = null;
	return {
		go: async () => {
			const n = loads;
			if (browser) {
				js("setTimeout(() => location.reload(), 100)").catch(() => {});
			} else {
				browser = spawn(binary, [features, URL_], { stdio: "ignore", env });
			}
			for (const end = Date.now() + 60000; loads === n; await sleep(100)) if (Date.now() > end) throw new Error("the page does not load");
		},
		js,
		pick: (path) => {
			picked = path;
			return js(`const b = await (await fetch("disc.bin", { cache: "no-store" })).blob();
				const t = new DataTransfer(); t.items.add(new File([b], ${JSON.stringify(path.split("/").at(-1))}));
				const i = document.getElementById("disc"); i.files = t.files; i.dispatchEvent(new Event("change", { bubbles: true }));`);
		},
		shot: async (path) => {
			spawnSync("import", ["-window", "root", path], { stdio: "ignore" });
		},
		close: async () => {
			browser?.kill();
			drives.clear();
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
	if ((await log()).includes("The disc is not stored")) {
		// No synchronous file handles (WebKitGTK 2.52 on Linux has none that
		// work): nowhere to keep converted code, so the run is interpreted.
		await until("the hooks hold, interpreted", has("webport: ok 360"));
		await clean("no wrong result, interpreted");
		await b.shot(join(out, `${name}-interpreted.png`));
		skipped++;
		console.log(`skip ${name}: it cannot store a disc here, so converted code, the mid-run load and what is kept are not checked`);
		return;
	}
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
	check(await b.js("return document.getElementById('kept').hidden"), `${name}: no state is kept`);
	if (b.kill) {
		await b.go();
		await until("the disc is there for a third run", () => b.js("return document.querySelectorAll('#stored button').length > 0"));
		await b.js("document.querySelector('#stored button').click()");
		await until("a third run starts", has("webport: run 3"));
		await sleep(3000);
		await b.kill();
		await b.go("?phone=1&launcher=0");
		await until("the phone's page has the port's name and options", () => b.js("return document.querySelector('#ph-home h1').textContent === 'Test port' && !!document.querySelector('#ph-opts #port-options select')"));
		await b.shot(join(out, `${name}-phone.png`));
		check(await b.js("return document.getElementById('ph-continue').hidden"), `${name}: nothing to continue from`);
		await b.pick(OTHER, "#ph-disc");
		await until("a picked disc can be played", () => b.js("return !document.getElementById('ph-chosen').hidden"));
		await b.js("document.getElementById('ph-play').click()");
		await until("the wrong disc is refused on the phone's page", () => b.js("const n = document.getElementById('ph-problem'); return n.checkVisibility() && n.textContent.includes('TEST-00001') && n.textContent.includes('TEST-00002')"));
		await b.shot(join(out, `${name}-phone-refused.png`));
		// The same drawn by the launcher, and there to stay.
		await b.go("?phone=1");
		const says = (t) => `return [...document.querySelectorAll('#ph-list > *')].some((e) => e.textContent.includes('${t}'))`;
		await until("the launcher draws the phone's page", () => b.js(says("Insert a disc")));
		await b.pick(OTHER, "#ph-disc");
		// Its own Play, by its Cancel: the library has one until it is drawn.
		await until("a picked disc can be played there", () => b.js("return [...document.querySelectorAll('#ph-list button')].some((e) => e.textContent === 'Cancel') && !document.getElementById('ph-chosen').hidden"));
		await b.js("[...document.querySelectorAll('#ph-list button')].find((e) => e.textContent === 'Play').click()");
		await until("the wrong disc is refused there", () => b.js(says("TEST-00002")));
		await sleep(2000);
		check(await b.js(says("TEST-00002")), `${name}: and the page goes on saying so`);
		await b.go();
		await until("only the port's own disc is kept", () => b.js("const t = [...document.querySelectorAll('#stored button')].map((x) => x.textContent); return t.length === 2 && t[0].includes('port.iso')"));
		await b.js("document.querySelector('#stored button').click()");
		await until("what the killed run wrote is kept", has("webport: run 4"));
	}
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
console.log(failed ? `webport: ${failed} failed` : skipped ? "webport: ok, with checks skipped" : "webport: all ok");
process.exit(failed ? 1 : 0);
