// A test version of the player, in a folder of a site beside the normal one
// (web/build.sh WEB_TRY). It keeps its discs and saves apart from the normal
// one's (web/own.js) and adds to the page:
//   - that it is a test version, and its commit;
//   - free games in the library: files in free/, which WEB_FREE gives the
//     build;
//   - a switch for the new graphics (?gpu=, web/gs-gpu.js), off at first.
// TRY is {name, free: [{name, disc, system, serial, cover, files: [{name,
// size}]}]}, disc the file play opens. In the normal player, where TRY is
// null, every function here does nothing. Its page is the phone's on every
// device (web/phone.js).
import { own, TRY } from "./own.js";

const KEY = own("graphics"); // "1" or "exact", as ?gpu= takes them; none: off

function saved() {
	try {
		return localStorage.getItem(KEY);
	} catch {
		return null;
	}
}

// What the switch gives a run. A run that continues draws the old way: its
// place holds the old graphics' memory. A PS1 disc has no use for it.
export const tryGpu = (resume, system) => (TRY && !resume && system !== "ps1" && navigator.gpu ? saved() : null);

const make = (tag, set = {}, ...inner) => {
	const e = Object.assign(document.createElement(tag), set);
	e.append(...inner);
	return e;
};

function graphics() {
	const none = !navigator.gpu;
	const now = none ? null : saved();
	const on = make("input", { type: "checkbox", id: "try-gpu", checked: now !== null, disabled: none });
	const exact = make("input", { type: "checkbox", id: "try-exact", checked: now === "exact" });
	const row = (text, input) => make("label", { className: "ph-opt" }, make("span", {}, text), input);
	const more = row("Exact picture, much slower in some games", exact);
	more.hidden = now === null;
	const change = () => {
		more.hidden = !on.checked;
		try {
			if (on.checked) localStorage.setItem(KEY, exact.checked ? "exact" : "1");
			else localStorage.removeItem(KEY);
		} catch {
			// No storage: it stays off.
		}
	};
	on.addEventListener("change", change);
	exact.addEventListener("change", change);
	return make("div", { id: "try-graphics" }, row("New graphics for PS2 discs", on), more,
		make("p", {}, none ? "This browser does not have what they need (WebGPU), so PS2 discs are drawn as before." :
			"The graphics chip draws PS2 discs, not the processor. " +
			"A PS2 game started with them on keeps no place to continue from; saves on its memory card are kept as ever. " +
			"Continue uses the old graphics, and if the new ones cannot start, the old ones draw."));
}

// Reads a free game's files as the pick of a disc would give them;
// said(at, total) in bytes.
export async function fetchGame(game, said, signal) {
	const total = game.files.reduce((n, f) => n + f.size, 0);
	const files = [];
	let at = 0;
	for (const f of game.files) {
		const res = await fetch(`free/${encodeURIComponent(f.name)}`, { signal });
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
}

export function tryCommit(text) {
	if (!TRY) return;
	const commit = text.split("+").map((c) => c.slice(0, 7)).join("+") + (text.includes("-dirty") ? " with changes" : "");
	document.getElementById("ph-version").textContent = `Test version ${commit}${commit.includes("+") ? "" : ", apart from your normal player"}`;
}
