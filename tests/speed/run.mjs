// Checks the speed page's converted code under Node (24 or newer, no npm
// packages) or WebKit's jsc, from a build of the page: every program must
// give the interpreter's result, and the checksums tests/speed/main.odin
// holds, before and after the timed runs, which it prints.
//
//   web/speed/build.sh <out dir>
//   node tests/speed/run.mjs <out dir>
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { argv, exit } from "node:process";
import { pathToFileURL } from "node:url";

const dir = resolve(argv[2] ?? ".");
const { load, RUNS, time } = await import(pathToFileURL(`${dir}/code.js`));
const c = await load(readFileSync(`${dir}/speed.wasm`));
console.log(JSON.stringify(c.check));
for (const r of RUNS) {
	const t = time(c, r.run, 1000);
	console.log(`${r.id}: ${(t.rate / 1e6).toFixed(1)} M ${r.unit}/s (first run ${t.firstMs.toFixed(1)} ms)`);
}
const again = c.recheck();
if (!c.check.ok || again !== 0) {
	console.error(`FAIL speed: ${c.check.log} recheck ${again}`);
	exit(1);
}
console.log("ok speed");
