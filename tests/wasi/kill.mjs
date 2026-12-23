// Ends the play page at random moments and checks that its store
// (web/store.js) lost nothing and is whole:
//
//   odin build tests/wasi/kill -collection:ps=. -target:wasi_wasm32 -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table --growable-table --shared-memory --import-memory --export-memory --max-memory=4294967296" -out:<page dir>/kill.wasm
//   node tests/wasi/kill.mjs <page dir> [kills] [seed]
//
// <page dir> is web/build.sh's out dir. It needs the npm package playwright
// (PLAYWRIGHT=<its directory> when it is not found by name) and Linux, whose
// /proc names the browser's processes.
//
// Each round starts tests/wasi/kill in the play Worker, which writes
// settings, two kinds of memory card and save states as play does, waits a
// random time, then sends SIGKILL to the page's process, or every third
// time to the whole browser. The reopened page's store must then hold: each
// file whole, of one round; every write made before the kill; no state
// offered but a whole one that agrees with the cards; and, once one was
// kept, a whole state always. Every other time the run goes on from the
// state. It exits 1 at the first failure, leaving the profile. SIGKILL does
// not cut the power: what the system holds unwritten survives it, so this
// says nothing about a dead battery.
import { spawnSync } from "node:child_process";
import { createServer } from "node:http";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { extname, join, normalize } from "node:path";
import { argv, env, exit, kill } from "node:process";

const { chromium } = createRequire(import.meta.url)(env.PLAYWRIGHT ?? "playwright");

const [pageDir, killsArg = "120", seedArg = "1"] = argv.slice(2);
if (pageDir === undefined) {
	console.error("usage: kill.mjs <page dir> [kills] [seed]");
	exit(2);
}
const KILLS = Number(killsArg);
// A write older than this at the kill has to be there: every one, as the game
// goes on only once the system has it (web/store.js Front).
const DURABLE_MS = 0;

let seed = Number(seedArg) >>> 0;
const random = () => {
	seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
	return seed / 2 ** 32;
};

// ---- the page ----

const PAGE = `<!DOCTYPE html><title>kill</title><script type="module" src="kill-page.js"></script>`;

const PAGE_JS = `
import { AUDIO, CONTROL, PRESENT } from "./layout.js";
window.run = (from, resume) => {
	const control = new SharedArrayBuffer(CONTROL.SIZE);
	const say = new MessageChannel();
	const w = new Worker("play-worker.js", { type: "module" });
	const tell = ({ data: m }) => console.log("@" + JSON.stringify(m.log !== undefined ? { log: m.log } : m));
	w.onmessage = say.port1.onmessage = tell;
	w.onerror = (e) => console.log("@" + JSON.stringify({ error: e.message }));
	w.postMessage({
		wasm: "kill.wasm", args: [String(from)], disc: "kill", keepState: true, resume, stateMs: 2000, page: say.port2,
		urls: [], control, audio: new SharedArrayBuffer(AUDIO.SIZE), present: new SharedArrayBuffer(PRESENT.SIZE),
	}, [say.port2]);
	window.hide = () => Atomics.add(new Int32Array(control), CONTROL.SAVE_WORD, 1);
};
window.check = () => new Promise((resolve) => {
	const w = new Worker("kill-check.js", { type: "module" });
	w.onmessage = ({ data }) => (w.terminate(), resolve(data));
	w.onerror = (e) => resolve({ error: e.message });
});
window.ready = true;
`;

// Reads the store as a new page does, then by itself, with tests/wasi/kill's
// contents known.
const CHECK_JS = `
import { dataFiles, recover, stateOpen, statesList } from "./store.js";
const BLOCK = 8448, STATE_SIZE = 48 << 20, PART = 64 << 10, HEAD = 4096;
const word = (n, i) => {
	let x = (Math.imul(n, 0x9e3779b1) + Math.imul(i, 0x85ebca6b)) >>> 0;
	x = Math.imul(x ^ (x >>> 15), 0x2c1b3c6d) >>> 0;
	return (x ^ (x >>> 13)) >>> 0;
};
// The round of a filled run of bytes, or a text saying what is wrong.
const roundOf = (b) => {
	const w = new Uint32Array(b.buffer, b.byteOffset, b.length >> 2);
	for (let i = 1; i < w.length; i++) if (w[i] !== word(w[0], i)) return "torn at byte " + i * 4 + " of round " + w[0];
	return w[0];
};
const stateRound = (b, n) => {
	for (let at = 0; at < b.length; at += PART) {
		const want = (at / PART) % 3 === 0 ? n : 0;
		const got = roundOf(b.subarray(at, at + PART));
		if (got !== want) return "state of round " + n + ": part at " + at + " is " + got;
	}
	return n;
};
try {
	const t = performance.now();
	const recovered = await recover();
	const recoverMs = Math.round(performance.now() - t);
	const files = new Map(await dataFiles());
	const out = { recovered, recoverMs, files: files.size, tmp: [...files.keys()].filter((p) => p.endsWith(".ps-recomp-tmp")), slots: [], offered: [] };
	const settings = files.get("settings.tsv");
	if (settings) {
		const text = new TextDecoder().decode(settings);
		const n = Number(text.split("\\t")[1]);
		out.settings = text === "round\\t" + n + "\\t" + word(n, 1) + "\\n" ? n : "torn: " + text;
	}
	const card = files.get("discs/kill/cards/slot1.mcd");
	if (card) out.card = card.length === 131072 ? roundOf(card) : "torn: " + card.length + " bytes";
	const image = files.get("discs/kill/cards/memcard0.ps2");
	if (image) {
		out.image = [];
		if (image.length !== 1024 * BLOCK) out.image = "torn: " + image.length + " bytes";
		// Erased blocks were never written.
		else for (let b = 0; b < 1024; b++) {
			const s = image.subarray(b * BLOCK, (b + 1) * BLOCK);
			out.image.push(s.every((x) => x === 0xff) ? 0 : roundOf(s));
		}
	}
	out.list = await statesList();
	for (const { run } of out.list.list) {
		const s = await stateOpen("kill", run, () => {});
		if (s === null) { out.offered.push("offered but does not open"); continue; }
		const b = new Uint8Array(s.size);
		s.get(b);
		s.close();
		out.offered.push(stateRound(b, s.meta.frame));
	}
	const dir = await (await navigator.storage.getDirectory()).getDirectoryHandle("states").then((d) => d.getDirectoryHandle("kill")).catch(() => null);
	if (dir) for await (const h of dir.values()) {
		const f = new Uint8Array(await (await h.getFile()).arrayBuffer());
		if (f.length < HEAD || new DataView(f.buffer).getUint32(0, true) !== 0x54535350) { out.slots.push(null); continue; }
		const meta = JSON.parse(new TextDecoder().decode(f.subarray(16, 16 + new DataView(f.buffer).getUint32(4, true))));
		out.slots.push(f.length === HEAD + STATE_SIZE ? stateRound(f.subarray(HEAD), meta.frame) : "torn: " + f.length + " bytes");
	}
	postMessage(out);
} catch (e) {
	postMessage({ error: e.name + ": " + e.message + " " + e.stack });
}
`;

const TYPES = { ".html": "text/html", ".js": "text/javascript", ".wasm": "application/wasm" };
const OWN = { "/kill.html": PAGE, "/kill-page.js": PAGE_JS, "/kill-check.js": CHECK_JS };
const server = createServer((req, res) => {
	const path = normalize(new URL(req.url, "http://x").pathname);
	let body = OWN[path];
	try {
		body ??= readFileSync(join(pageDir, path));
	} catch {
		res.writeHead(404).end();
		return;
	}
	res.writeHead(200, {
		"Content-Type": TYPES[extname(path)] ?? "application/octet-stream", "Cache-Control": "no-store",
		"Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Embedder-Policy": "require-corp", "Cross-Origin-Resource-Policy": "same-origin",
	}).end(body);
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const base = `http://127.0.0.1:${server.address().port}`;

// ---- the browser ----

const profile = mkdtempSync(join(env.TMPDIR ?? tmpdir(), "ps-recomp-kill-"));

// [pid, parent, command line] of each process.
function processes() {
	const out = [];
	for (const pid of readdirSync("/proc")) {
		if (!/^\d+$/.test(pid)) continue;
		try {
			const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
			out.push([Number(pid), Number(stat.slice(stat.lastIndexOf(")") + 2).split(" ")[1]), readFileSync(`/proc/${pid}/cmdline`, "utf8")]);
		} catch {}
	}
	return out;
}

// This test's browser's processes: the one with its profile, and all below.
function browserProcesses() {
	const all = processes();
	const mine = all.filter(([, , cmd]) => cmd.includes(`--user-data-dir=${profile}`));
	const pids = new Set(mine.map(([pid]) => pid));
	for (let more = true; more;) {
		more = false;
		for (const [pid, parent, cmd] of all) {
			if (pids.has(parent) && !pids.has(pid)) {
				pids.add(pid);
				mine.push([pid, parent, cmd]);
				more = true;
			}
		}
	}
	return mine;
}

let context = null;
let page = null;
// What a save of each kind took of the thread the game runs on, in us.
const took = { card: [], image: [] };
const seen = { wrote: [], states: [], kept: 0, loaded: [], log: [] };

async function open() {
	if (context === null) {
		context = await chromium.launchPersistentContext(profile);
		context.on("close", () => (context = null));
	}
	const old = page;
	page = await context.newPage();
	await old?.close().catch(() => {});
	page.on("console", (m) => {
		const text = m.text();
		if (!text.startsWith("@")) return;
		const v = JSON.parse(text.slice(1));
		if (v.kept) seen.kept++;
		if (v.error || v.unkept || v.continued?.ok === false) seen.log.push(text);
		for (const line of (v.log ?? "").split("\n")) {
			const [what, n, t, card, image] = line.split(" ");
			if (what === "wrote") {
				seen.wrote.push([Number(n), Number(t)]);
				took.card.push(Number(card));
				took.image.push(Number(image));
			}
			else if (what === "state") seen.states.push(Number(n));
			else if (what === "loaded") seen.loaded.push(t === "true");
			else if (line !== "") seen.log.push(line);
		}
	});
	await page.goto(`${base}/kill.html`);
	await page.waitForFunction(() => window.ready === true && crossOriginIsolated);
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function fail(why, got) {
	console.error(`FAIL: ${why}\n${JSON.stringify(got, (k, v) => (k === "image" && Array.isArray(v) ? undefined : v))}\n${seen.log.join("\n")}\nprofile: ${profile}`);
	for (const [pid] of browserProcesses()) try { kill(pid, "SIGKILL"); } catch {}
	exit(1);
}

const word = (n, i) => {
	let x = (Math.imul(n, 0x9e3779b1) + Math.imul(i, 0x85ebca6b)) >>> 0;
	x = Math.imul(x ^ (x >>> 15), 0x2c1b3c6d) >>> 0;
	return (x ^ (x >>> 13)) >>> 0;
};

// ---- the rounds ----

const image = Array(1024).fill(0); // the round each block of the image should be of
const total = { pages: 0, browsers: 0, rounds: 0, recovered: 0, recoverMs: 0, lostMs: 0, lost: 0, cutStates: 0, offered: 0, stale: 0, resumed: 0, kept: 0 };
let from = 0; // the rounds begun before this one's
let imageAt = 0;
let resume = null;
let everKept = false;

await open();
for (let k = 1; k <= KILLS; k++) {
	seen.wrote = [];
	seen.states = [];
	seen.loaded = [];
	seen.kept = 0;
	seen.log = [];
	await page.evaluate(([n, r]) => window.run(n, r), [from, resume]);
	const until = Date.now() + 15000;
	while (seen.wrote.length === 0) {
		if (Date.now() > until) fail("the writer did not start", {});
		await sleep(5);
	}
	await sleep(random() * 5000);
	if (random() < 0.3) await page.evaluate(() => window.hide());
	await sleep(random() * 300);
	const whole = k % 3 === 0;
	const victims = browserProcesses().filter(([, , cmd]) => whole || cmd.includes("--type=renderer")).map(([pid]) => pid);
	if (victims.length === 0) fail("no process to end", {});
	const at = Date.now();
	for (const pid of victims) try { kill(pid, "SIGKILL"); } catch {}
	total[whole ? "browsers" : "pages"]++;
	await sleep(200);
	if (whole) {
		await context?.close().catch(() => {});
		context = null;
		page = null;
		spawnSync("rm", ["-f", ...["Lock", "Cookie", "Socket"].map((s) => join(profile, `Singleton${s}`))]);
	}
	const wrote = seen.wrote;
	const last = wrote.at(-1)[0];
	everKept ||= seen.kept > 0;
	if (resume !== null) {
		if (seen.loaded[0] !== true) fail("the state was not continued", seen.loaded);
		total.resumed++;
	}
	await open();
	const got = await page.evaluate(() => window.check());
	if (got.error) fail(got.error, got);
	const { settings, card } = got;
	if (typeof settings !== "number" || typeof card !== "number" || !Array.isArray(got.image)) fail("a file is torn or gone", got);
	const m = got.image[0];
	for (let n = Math.max(from, imageAt) + 1; n <= m; n++) {
		image[0] = n;
		for (let i = 1; i < 6; i++) image[1 + (word(n, i) % 1023)] = n;
	}
	imageAt = m;
	const wrong = got.image.findIndex((n, b) => n !== image[b]);
	if (wrong >= 0) fail(`the card image's block ${wrong} is ${got.image[wrong]}, not of round ${image[wrong]}`, got);
	if (got.tmp.length > 0) fail("a temporary file is stored", got);
	if (settings < card || card < m || m < settings - 1) fail("the files are not of one moment", got);
	const due = wrote.findLast(([, t]) => t <= at - DURABLE_MS)?.[0] ?? from;
	if (m < due) fail(`round ${due} was written ${at - wrote.find(([n]) => n === due)[1]} ms before the kill; the store has ${m}`, got);
	const lost = wrote.filter(([n]) => n > m);
	if (lost.length > 0) {
		total.lost++;
		total.lostMs = Math.max(total.lostMs, at - lost[0][1]);
	}
	const bad = [...got.offered, ...got.slots].find((s) => typeof s === "string");
	if (bad !== undefined) fail(bad, got);
	// The writer takes a state between rounds, so one that agrees with the
	// cards is of theirs.
	const older = got.offered.find((n) => n !== m);
	if (older !== undefined) fail(`the state of round ${older} is offered beside cards of round ${m}`, got);
	const states = got.slots.filter((s) => s !== null);
	if (everKept && states.length === 0) fail("no whole state is left", got);
	total.cutStates += got.slots.length - states.length;
	total.offered += got.offered.length > 0 ? 1 : 0;
	total.stale += got.list.stale.length;
	total.kept += seen.kept;
	total.rounds += wrote.length;
	total.recovered += got.recovered;
	total.recoverMs = Math.max(total.recoverMs, got.recoverMs);
	from = Math.max(settings, last);
	// A state offered goes with the newest card writes there are.
	resume = k % 2 === 0 ? got.list.list[0]?.run ?? null : null;
	if (k % 10 === 0) console.log(`${k} kills: ${JSON.stringify(total)}`);
}
await context.close();
server.close();
rmSync(profile, { recursive: true, force: true });
console.log(`ok: ${KILLS} kills (${total.pages} of the page's process, ${total.browsers} of the browser), ${total.rounds} rounds written, none written before the kill lost; ${total.recovered} changes made again from the journal; ${total.kept} states kept, ${total.cutStates} cut short and passed over, ${total.resumed} continued`);
for (const [what, us] of Object.entries(took)) {
	us.sort((a, b) => a - b);
	const at = (p) => (us[Math.floor((us.length - 1) * p)] / 1000).toFixed(2);
	console.log(`a save to the ${what} took the game's thread ${at(0.5)} ms (median), ${at(0.99)} ms (99%), ${at(1)} ms (most) of ${us.length}`);
}
exit(0);
