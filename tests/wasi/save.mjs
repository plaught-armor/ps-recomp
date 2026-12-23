// The memory card's gate: a game saves, the page's process is killed within
// a few frames, and the save is there when the game starts again.
//
//   node tests/wasi/save.mjs <page dir> <work dir> [runs]
//
// It builds tests/wasi/save (a PS1 program that saves through the BIOS) into
// a disc in <work dir>, with mipsel-linux-gnu-gcc and genisoimage. Each run,
// in a browser profile of its own, picks the disc in the play page (the out
// dir of web/build.sh) and presses Start, sends SIGKILL to the page's
// process 0 to 4 frames after the program said it saved, opens the page
// again, plays the stored disc from its start, and takes what the program
// says it loaded. It prints each run, and exits 1 if a save was lost.
// PLAYWRIGHT=<its directory> as for tests/wasi/kill.mjs, which this needs
// nothing else from: it drives any build of the page.
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { extname, join, normalize } from "node:path";
import { argv, env, exit, kill } from "node:process";

const { chromium } = createRequire(import.meta.url)(env.PLAYWRIGHT ?? "playwright");
const [pageDir, work, runsArg = "10"] = argv.slice(2);
if (work === undefined) {
	console.error("usage: save.mjs <page dir> <work dir> [runs]");
	exit(2);
}
const FRAME_MS = 1000 / 60;

// ---- the disc ----

function buildDisc() {
	const at = 0x80010000;
	const root = join(work, "disc");
	mkdirSync(root, { recursive: true });
	const elf = join(work, "save.elf"), bin = join(work, "save.bin"), iso = join(work, "save.iso");
	execFileSync("mipsel-linux-gnu-gcc", ["-march=r3000", "-mabi=32", "-msoft-float", "-mno-abicalls", "-fno-pic", "-G0", "-O1", "-ffreestanding", "-fno-builtin", "-nostdlib", "-static",
		"-Wl,--build-id=none", `-Wl,-Ttext=0x${at.toString(16)}`, "-Wl,-e,main", "-o", elf, join(import.meta.dirname, "save", "save.c")]);
	execFileSync("mipsel-linux-gnu-objcopy", ["-O", "binary", "-R", ".MIPS.abiflags", "-R", ".reginfo", elf, bin]);
	const entry = parseInt(execFileSync("mipsel-linux-gnu-nm", [elf], { encoding: "utf8" }).split("\n").find((l) => l.endsWith(" T main")), 16);
	const text = readFileSync(bin);
	const exe = Buffer.alloc(2048 + Math.ceil(text.length / 2048) * 2048);
	exe.write("PS-X EXE");
	exe.writeUInt32LE(entry, 0x10);
	exe.writeUInt32LE(at, 0x18);
	exe.writeUInt32LE(exe.length - 2048, 0x1c);
	exe.writeUInt32LE(0x801ffff0, 0x30);
	text.copy(exe, 2048);
	writeFileSync(join(root, "SAVE.EXE"), exe);
	writeFileSync(join(root, "SYSTEM.CNF"), "BOOT = cdrom:\\SAVE.EXE;1\r\nTCB = 4\r\nEVENT = 10\r\nSTACK = 801FFFF0\r\n");
	execFileSync("genisoimage", ["-quiet", "-sysid", "PLAYSTATION", "-o", iso, root]);
	return iso;
}

// ---- the browser ----

const TYPES = { ".html": "text/html", ".js": "text/javascript", ".wasm": "application/wasm", ".css": "text/css" };
const server = createServer((req, res) => {
	let body;
	try {
		body = readFileSync(join(pageDir, normalize(new URL(req.url, "http://x").pathname)));
	} catch {
		res.writeHead(404).end();
		return;
	}
	res.writeHead(200, {
		"Content-Type": TYPES[extname(new URL(req.url, "http://x").pathname)] ?? "application/octet-stream", "Cache-Control": "no-store",
		"Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Embedder-Policy": "require-corp", "Cross-Origin-Resource-Policy": "same-origin",
	}).end(body);
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const url = `http://127.0.0.1:${server.address().port}/play.html`;

// The renderer processes below the browser with this profile.
function renderers(profile) {
	const all = [];
	for (const pid of readdirSync("/proc")) {
		if (!/^\d+$/.test(pid)) continue;
		try {
			const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
			all.push([Number(pid), Number(stat.slice(stat.lastIndexOf(")") + 2).split(" ")[1]), readFileSync(`/proc/${pid}/cmdline`, "utf8")]);
		} catch {}
	}
	const mine = new Set(all.filter(([, , cmd]) => cmd.includes(`--user-data-dir=${profile}`)).map(([pid]) => pid));
	for (let n = -1; n !== mine.size;) {
		n = mine.size;
		for (const [pid, parent] of all) if (mine.has(parent)) mine.add(pid);
	}
	return all.filter(([pid, , cmd]) => mine.has(pid) && cmd.includes("--type=renderer")).map(([pid]) => pid);
}

// A page that hands each "save: " line of its log over as it comes.
async function open(context) {
	const page = await context.newPage();
	const said = [];
	const waiting = [];
	await page.exposeFunction("saveSaid", (text) => {
		said.push(text);
		for (const w of waiting.splice(0)) w();
	});
	await page.addInitScript(() => addEventListener("DOMContentLoaded", () => {
		let n = 0;
		const log = document.getElementById("log");
		new MutationObserver(() => {
			const lines = log.textContent.match(/save: .*/g) ?? [];
			for (; n < lines.length; n++) window.saveSaid(lines[n]);
		}).observe(log, { childList: true, characterData: true, subtree: true });
	}));
	await page.goto(url);
	await page.waitForFunction(() => crossOriginIsolated);
	// The first line that match takes.
	page.saveLine = async (match) => {
		const until = Date.now() + 90000;
		for (let i = 0; ; i++) {
			while (i >= said.length) {
				if (Date.now() > until) throw new Error(`no such line; the log: ${await page.evaluate(() => document.getElementById("log").textContent.slice(-1500))}`);
				await Promise.race([new Promise((r) => waiting.push(r)), new Promise((r) => setTimeout(r, 1000))]);
			}
			if (match.test(said[i])) return said[i];
		}
	};
	return page;
}

mkdirSync(work, { recursive: true });
const iso = buildDisc();
const runs = Number(runsArg);
let kept = 0;
for (let k = 0; k < runs; k++) {
	const profile = mkdtempSync(join(work, "profile-"));
	const context = await chromium.launchPersistentContext(profile);
	let page = await open(context);
	await page.setInputFiles("#disc", iso);
	await page.click("#start");
	const before = await page.saveLine(/none|loaded|broken/);
	const saved = await page.saveLine(/saved/);
	const frames = k % 5;
	const t = Date.now();
	if (frames > 0) await new Promise((r) => setTimeout(r, frames * FRAME_MS));
	for (const pid of renderers(profile)) try { kill(pid, "SIGKILL"); } catch {}
	const ms = Date.now() - t;
	const old = page;
	page = await open(context);
	await old.close().catch(() => {});
	await page.locator("#stored button").first().click();
	const after = await page.saveLine(/none|loaded|broken/);
	const ok = saved === "save: saved 1" && after === "save: loaded 1";
	if (ok) kept++;
	console.log(`run ${k + 1}: "${before}", "${saved}", killed ${ms} ms after, then "${after}"${ok ? "" : "  LOST"}`);
	await context.close();
	rmSync(profile, { recursive: true, force: true });
}
server.close();
console.log(`${kept} of ${runs} saves were there after the kill`);
exit(kept === runs ? 0 : 1);
