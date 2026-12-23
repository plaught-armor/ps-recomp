// The WebGPU GS's check of itself (web/gs-gpu-check.js): that its two hashes
// are the software GS's (tests/gs_stream/gs.mjs draws the scenes again), that
// Chromium on SwiftShader passes, and that faults put into the shaders and
// into the pipelines states get of their own are found.
//
//     node tests/gsgpu/check.mjs
//
// Needs Playwright with a Chromium. Exits 1 on any failure.
import fs from "node:fs";
import http from "node:http";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { checkStream, hash, WANT } from "../../web/gs-gpu-check.js";
import { Gs, VRAM_WORDS } from "../gs_stream/gs.mjs";

const require = createRequire(import.meta.url);
const { chromium } = require(process.env.PLAYWRIGHT ?? "/opt/node22/lib/node_modules/playwright");
const web = path.join(path.dirname(fileURLToPath(import.meta.url)), "../../web");

let failed = 0;
const say = (ok, what) => {
	failed += +!ok;
	console.log(`${ok ? "ok  " : "FAIL"} ${what}`);
};

const gs = new Gs(new Uint32Array(VRAM_WORDS));
gs.run(checkStream());
say((await hash(gs.v)) === WANT.memory && (await hash(gs.pics[0].px)) === WANT.picture, "the hashes are the software GS's");

// Each: a shader's file, and its text with a fault.
const FAULTS = {
	"no picture": ["gs-gpu-mem.wgsl", (t) => t.replace(/(fn scanout[^{]*\{)/, "$1\n\tif (true) { return; }")],
	"alpha a bit off": ["gs-gpu-pixel.wgsl", (t) => t.replace("(t.a * a) >> 7u", "(t.a * a) >> 6u")],
};
let fault = null;
const TYPES = { ".js": "text/javascript", ".wgsl": "text/plain" };
const server = http.createServer((q, r) => {
	const name = path.basename(new URL(q.url, "http://x").pathname);
	if (name === "" || name === "page") return r.writeHead(200, { "content-type": "text/html" }).end("<!doctype html>");
	const f = path.join(web, name);
	if (!fs.existsSync(f)) return r.writeHead(404).end();
	let t = fs.readFileSync(f, "utf8");
	if (fault && FAULTS[fault][0] === name) {
		const was = t;
		t = FAULTS[fault][1](t);
		if (t === was) say(false, `${fault}: ${name} has nothing to change`);
	}
	r.writeHead(200, { "content-type": TYPES[path.extname(name)] ?? "text/plain" }).end(t);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const browser = await chromium.launch({ args: ["--enable-unsafe-webgpu", "--use-webgpu-adapter=swiftshader", "--enable-unsafe-swiftshader"] });

async function run(own) {
	const page = await browser.newPage();
	page.on("pageerror", (e) => console.log("page error:", e.message));
	await page.goto(`http://127.0.0.1:${server.address().port}/page`);
	const r = await page.evaluate(async (own) => {
		const { GsGpu } = await import("/gs-gpu.js");
		const { check } = await import("/gs-gpu-check.js");
		const t0 = performance.now();
		const g = await GsGpu.make({ base: location.origin + "/" });
		const t1 = performance.now();
		// A fault in the states' own pipelines alone: their text changed once
		// the others are made.
		if (own) g.shaders = { ...g.shaders, pixel: g.shaders.pixel.replace("(t.rgb * c) >> vec3<u32>(7u)", "(t.rgb * c) >> vec3<u32>(6u)") };
		const why = await check(g).catch((e) => `threw ${e.message}`);
		const t2 = performance.now();
		const left = (await g.readVram()).some((v) => v !== 0);
		return { why, left, own: g.pipes.size, make: Math.round(t1 - t0), check: Math.round(t2 - t1), error: g.error?.message };
	}, own);
	await page.close();
	return r;
}

let r = await run(false);
say(r.why === "" && !r.left && r.own > 0 && !r.error, `SwiftShader draws the scenes right: ${JSON.stringify(r)}`);
for (fault of Object.keys(FAULTS)) {
	r = await run(false);
	say(/came out wrong$/.test(r.why), `${fault}: ${JSON.stringify(r.why)}`);
}
fault = null;
r = await run(true);
say(/own shader$/.test(r.why), `a fault in the own shaders alone: ${JSON.stringify(r.why)}`);
await browser.close();
server.close();
process.exit(failed ? 1 : 0);
