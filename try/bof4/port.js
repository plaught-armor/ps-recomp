const PORT = {
	"name": "Breath of Fire IV",
	"disc": "the US release, SLUS-01324, as a .cue with its .bin files",
	"about": "Breath of Fire IV with the port's features. Setting > Extras in the camp menu changes them in the game.",
	"options": [
		{ "key": "window.detail", "label": "Detail", "choices": [["1", "As on the PlayStation (fastest)"], ["2", "2x"], ["4", "4x (slowest)"]] },
		{ "key": "window.smooth_motion", "label": "In-between frames (60 fps)", "choices": [["false", "Off (fastest)"], ["true", "On"]] },
		{ "key": "field.encounter_rate", "label": "Random battles", "choices": [["0", "None"], ["0.5", "Half"], ["1", "Normal"], ["2", "Double"]] },
		{ "key": "battle.speed", "label": "Battle speed", "choices": [["1", "Normal"], ["1.5", "1.5x"], ["2", "2x"]] },
		{ "key": "save.autosave", "label": "Autosave to card 2", "choices": [["false", "Off"], ["true", "On"]] }
	]
};
// The page of a port (docs/porting.md, "On the web"): the play page with the
// port's name, a line about it and its options. web/build.sh writes PORT at
// the top of this file: the port's port.json, or null for the player itself,
// where every function here does nothing.
//
// port.json:
//   name       the game's name
//   disc       what disc to pick, in words
//   about      a sentence or two for the page
//   options    a list of {key, label, choices: [[value, label], ...]}: a
//              select each, whose first choice is always "As set in the
//              game". The ones picked go to the run as PS_PORT_SET, one
//              `key=value` a line (play/port.odin port_settings), and are
//              kept in localStorage by the port's name.
import { own } from "./own.js";

export { PORT };

const $ = (id) => document.getElementById(id);
const REFUSED = 3; // play/port.odin PORT_REFUSED
const KEY = PORT && own(`ps-port-options ${PORT.name}`);

function saved() {
	try {
		return JSON.parse(localStorage.getItem(KEY)) ?? {};
	} catch {
		return {};
	}
}

// The environment the options add to a run, {} for none.
export function portEnv() {
	if (!PORT) return {};
	const set = saved();
	const lines = (PORT.options ?? []).filter((o) => o.choices.some(([v]) => v === set[o.key])).map((o) => `${o.key}=${set[o.key]}`);
	return lines.length ? { PS_PORT_SET: lines.join("\n") } : {};
}

// The port's name, text and options on the page, or on the phone's page.
export function portShow(phone) {
	if (!PORT) return;
	document.title = PORT.name;
	const head = document.querySelector(phone ? "#ph-home h1" : "h1");
	head.textContent = PORT.name;
	const box = document.createElement(phone ? "div" : "section"); // a phone's section is a screen
	box.id = "port";
	const line = (text) => {
		const p = document.createElement("p");
		p.textContent = text;
		box.append(p);
		return p;
	};
	if (PORT.about) line(PORT.about);
	line(`Needs your own disc: ${PORT.disc}. This page holds none of the game.`);
	const note = line("");
	note.id = "port-note";
	note.hidden = true;
	note.setAttribute("role", "alert");
	if (PORT.options?.length) {
		const set = saved();
		const list = document.createElement("details");
		if (phone) list.open = true;
		list.id = "port-options";
		const head = document.createElement("summary");
		head.textContent = "Options (from the next start)";
		list.append(head);
		for (const o of PORT.options) {
			const label = document.createElement("label");
			const pick = document.createElement("select");
			pick.name = o.key;
			for (const [value, text] of [["", "As set in the game"], ...o.choices]) pick.add(new Option(text, value));
			pick.value = o.choices.some(([v]) => v === set[o.key]) ? set[o.key] : "";
			pick.addEventListener("change", () => {
				const now = saved();
				if (pick.value === "") delete now[o.key];
				else now[o.key] = pick.value;
				localStorage.setItem(KEY, JSON.stringify(now));
			});
			label.append(o.label, " ", pick);
			list.append(label);
		}
		box.append(list);
	}
	// The phone's page has the options among its own, and says the rest itself.
	if (phone) document.getElementById("ph-more").append(box);
	else head.after(box);
}

// A line of the run's log that is the port's word on the disc, put where it
// is seen: `port: ...` (play/port.odin port_takes).
export function portLog(text) {
	if (!PORT) return;
	const m = /^port: (.+)$/m.exec(text);
	if (!m) return;
	$("port-note").textContent = m[1];
	$("port-note").hidden = false;
}

// Whether a conversion's exit says the disc is not the port's: nothing is
// left to play.
export const portRefused = (code) => PORT !== null && code === REFUSED;
