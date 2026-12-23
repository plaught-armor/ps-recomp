// The speed page (web/speed) as a phone meets it, in Chromium with
// Playwright: every picture right on SwiftShader, no sideways scroll, the
// copied text, a wrong picture said first, a canvas-less browser without
// WebGPU told so, and the warm test started and stopped.
//     node tests/speed/page.mjs <web/speed/build.sh's out dir> <shots dir>
//         [--frames n] [--scenes a,b]
// The page is served without any headers, in a sandboxed frame, as an
// artifact's is. SwiftShader is a CPU: its times say nothing.
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import { createRequire } from "node:module";
import path from "node:path";

const [dir, shots, ...rest] = process.argv.slice(2);
if (!shots) throw new Error("usage: page.mjs <page dir> <shots dir> [--frames n] [--scenes a,b]");
const opt = (name, or) => (rest.includes(name) ? rest[rest.indexOf(name) + 1] : or);
const frames = opt("--frames", "2"), scenes = opt("--scenes", "");
fs.mkdirSync(shots, { recursive: true });
const TYPES = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css" };
let spoil = false; // hand out a shader with a fault in it
const server = http.createServer((r, a) => {
	const u = new URL(r.url, "http://x");
	if (u.pathname === "/frame") return a.writeHead(200, { "content-type": "text/html" }).end(`<!DOCTYPE html><meta name="viewport" content="width=device-width"><style>body{margin:0}iframe{border:0;width:100vw;height:100vh}</style><iframe sandbox="allow-scripts allow-same-origin" src="/index.html${u.search.replaceAll("&", "&amp;")}"></iframe>`);
	const f = path.join(dir, path.basename(u.pathname));
	if (!fs.existsSync(f)) return a.writeHead(404).end();
	let b = fs.readFileSync(f);
	if (spoil && f.endsWith("shaders.js")) {
		const was = b.toString();
		b = Buffer.from(was.replace("(255 - fog)", "(254 - fog)"));
		if (b.toString() === was) throw new Error("page.mjs: nothing to spoil in the shaders");
	}
	a.writeHead(200, { "content-type": TYPES[path.extname(f)] ?? "application/octet-stream", "cache-control": "no-store" }).end(b);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;
const { chromium } = createRequire(`${execFileSync("npm", ["root", "-g"]).toString().trim()}/`)("playwright");
const browser = await chromium.launch({ args: ["--enable-unsafe-webgpu", "--use-webgpu-adapter=swiftshader", "--enable-unsafe-swiftshader", "--enable-features=Vulkan", "--use-vulkan=swiftshader", "--use-angle=swiftshader"] });
let failed = 0;
const check = (ok, what) => {
	console.log(`${ok ? "ok  " : "FAIL"} ${what}`);
	failed += +!ok;
};

async function open(query, { none = false } = {}) {
	const context = await browser.newContext({ viewport: { width: 360, height: 780 }, deviceScaleFactor: 2, isMobile: true, hasTouch: true });
	const page = await context.newPage();
	const errors = [];
	page.on("pageerror", (e) => errors.push(e.stack));
	page.on("console", (m) => m.type() === "error" && !/favicon/.test(m.location().url) && errors.push(m.text()));
	if (none) await page.addInitScript(() => Object.defineProperty(Navigator.prototype, "gpu", { value: undefined }));
	await page.goto(`${base}/frame?${query}`);
	const f = page.frames()[1];
	await f.waitForSelector("#start");
	return { page, f, errors, context };
}
async function run(p) {
	await p.f.tap("#start");
	for (let said = "", t = Date.now(); ; ) {
		await p.page.waitForTimeout(1000);
		if (await p.f.isVisible("#result")) return;
		const now = await p.f.textContent("#note");
		if (now !== said) console.log(`     ${Math.round((Date.now() - t) / 1000)} s: ${(said = now)}`);
		if (Date.now() - t > 3000000) throw new Error("page.mjs: it never ended");
	}
}
const wide = (p) => p.f.evaluate(() => document.documentElement.scrollWidth - innerWidth);

{
	const p = await open("", { none: true });
	await p.page.waitForTimeout(500);
	check(/could not be tested/.test(await p.f.textContent("#verdict")) && (await p.f.isDisabled("#start")), "without WebGPU it says so");
	check((await wide(p)) <= 0 && p.errors.length === 0, `no sideways scroll, no errors ${p.errors.join(" ")}`);
	await p.page.screenshot({ path: path.join(shots, "none.png") });
	await p.context.close();
}
{
	const p = await open(`frames=${frames}&secs=2&part=6${scenes && `&scenes=${scenes}`}`);
	await p.page.screenshot({ path: path.join(shots, "start.png") });
	await run(p);
	const text = await p.f.textContent("#text");
	console.log(text.replace(/^/gm, "     | "));
	check(!/WRONG|stopped:/.test(text) && /all of them right|every picture was right/.test(text), "every picture is the software GS's");
	check((text.match(/chip ms: 16 rows [\d.]+, 16 squares [\d.]+, 8 rows [\d.]+, 8 squares [\d.]+, 16 all colours [\d.]+$/gm) ?? []).length === (scenes ? scenes.split(",").length : 6), "every way to draw has its time in every scene");
	check((await wide(p)) <= 0, "no sideways scroll");
	await p.page.screenshot({ path: path.join(shots, "result.png") });
	await p.f.evaluate(() => (navigator.clipboard.writeText = async (t) => void (window.copied = t)));
	await p.f.tap("#copy");
	check((await p.f.evaluate(() => window.copied)) === text, "Copy result copies the text shown");
	await p.f.locator("#send").screenshot({ path: path.join(shots, "send.png") });
	await p.f.tap("#heat-go");
	await p.f.waitForFunction(() => document.querySelectorAll("#heat-bars li").length === 2, null, { timeout: 600000 });
	check(/STILL RUNNING/.test(await p.f.textContent("#text")), "the text says a warm test still runs");
	await p.f.tap("#heat-go");
	await p.f.waitForFunction(() => /again/.test(document.getElementById("heat-go").textContent), null, { timeout: 600000 });
	console.log(`     ${await p.f.textContent("#heat-said")}`);
	check(/Warm test/.test(await p.f.textContent("#text")) && !/STILL/.test(await p.f.textContent("#text")), "and keeps it once stopped");
	await p.f.locator("#heat").screenshot({ path: path.join(shots, "heat.png") });
	check(p.errors.length === 0, `no errors ${p.errors.join(" ")}`);
	await p.context.close();
}
{
	spoil = true;
	const p = await open("frames=1&secs=1&scenes=heavy");
	await run(p);
	const verdict = await p.f.textContent("#verdict"), text = await p.f.textContent("#text");
	console.log(`     ${verdict} ${await p.f.textContent("#why")}`);
	check(/came out wrong/.test(verdict) && /WRONG picture.*: frame 1, [1-9]\d* of \d+ pixels/.test(text), "a shader with a fault: a wrong picture is said first, with its pixels");
	await p.page.screenshot({ path: path.join(shots, "wrong.png") });
	await p.context.close();
}
await browser.close();
server.close();
process.exit(failed ? 1 : 0);
