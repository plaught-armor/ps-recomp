// Checks the states the play page keeps to continue from
// (core/state_host.odin, psx/state.odin) on a disc, under Node 24:
//
//   node tests/wasi/state.mjs <play.wasm> <out dir> <disc image> [at] [then]
//
// One run keeps a state at vblank `at` (default 100) and one at `then`
// (200). Another goes on from the first in a process of its own, and keeps
// one at `then` too: the two of `then` have to be the same machine. On a PS1
// disc it compares their bytes. A PS2 state's hold where the machine's
// objects lie in memory, which is not the same in the two runs, so it
// compares the hashes PS_DUMP_HASH writes at each present after the state
// instead, of memory and cycles, and the pictures PS_SHOT takes there at two
// vblanks, which needs PS_HEADLESS=0 and a disc that draws. It exits 1 at a
// difference, or with nothing to compare. The disc is converted first, so
// the runs are the page's; CONVERT=0 leaves it interpreted.
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { argv, env, execPath, exit } from "node:process";

const [wasm, out, disc, atArg = "100", thenArg = "200"] = argv.slice(2);
if (disc === undefined) {
	console.error("usage: state.mjs <play.wasm> <out dir> <disc image> [at] [then]");
	exit(2);
}
const at = Number(atArg), then = Number(thenArg);
const SHOTS = [then - 10, then + 50];
const play = (name, more, frames) => {
	const dir = join(out, name);
	rmSync(dir, { recursive: true, force: true });
	mkdirSync(dir, { recursive: true });
	const r = spawnSync(execPath, [join(import.meta.dirname, "play.mjs"), wasm, dir, disc, String(frames)], {
		env: { PS_DUMP_EVERY: "1", PS_SHOT: SHOTS.join(","), ...env, ...more }, encoding: "utf8", maxBuffer: 1 << 28,
	});
	const said = r.stderr.split("\n").filter((l) => /^(play\.mjs: (state|no state|exit)|state:|native: \d)/.test(l));
	console.log(`${name}: ${said.join("\n  ")}`);
	if (r.status !== 0) {
		console.log(r.stderr.split("\n").slice(-15).join("\n"));
		exit(1);
	}
	return dir;
};
let data = {};
if (env.CONVERT !== "0") data = { PLAY_DATA: join(play("convert", { PLAY_CONVERT: "1" }, 1), "data") };
const file = (name) => join(out, name);
const one = play("one", { ...data, PLAY_STATES: `${at}=${file("a.state")},${then}=${file("b.state")}` }, then + 60);
const two = play("two", { ...data, PLAY_STATE: file("a.state"), PLAY_STATE_AT: String(at), PLAY_STATES: `${then}=${file("c.state")}` }, then + 60);
const b = readFileSync(file("b.state")), c = readFileSync(file("c.state"));
const psx = b.readUInt32LE(0) === 0x31545350;
if (psx) {
	const ranges = [];
	for (let i = 40; i < Math.max(b.length, c.length); i++) {
		if (b[i] === c[i]) continue;
		const last = ranges.at(-1);
		if (last && i - last[1] < 16) last[1] = i;
		else ranges.push([i, i]);
	}
	console.log(ranges.length === 0 ? `the same machine at ${then}: ${b.length} bytes` : `differ in ${ranges.length} places: ${ranges.slice(0, 12).map(([x, y]) => `${x}-${y}`).join(" ")}`);
	const pc = [b, c].map((s) => s.readUInt32LE(32).toString(16));
	console.log(`pc ${pc.join(" and ")}`);
	exit(ranges.length === 0 && pc[0] === pc[1] ? 0 : 1);
}
const hashes = (dir) => new Map(readFileSync(join(dir, "hashes.tsv"), "utf8").trim().split("\n").filter(Boolean).filter((l) => Number(l.split("\t")[1]) > at).map((l) => [l.split("\t").slice(0, 2).join(" "), l]));
const x = hashes(one), y = hashes(two);
const both = [...y.keys()].filter((k) => x.has(k));
const off = both.filter((k) => x.get(k) !== y.get(k));
console.log(`${both.length} hashes (memory, cycles) of the vblanks after the state compared, ${off.length} differ${off.length > 0 ? `, the first at ${off[0]}:\n  ${x.get(off[0])}\n  ${y.get(off[0])}` : ""}`);
if (both.length === 0) console.log("nothing to compare: the disc draws nothing in these vblanks");
const pictures = SHOTS.map((n) => [one, two].map((dir) => {
	const f = join(dir, `shot_${n}.ppm`);
	return existsSync(f) ? readFileSync(f) : null;
}));
const same = pictures.filter(([p, q]) => p !== null && q !== null && p.equals(q)).length;
console.log(`${same} of ${SHOTS.length} pictures the same`);
exit(both.length > 0 && off.length === 0 && same === SHOTS.length ? 0 : 1);
