// Plays a PS2 disc on the play page in Chromium (Playwright, SwiftShader)
// with the software GS and with the WebGPU GS, and compares the pictures:
// PS_SHOT's, word for word, from a headless run each, then a screenshot of
// each page, by eye. --lose (with --window) loses the GPU half way, and the
// software GS must take over; --no-webgpu hides WebGPU from the page.
//
//     node tests/gsgpu/play.mjs <page dir> <disc.iso> <out dir>
//         [--shots 60,120,...] [--seconds n] [--mode sw|gpu]... [--lose]
//         [--no-webgpu] [--window] [--specialize off|async] [--later]
//
// --later: the game begins on the software GS, at its own speed, and the
// WebGPU GS takes over once it is ready; shots must come after that, too.
//
// <page dir> is web/build.sh's out dir; on SwiftShader build play.wasm with
// -define:PS_GSS_PATIENCE=600, or a slow frame counts as a lost GPU. Exits 1 when a picture differs or a
// run fails.
import { execFileSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import { createRequire } from "node:module";
import path from "node:path";

const [dir, disc, out, ...rest] = process.argv.slice(2);
if (!out) throw new Error("usage: play.mjs <page dir> <disc.iso> <out dir> [options]");
let shots = "60,120,180,240,300", seconds = 600, modes = [], lose = false, none = false, window_ = false, specialize = "off", later = false;
for (let i = 0; i < rest.length; i++) {
	if (rest[i] === "--shots") shots = rest[++i];
	else if (rest[i] === "--seconds") seconds = +rest[++i];
	else if (rest[i] === "--mode") modes.push(rest[++i]);
	else if (rest[i] === "--specialize") specialize = rest[++i];
	else if (rest[i] === "--no-webgpu") none = true;
	else if (rest[i] === "--lose") lose = true;
	else if (rest[i] === "--later") later = true;
	else if (rest[i] === "--window") window_ = true;
	else throw new Error(`unknown option ${rest[i]}`);
}
if (modes.length === 0) modes = ["sw", "gpu"];
fs.mkdirSync(out, { recursive: true });

const TYPES = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".wasm": "application/wasm", ".wgsl": "text/plain" };
const files = {}; // mode -> name -> bytes
const results = {};
const discName = path.basename(disc);
const server = http.createServer((q, r) => {
	const u = new URL(q.url, "http://x");
	const m = /^\/(sw|gpu)\/(.*)$/.exec(u.pathname);
	if (!m) return r.writeHead(404).end();
	const [, mode, name] = m;
	if (q.method === "POST") {
		const parts = [];
		q.on("data", (b) => parts.push(b));
		q.on("end", () => {
			const b = Buffer.concat(parts);
			if (name === "result") results[mode] = JSON.parse(b);
			else (files[mode] ??= {})[decodeURIComponent(name.replace(/^file\//, ""))] = b;
			r.end("ok");
		});
		return;
	}
	const file = name === `disc/${discName}` ? disc : path.join(dir, path.basename(name));
	if (!fs.existsSync(file)) return r.writeHead(404).end();
	const size = fs.statSync(file).size;
	const head = {
		"content-type": TYPES[path.extname(file)] ?? "application/octet-stream", "accept-ranges": "bytes",
		"cross-origin-opener-policy": "same-origin", "cross-origin-embedder-policy": "require-corp", "cross-origin-resource-policy": "same-origin",
	};
	const range = /^bytes=(\d+)-(\d*)$/.exec(q.headers.range ?? "");
	const from = range ? +range[1] : 0, to = range && range[2] ? Math.min(+range[2], size - 1) : size - 1;
	r.writeHead(range ? 206 : 200, { ...head, "content-length": to - from + 1, ...(range && { "content-range": `bytes ${from}-${to}/${size}` }) });
	if (q.method === "HEAD") return r.end();
	fs.createReadStream(file, { start: from, end: to }).pipe(r);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));

const root = execFileSync("npm", ["root", "-g"]).toString().trim();
const { chromium } = createRequire(root + "/")("playwright");
const browser = await chromium.launch({ args: ["--enable-unsafe-webgpu", "--use-webgpu-adapter=swiftshader", "--enable-unsafe-swiftshader", "--enable-features=Vulkan", "--use-vulkan=swiftshader", "--use-angle=swiftshader"] });

let failed = false;
for (const mode of modes) {
	const page = await browser.newPage({ viewport: { width: 1000, height: 1000 } });
	if (none) await page.addInitScript(() => Object.defineProperty(Navigator.prototype, "gpu", { value: undefined }));
	page.on("pageerror", (e) => console.log(`${mode}: ${e}`));
	const q = new URLSearchParams({ test: "1", store: "url", input: "0", seconds: String(seconds), disc: `disc/${discName}` });
	const last = Math.max(...shots.split(",").map(Number));
	for (const e of window_ ? [] : ["PS_HEADLESS=1", `PS_SHOT=${shots}`, `PS_FRAMES=${last + 1}`]) q.append("env", e);
	if (later) q.append("env", "PS_PACE_FROM=1");
	if (mode === "gpu") {
		q.set("gpu", later ? "later" : "1");
		q.set("gpuopts", JSON.stringify({ specialize }));
		q.set("gpuwait", "300000"); // SwiftShader compiles slowly
	}
	const t = performance.now();
	await page.goto(`http://127.0.0.1:${server.address().port}/${mode}/play.html?${q}`);
	if (window_) {
		const at = seconds * 500;
		await page.waitForTimeout(at);
		await page.screenshot({ path: path.join(out, `${mode}-half.png`), timeout: 300000 });
		if (lose && mode === "gpu") await page.evaluate(() => window.loseGpu());
		await page.waitForTimeout(at - 2000);
		await page.screenshot({ path: path.join(out, `${mode}-end.png`), timeout: 300000 });
	}
	for (let said = performance.now(); !results[mode] && performance.now() - t < seconds * 1000 + (window_ ? 600000 : 60000); ) {
		await page.waitForTimeout(250);
		if (performance.now() - said < 30000) continue;
		said = performance.now();
		const now = await page.evaluate(() => window.testState?.()).catch(() => null);
		if (now) console.log(`${mode}: ${Math.round((said - t) / 1000)} s: ${JSON.stringify(now.gpu?.stats)}, ${now.log.trim().split("\n").pop()}`);
	}
	const r = results[mode];
	if (!r) {
		console.log(`${mode}: no result`);
		failed = true;
		await page.close();
		continue;
	}
	fs.writeFileSync(path.join(out, `${mode}.log`), r.log);
	console.log(`${mode}: ${JSON.stringify({ s: +((performance.now() - t) / 1000).toFixed(1), frames: r.frames, done: r.done?.code, errors: r.errors, gpu: r.gpu })}`);
	if (r.errors.length > 0) failed = true;
	const gone = r.log.includes("the stream's consumer is gone");
	if (mode === "gpu" && gone !== lose) {
		console.log(gone ? "gpu: the consumer was lost, and the software GS drew the rest" : "gpu: the software GS did not take over");
		failed = true;
	}
	if (mode === "gpu" && r.log.includes("gs: WebGPU draws this run") === none) {
		console.log(`gpu: the WebGPU GS ${none ? "drew" : "did not draw"}`);
		failed = true;
	}
	for (const [name, b] of Object.entries(files[mode] ?? {})) if (/\.ppm$/.test(name)) fs.writeFileSync(path.join(out, `${mode}-${path.basename(name)}`), b);
	await page.close();
}
await browser.close();
server.close();

if (!window_ && modes.length === 2) {
	const pick = (m) => Object.entries(files[m] ?? {}).filter(([n]) => /\.ppm$/.test(n)).sort();
	const sw = pick("sw"), hw = new Map(pick("gpu"));
	if (sw.length === 0) {
		console.log("no pictures");
		failed = true;
	}
	for (const [name, a] of sw) {
		const b = hw.get(name);
		let differ = 0, most = 0, lit = 0;
		for (let i = 0; i < a.length; i++) {
			const d = Math.abs(a[i] - (b?.[i] ?? 256));
			differ += +(d > 0);
			most = Math.max(most, d);
			lit += +(a[i] > 0);
		}
		// The PPM's header alone is some 15 bytes.
		if (differ > 0 || a.length !== b?.length || lit < 100) failed = true;
		console.log(`${name}: ${differ} of ${a.length} bytes differ, by at most ${most}; ${lit} not 0${lit < 100 ? " (a black picture proves nothing)" : ""}; ${crypto.createHash("sha256").update(a).digest("hex").slice(0, 12)}`);
	}
}
process.exit(failed ? 1 : 0);
