// A function that the converter cannot compile costs its own native code and
// not the game's, in Chromium: the page converts again without it
// (web/play.js conversion).
//
//   node tests/wasi/convert_left.mjs <page dir> <out dir> <disc image> <entry>[,<entry>]
//
// <page dir> is web/build.sh's out dir with a play.wasm that fails at the
// entries, hex: built as web/build.sh does, with -define:CONVERT_FAIL=0x<entry>
// (and CONVERT_FAIL_2). The disc is played in play.html's test mode, which
// has to end with the entries left, every other function native, and frames
// drawn. PLAYWRIGHT=<its directory>, as for tests/wasi/kill.mjs.
import { spawn } from "node:child_process";
import { mkdirSync, readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { join } from "node:path";
import { argv, env, exit } from "node:process";

const { chromium } = createRequire(import.meta.url)(env.PLAYWRIGHT ?? "playwright");
const [pageDir, out, disc, list] = argv.slice(2);
if (list === undefined) {
	console.error("usage: convert_left.mjs <page dir> <out dir> <disc image> <entry>[,<entry>]");
	exit(2);
}
mkdirSync(out, { recursive: true });
const result = join(out, "convert_left.json");
const server = spawn("python3", [join(import.meta.dirname, "serve.py"), pageDir, result, disc, "--play", "play.wasm", "--convert", "--no-input", "--seconds", env.SECONDS ?? "20", "--port", env.PORT ?? "8796"], { stdio: ["ignore", "pipe", "ignore"] });
const url = await new Promise((resolve, reject) => {
	let text = "";
	server.stdout.on("data", (d) => {
		text += d;
		const m = /http:\S+/.exec(text);
		if (m) resolve(m[0]);
	});
	server.once("exit", () => reject(new Error("serve.py ended")));
});
const ended = new Promise((resolve) => server.once("exit", resolve));
const browser = await chromium.launch();
const page = await browser.newPage();
await page.goto(url);
await ended;
await browser.close();
const r = JSON.parse(readFileSync(result, "utf8"));
const hex = (pc) => pc.toString(16);
const left = (r.convertLeft ?? []).map(hex).sort().join(",");
const want = list.split(",").map((s) => hex(parseInt(s, 16))).sort().join(",");
const native = Number(/native: (\d+) functions/.exec(String(r.log))?.[1] ?? 0);
console.log(`left ${left || "none"}, ${native} native functions, ${r.frames} frames, errors ${JSON.stringify(r.errors)}`);
const ok = left === want && native > 0 && r.frames > 0 && r.errors.length === 0;
console.log(ok ? "ok" : "FAIL");
exit(ok ? 0 : 1);
