// Runs tests/speed under Node on the speed page's own loader
// (web/speed/code.js): every program must give the interpreter's result and
// the checksums main.odin holds, before and after the timed runs, whose
// speeds it prints. A development tool only: Node 22 or newer, no npm
// packages. The build line is in docs/testing.md; web/speed/build.sh builds
// the page, whose speed.wasm it takes too.
//
//   node tests/speed/run.mjs <speed.wasm>
import { copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { argv, exit } from "node:process";
import { fileURLToPath, pathToFileURL } from "node:url";

if (argv.length !== 3) {
	console.error("usage: node tests/speed/run.mjs <speed.wasm>");
	exit(2);
}
// The page has every file in one folder: so here.
const web = fileURLToPath(new URL("../../web/", import.meta.url));
const dir = mkdtempSync(join(tmpdir(), "ps_speed_"));
for (const f of ["speed/code.js", "native.js", "wasi.js"]) copyFileSync(join(web, f), join(dir, f.split("/").at(-1)));
writeFileSync(join(dir, "package.json"), '{"type":"module"}');
const { load, RUNS, time } = await import(pathToFileURL(join(dir, "code.js")));
rmSync(dir, { recursive: true });

const c = await load(readFileSync(argv[2]));
console.log(JSON.stringify(c.check));
for (const r of RUNS) {
	const t = time(c, r.run, 1000);
	console.log(`${r.id}: ${(t.rate / 1e6).toFixed(1)} M ${r.unit}/s after ${t.seconds.toFixed(1)} s`);
}
const wrong = c.recheck();
if (!c.check.ok || wrong !== 0) {
	console.error(`FAIL speed: ${c.check.log} wrong after the timed runs: ${wrong}`);
	exit(1);
}
console.log("ok speed: converted code gives the interpreter's results");
