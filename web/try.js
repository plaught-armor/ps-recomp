// A test version of the player, in a folder of a site beside the normal one
// (web/build.sh WEB_TRY). It keeps its discs and saves apart from the normal
// one's (web/own.js) and adds to the page:
//   - that it is a test version, and its commit;
//   - free games a tap away: files in free/, which WEB_FREE gives the build;
//   - a switch for the new graphics (?gpu=, web/gs-gpu.js), off at first.
// TRY is {name, free: [{name, note, files: [{name, size}]}]}. In the normal
// player, where TRY is null, every function here does nothing.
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
// place holds the old graphics' memory.
export const tryGpu = (resume) => (TRY && !resume && navigator.gpu ? saved() : null);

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
	const more = make("label", { hidden: now === null }, make("span", {}, "Exact picture, much slower in some games"), exact);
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
	return make("div", { id: "try-graphics" },
		make("label", {}, make("span", {}, "New graphics for PS2 games"), on), more,
		make("p", {}, none ? "This browser does not have what they need (WebGPU), so PS2 games are drawn as before." :
			"PS2 games are drawn by this device's graphics chip, not its processor. " +
			"A game started with them on, PS1 or PS2, keeps no place to continue from; saves on its memory card are kept as ever. " +
			"Continue uses the old graphics. If the new ones cannot start, the old ones draw."));
}

// Reads a free game's files as the pick of a disc would give them;
// said(at, total) in bytes.
async function fetchGame(game, said, signal) {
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

// Puts it on the page, or on the phone's page. free(game, fetchGame) plays a
// free game, on a tap.
export function tryShow(phone, free) {
	if (!TRY) return;
	const line = make("p", { id: "try-version" }, "Test version");
	const box = make("div", { id: "try" });
	if (TRY.free.length) {
		box.append(make("h2", {}, "Play a free game"), make("div", { id: "try-free" }, ...TRY.free.map((game) => {
			const b = make("button", { type: "button" }, make("b", {}, game.name), make("span", {}, game.note));
			b.addEventListener("click", () => free(game, (said, signal) => fetchGame(game, said, signal)));
			return b;
		})));
	}
	box.append(graphics());
	if (phone) {
		document.querySelector("#ph-home header").append(line);
		document.getElementById("ph-pick").after(box);
	} else {
		document.querySelector("h1").after(line);
		document.getElementById("picked").after(box);
	}
}

export function tryCommit(text) {
	if (TRY) document.getElementById("try-version").textContent = `Test version ${text.split("+").map((c) => c.slice(0, 7)).join("+")}${text.includes("-dirty") ? " with changes" : ""}. It keeps its own discs and saves, apart from the normal player's.`;
}
