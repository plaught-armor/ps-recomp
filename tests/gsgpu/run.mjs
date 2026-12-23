// The WebGPU GS (web/gs-gpu.js) against the software GS: replays .gss files
// (a recorded command stream with local memory before and after it) in
// Chromium on SwiftShader and compares every word of local memory and every
// pixel of each picture. A CPU emulates the GPU: this proves results, not
// speed.
//
//     node tests/gsgpu/run.mjs <.gss, .gss.gz or dir>... [--only regexp]
//         [--specialize off|sync|async] [--soft] [--tile 16] [--cell 8] [--no-late]
//         [--json out] [--every n] [-v]
//     node tests/gsgpu/run.mjs --worker <.gss>...   through web/gs-gpu-worker.js
//         and its ring, the last picture's canvas in --shot <png>
//     node tests/gsgpu/run.mjs --bench <frames> [--load x]   web/gs-gpu-bench.js
//
// Needs Playwright with a Chromium. Exits 1 on any difference.
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
let playwright;
for (const p of ["playwright", "/opt/node22/lib/node_modules/playwright"]) {
	try {
		playwright = require(p);
		break;
	} catch {}
}
if (!playwright) throw new Error("no playwright");

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.join(here, "../..");
const opts = { specialize: "sync" };
const inputs = [];
let worker = false, bench = 0, shot = null, scale = 1;
let only = /./, json = null, verbose = false, every = 1;
for (let i = 2; i < process.argv.length; i++) {
	const a = process.argv[i];
	if (a === "--only") only = new RegExp(process.argv[++i]);
	else if (a === "--specialize") opts.specialize = process.argv[++i];
	else if (a === "--soft") opts.soft = true;
	else if (a === "--tile") opts.tile = +process.argv[++i];
	else if (a === "--cell") opts.cell = +process.argv[++i];
	else if (a === "--no-late") opts.late = false;
	else if (a === "--json") json = process.argv[++i];
	else if (a === "--every") every = +process.argv[++i];
	else if (a === "--worker") worker = true;
	else if (a === "--no-canvas") opts.noCanvas = true;
	else if (a === "--shot") shot = process.argv[++i];
	else if (a === "--bench") bench = +process.argv[++i];
	else if (a === "--load") scale = +process.argv[++i];
	else if (a === "-v") verbose = true;
	else inputs.push(a);
}
let files = inputs.flatMap((p) => (fs.statSync(p).isDirectory() ? fs.readdirSync(p).filter((f) => /\.gss(\.gz)?$/.test(f)).sort().map((f) => path.join(p, f)) : [p]));
files = files.filter((f) => only.test(path.basename(f))).filter((_, i) => i % every === 0);
if (files.length === 0 && !bench) throw new Error("no .gss files");

const TYPES = { ".js": "text/javascript", ".html": "text/html", ".wgsl": "text/plain" };
const server = http.createServer((q, r) => {
	const u = decodeURIComponent(new URL(q.url, "http://x").pathname);
	const m = /^\/(web|tests\/gsgpu)\/([\w.-]+)$/.exec(u);
	const g = /^\/gss\/(\d+)\//.exec(u);
	const f = g ? files[+g[1]] : m ? path.join(root, m[1], m[2]) : null;
	if (!f || !fs.existsSync(f)) {
		r.writeHead(404).end();
		return;
	}
	r.writeHead(200, { "cross-origin-opener-policy": "same-origin", "cross-origin-embedder-policy": "require-corp", "content-type": TYPES[path.extname(f)] ?? "application/octet-stream" });
	fs.createReadStream(f).pipe(r);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;
// The last three: with SwiftShader alone Chromium loses the device at the
// first frame shown on a canvas.
const browser = await playwright.chromium.launch({ args: ["--enable-unsafe-webgpu", "--use-webgpu-adapter=swiftshader", "--enable-unsafe-swiftshader", "--enable-features=Vulkan", "--use-vulkan=swiftshader", "--use-angle=swiftshader"] });

async function open(start = true) {
	const page = await browser.newPage();
	page.on("console", (m) => console.log("page:", m.text().slice(0, 2000)));
	page.on("pageerror", (e) => console.log("page error:", e.message));
	await page.goto(`${base}/tests/gsgpu/page.html`);
	await page.waitForFunction(() => window.replay);
	const info = start ? await page.evaluate((o) => window.start(o), opts) : null;
	return { page, info };
}

if (bench > 0) {
	const { page } = await open(false);
	console.log(JSON.stringify(await page.evaluate((o) => window.bench(o), { ...opts, frames: bench, load: scale }), null, 1));
	await browser.close();
	process.exit(0);
}
if (worker) {
	let failed = 0;
	for (const [i, f] of files.entries()) {
		const { page } = await open(false);
		const r = await page.evaluate(([u, o]) => window.throughWorker(u, o), [`${base}/gss/${i}/${path.basename(f)}`, opts]);
		const ok = r.bad === 0 && r.consumer === 0;
		failed += +!ok;
		console.log(`${ok ? "ok  " : "FAIL"} ${path.basename(f)} through the Worker: ${JSON.stringify(r)}`);
		if (shot) await page.screenshot({ path: shot });
		await page.close();
	}
	await browser.close();
	process.exit(failed ? 1 : 0);
}

let { page, info } = await open();
console.log("adapter:", JSON.stringify(info));
const classes = {};
const results = [];
for (const [i, f] of files.entries()) {
	const name = path.basename(f).replace(/\.gss(\.gz)?$/, "");
	let r;
	try {
		r = await page.evaluate((u) => window.replay(u), `${base}/gss/${i}/${path.basename(f)}`);
	} catch (e) {
		r = { error: e.message.split("\n")[0], bad: -1, badPics: 0 };
		await page.close();
		({ page, info } = await open());
	}
	const ok = r.bad === 0 && r.badPics === 0;
	const c = (classes[name.split("_")[0]] ??= { files: 0, exact: 0, badWords: 0, changed: 0, maxDiff: 0 });
	c.files++;
	c.exact += +ok;
	if (r.bad > 0) c.badWords += r.bad;
	c.changed += r.changed ?? 0;
	c.maxDiff = Math.max(c.maxDiff, r.maxDiff ?? 0);
	results.push({ name, ok, ...r });
	if (verbose || !ok) {
		const px = r.samples?.map(([w, a, b, g]) => `${w.toString(16)}:${a.toString(16)}>${b.toString(16)}!${g.toString(16)}`).join(" ");
		console.log(`${ok ? "ok  " : "FAIL"} ${name}: ${r.error ?? `${r.bad} of ${r.changed} words, max channel difference ${r.maxDiff}, pictures ${r.pictures - r.badPics}/${r.pictures}, ${Math.round(r.ms)} ms, ${JSON.stringify(r.stats)}`}${ok || !px ? "" : `\n     ${px}`}`);
	}
}
await browser.close();
server.close();
let failed = false;
for (const k in classes) {
	const c = classes[k];
	console.log(`${k}: ${c.exact} of ${c.files} files exact; ${c.badWords} of ${c.changed} changed words differ, max channel difference ${c.maxDiff}`);
	failed ||= c.exact !== c.files;
}
if (json) fs.writeFileSync(json, JSON.stringify({ opts, info, classes, results }, null, 1));
process.exit(failed ? 1 : 0);
