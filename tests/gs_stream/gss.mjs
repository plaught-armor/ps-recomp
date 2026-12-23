// Draws .gss files (docs/gs-stream.md), gzipped or not, with gs.mjs and
// compares local memory and every picture with the file's, word for word:
//   node tests/gs_stream/gss.mjs <file.gss[.gz]>...
import { argv, exit } from "node:process";
import { Gs, VRAM_WORDS } from "./gs.mjs";
import { readGss } from "./gss-read.mjs";

const same = (a, b) => a.length === b.length && Buffer.compare(new Uint8Array(a.buffer, a.byteOffset, a.byteLength), new Uint8Array(b.buffer, b.byteOffset, b.byteLength)) === 0;

let failed = 0;
for (const path of argv.slice(2)) {
	const g = readGss(path);
	const gs = new Gs(g.before.slice());
	gs.run(g.stream);
	const errs = [];
	if (!same(gs.v, g.after)) {
		let n = 0;
		let first = -1;
		for (let i = 0; i < VRAM_WORDS; i++) if (gs.v[i] !== g.after[i] && n++ === 0) first = i;
		errs.push(`${n} words differ, the first ${first.toString(16)}: ${gs.v[first].toString(16)}, want ${g.after[first].toString(16)}`);
	}
	if (gs.pics.length !== g.pics.length) errs.push(`${gs.pics.length} pictures, want ${g.pics.length}`);
	else gs.pics.forEach((q, i) => (q.w !== g.pics[i].w || q.h !== g.pics[i].h || !same(q.px, g.pics[i].px)) && errs.push(`picture ${i} differs`));
	if (errs.length > 0) {
		failed++;
		console.log(`FAIL ${path}: ${errs.join("; ")}`);
	}
}
console.log(`${argv.length - 2 - failed} of ${argv.length - 2} files right`);
exit(failed === 0 ? 0 : 1);
