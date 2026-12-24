// A test version of the player, in a folder of a site beside the normal one
// (web/build.sh WEB_TRY). It keeps its discs and saves apart from the normal
// one's (web/own.js) and adds to the page:
//   - that it is a test version, and its commit;
//   - free games in the library: files in free/, which WEB_FREE gives the
//     build;
//   - the WebGPU GS (web/gs-gpu.js) for PS2 discs, by itself where a check
//     of its pictures passes (web/gs-gpu-trust.js), and its switch.
// TRY is {name, free: [{name, disc, system, serial, cover, files: [{name,
// size}]}]}, disc the file play opens. In the normal player, where TRY is
// null, every function here does nothing. Its page is the phone's on every
// device (web/phone.js).
import { gsGpuStart } from "./gs-gpu-page.js";
import { Trust } from "./gs-gpu-trust.js";
import { own, TRY } from "./own.js";

const KEY = own("graphics"); // "on" or "off"; anything else: automatic
const CHECK = own("graphics-check"); // web/gs-gpu-trust.js's

function saved() {
	try {
		const v = localStorage.getItem(KEY);
		return v === "on" || v === "off" ? v : "auto";
	} catch {
		return "auto";
	}
}

const version = () => fetch("commit.txt").then((r) => (r.ok ? r.text() : "?")).then((t) => t.trim());

// The WebGPU GS for a run (web/gs-gpu-page.js), or null where the switch or
// the disc has none. control: the control buffer; the game does not wait
// for it, or not for long. stallMs: gsGpuStart's, for tests.
export function tryGpu({ screen, control, system, stallMs, log, onState }) {
	if (!TRY) return null;
	const mode = saved();
	if (system === "ps1") says("off", PS1);
	else if (mode === "off") says("off", "the graphics chip is off in Options");
	else return gsGpuStart({ screen, later: control, trust: new Trust(CHECK, version, mode === "on"), stallMs, log, onState: (state, why) => {
		says(state, why);
		onState(state);
	} });
	return null;
}

// Which of the two draws, for the options of a running game.
const DRAWS = {
	making: "Drawn by the processor until the graphics chip is ready.",
	checking: "Drawn by the processor while the graphics chip is checked.",
	drawing: "Drawn by the graphics chip.",
};
const PS1 = "a PS1 disc";
const draws = make("p", { id: "try-draws" });
export let drawing = { state: "off", why: "" };
function says(state, why) {
	drawing = { state, why };
	draws.textContent = DRAWS[state] ?? `Drawn by the processor: ${why}.`;
	draws.hidden = why === PS1; // which has no choice
}

function make(tag, set = {}, ...inner) {
	const e = Object.assign(document.createElement(tag), set);
	e.append(...inner);
	return e;
}

const FOUND = {
	right: "Automatic: this device's graphics chip was checked, its pictures are right, and it draws PS2 discs.",
	wrong: "Automatic: the check failed on this device, so the processor draws PS2 discs.",
	"": "Automatic: the first PS2 disc you play checks the graphics chip's pictures. If they are right it draws, and if not the processor does.",
};

function graphics() {
	const none = !navigator.gpu;
	const pick = make("select", { id: "try-gpu", disabled: none },
		...[["auto", "Automatic"], ["on", "On"], ["off", "Off"]].map(([value, textContent]) => make("option", { value, textContent })));
	pick.value = none ? "off" : saved();
	pick.addEventListener("change", () => {
		try {
			if (pick.value === "auto") localStorage.removeItem(KEY);
			else localStorage.setItem(KEY, pick.value);
		} catch {
			// No storage: it stays automatic.
		}
	});
	return make("div", { id: "try-graphics" }, make("label", { className: "ph-opt" }, make("span", {}, "Graphics chip draws PS2 discs"), pick),
		make("p", {}, none ? "This browser does not have what that needs (WebGPU), so the processor draws." :
			`${FOUND[new Trust(CHECK, version).verdict()]} A game waits at most a few seconds for it, and the processor draws whenever it cannot. Changes count from the next game you start.`));
}

// Reads a free game's files as the pick of a disc would give them;
// said(at, total) in bytes.
export async function fetchGame(game, said, signal) {
	const total = game.files.reduce((n, f) => n + f.size, 0);
	const files = [];
	let at = 0;
	for (const f of game.files) {
		const res = await fetch(`free/${encodeURIComponent(f.name)}`, { signal, cache: "no-cache" }); // not an earlier version
		if (!res.ok) throw new Error(`${f.name}: ${res.status}`);
		const parts = [];
		for (const r = res.body.getReader();;) {
			const { done, value } = await r.read();
			if (done) break;
			parts.push(value);
			at += value.length;
			said(at, total);
		}
		const file = new File(parts, f.name);
		// A page in a file's place, or a file cut short, is no disc.
		if (file.size !== f.size) throw new Error(`${f.name}: ${file.size} bytes came, not ${f.size}`);
		files.push(file);
	}
	return files;
}

// Puts it on the page.
export function tryShow() {
	if (!TRY) return;
	document.getElementById("ph-version").hidden = false;
	document.getElementById("ph-more").prepend(graphics());
	document.getElementById("ph-options").append(draws);
}

export function tryCommit(text) {
	if (!TRY) return;
	const commit = text.split("+").map((c) => c.slice(0, 7)).join("+") + (text.includes("-dirty") ? " with changes" : "");
	document.getElementById("ph-version").textContent = `Test version ${commit}${commit.includes("+") ? "" : ", apart from your normal player"}`;
}
