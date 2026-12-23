// Runs tests built for wasi_wasm32 in Chromium, in a module Worker of a
// cross-origin isolated page, as run.mjs does under Node: a development
// tool, for which Playwright must be installed (PLAYWRIGHT: its directory).
//
//   node tests/vu_bench/page.mjs vu_bench.wasm ...
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT ?? "playwright");
const root = fileURLToPath(new URL("../..", import.meta.url));
const headers = { "Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Embedder-Policy": "require-corp" };
const server = createServer((req, res) => {
	const path = new URL(req.url, "http://x").pathname;
	if (path === "/") {
		res.writeHead(200, { ...headers, "Content-Type": "text/html" }).end("<!doctype html>");
	} else if (/^\/(web|tests\/vu_bench)\/[a-z0-9_-]+\.m?js$/.test(path)) {
		res.writeHead(200, { ...headers, "Content-Type": "text/javascript" }).end(readFileSync(root + path));
	} else {
		res.writeHead(404, headers).end();
	}
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const browser = await chromium.launch();
const page = await browser.newPage();
await page.goto(`http://127.0.0.1:${server.address().port}/`);
let failed = 0;
for (const file of process.argv.slice(2)) {
	const { code, out } = await page.evaluate((b64) => new Promise((done, fail) => {
		const worker = new Worker("/tests/vu_bench/run.mjs", { type: "module" });
		worker.onerror = (e) => fail(new Error(e.message));
		worker.onmessage = (e) => {
			worker.terminate();
			done(e.data);
		};
		const bytes = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
		worker.postMessage(bytes.buffer, [bytes.buffer]);
	}), readFileSync(file).toString("base64"));
	process.stdout.write(out);
	if (code !== 0) failed = 1;
}
await browser.close();
server.close();
process.exitCode = failed;
