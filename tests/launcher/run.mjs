// Make the calls tests/launcher wrote of launcher.wasm, and compare every
// answer and every picture's bytes:
//   node tests/launcher/run.mjs launcher.wasm <directory>
import { readFileSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";

const [, , wasm, dir] = process.argv;
const { instance } = await WebAssembly.instantiate(readFileSync(wasm), {});
const m = instance.exports;
const bytes = readFileSync(dir + "/calls.bin");
const TAKES = new Set(["library", "cover", "icon_ps1", "icon_ps2", "font", "settings", "saves", "notice", "panel", "options", "resume", "version", "room", "heading"]);
let size = [0, 0], shots = 0, bad = 0, drawing = 0;

for (const line of readFileSync(dir + "/calls.txt", "utf8").trim().split("\n")) {
	const [name, want, at, n, ...args] = line.split(" ").map((v, i) => (i ? Number(v) : v));
	const data = bytes.subarray(at, at + n);
	if (TAKES.has(name)) {
		const p = m.input(n);
		new Uint8Array(m.memory.buffer, p, n).set(data);
	}
	if (name === "notice") args.push(1);
	const t = performance.now();
	let got;
	try {
		got = m[name](...args) ?? 0;
	} catch (e) {
		const text = Buffer.from(m.memory.buffer, m.fault(), 256);
		console.log(`FAIL ${name}(${args}) picture ${shots}: ${e.message}: ${text.subarray(0, text.indexOf(0))}`);
		process.exit(1);
	}
	if (name === "draw") drawing += performance.now() - t;
	if (name === "size") size = [m.width(), m.height()];
	let same = got === want;
	if (name === "words") same = Buffer.from(m.memory.buffer, got, m.words_len()).equals(data);
	if (name === "place") same = Buffer.from(m.memory.buffer, got, data.length).equals(data);
	if (name === "pad") same = createHash("sha256").update(new Uint8Array(m.memory.buffer, got, args[1] * args[2] * 4)).digest().equals(data);
	if (same && name === "draw") {
		shots++;
		const px = Buffer.from(m.memory.buffer, m.pixels(), size[0] * size[1] * 4);
		const rects = Buffer.from(m.memory.buffer, m.rects(), got * 16);
		same = Buffer.concat([rects, createHash("sha256").update(px).digest()]).equals(data);
		if (!same) {
			const rgb = Buffer.alloc(size[0] * size[1] * 3);
			for (let i = 0; i < size[0] * size[1]; i++) px.copy(rgb, 3 * i, 4 * i, 4 * i + 3);
			writeFileSync(`${dir}/wasm-${String(shots).padStart(3, "0")}.ppm`, Buffer.concat([Buffer.from(`P6\n${size[0]} ${size[1]}\n255\n`), rgb]));
		}
	}
	if (!same && ++bad <= 20) console.log(`FAIL ${name}(${args}) picture ${shots}: ${got}, want ${want}`);
}
console.log(bad ? `launcher: ${bad} differ` : `launcher: ${shots} pictures the same, ${(drawing / shots).toFixed(1)} ms each`);
process.exit(bad ? 1 : 0);
