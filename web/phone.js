// The phone's page, in place of play.html's own when the main pointer is a
// finger (isPhone; ?phone=1 or 0 says so for a test), and on any device in a
// test version (web/try.js): a library of the stored discs, the play stage
// with the touch pad (web/pad.js), and a menu. The library is the app
// launcher's (docs/launcher.md): a case for each game on a grey gradient,
// the one selected glowing and its name at the top. A tap selects, a second
// one, or Play, starts; arrow keys and a controller do the same (act). play.js runs the disc as ever and calls in here where the two
// differ (attach has what this page calls in play.js).
//
// A disc is stored first (web/disc-worker.js), with its progress, then
// played as a stored one, so its first run is converted too. A disc with a
// state to continue from (web/store.js statesList) goes on from it, and Start
// over is a button of its own.
//
// What a phone's browser does to a page, and what this does about it:
//   - it hides the page (another app, the lock button): the run is held
//     (CONTROL.PAUSE_WORD) once its state is kept (web/state.js mayHold),
//     as the page may be ended there, and the sound suspended until Resume;
//   - it starts sound only from a tap, and stops it for a call: contexts
//     are made on the tap on Play, and every later tap resumes one that
//     stopped;
//   - it dims the screen: a wake lock while a game runs or is made ready;
//   - a swipe from the edge goes back a page: an entry of our own is on the
//     history, so it opens the menu instead;
//   - it drops the WebGL context of a hidden page: the picture is set up
//     again.
import { cueFiles, discInfo } from "./disc-info.js";
import { CONTROL, EV } from "./layout.js";
import { own, TRY } from "./own.js";
import { DEVICE, line, loadLauncher, PAD_ROOM } from "./launcher.js";
import { B, FACE, shape, TouchPad } from "./pad.js";
import { PORT } from "./port.js";
import { Rate } from "./rate.js";
import { cardSaves, forget, storedFiles, storedNames, storeRoom } from "./readers.js";
import { fetchGame } from "./try.js";

const $ = (id) => document.getElementById(`ph-${id}`);
const UA = navigator.userAgent;
const ANDROID = /Android/.test(UA);
const IOS = /iPhone|iPad|iPod/.test(UA) || (/Macintosh/.test(UA) && navigator.maxTouchPoints > 1);
const RATES = [48000, 44100]; // what the consoles' sound runs at (core/audio.odin)
const QUIT_MS = 10000; // how long Quit waits for the run to store its data

export const isPhone = (params) => {
	const asked = params.get("phone");
	if (asked !== null) return asked !== "0";
	return navigator.maxTouchPoints > 0 && matchMedia("(pointer: coarse)").matches;
};

const installed = () => navigator.standalone === true || matchMedia("(display-mode: standalone), (display-mode: fullscreen)").matches;

// ---- what is kept: a note on each disc, and the page's settings ----

function load(key, or) {
	try {
		return { ...or, ...JSON.parse(localStorage.getItem(key) ?? "{}") };
	} catch {
		return { ...or };
	}
}
function keep(key, value) {
	try {
		localStorage.setItem(key, JSON.stringify(value));
	} catch {
		// No storage: kept as long as the page.
	}
}
const DISCS = own("ps-recomp-discs"); // name -> {size, played: ms, system, serial, saved: ms, dir}
const PLAIN = own("ps-recomp-plain"); // of the tab: the launcher's module broke
const SETTINGS = own("ps-recomp-phone");
const INSERT = "+insert", CONTINUE = "+continue"; // not files' names
const THUMBS = own("disc-pictures"); // Cache Storage; web/sw.js removes only its builds'

// ---- plain words ----

// A disc's title: its file's name without its tags, (USA) and such.
const title = (name) => {
	const plain = name.replace(/\.(iso|bin|cue|img)$/i, "").replace(/_/g, " ");
	return freeGame(name)?.name ?? (plain.replace(/\s*\([^)]*\)/g, "").trim() || plain);
};
const freeGame = (name) => TRY?.free.find((g) => g.disc === name);
const SYSTEM = { ps1: "PS1 disc", ps2: "PS2 disc" };
// A time as a player says it.
const when = (time) => {
	const d = new Date(time), days = Math.round((new Date().setHours(0, 0, 0, 0) - new Date(time).setHours(0, 0, 0, 0)) / 864e5);
	const at = d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
	return days === 0 ? `Today, ${at}` : days === 1 ? `Yesterday, ${at}` : `${d.toLocaleDateString()}, ${at}`;
};
const gigs = (n) => (n === 0 ? "0 MB" : n >= 1e9 ? `${(n / 1e9).toFixed(1)} GB` : `${Math.max(1, Math.round(n / 1e6))} MB`);
const span = (s) => (s < 60 ? `${Math.max(1, Math.round(s))} s` : `${Math.round(s / 60)} min`);

// What went wrong, for a player, from an error's text or a run's last lines.
// Exported for the test.
export function plain(raw) {
	const has = (re) => re.test(raw);
	if (has(/another tab|NoModificationAllowed/i)) return "This disc is open in another tab. Close that tab, then try again.";
	if (has(/Quota|no space|disk full/i)) return "There is not enough free space for this. Remove a disc you no longer play, or free some space on the phone.";
	if (has(/is not a disc image|has no executable/i)) return "This file is not a PS1 or PS2 game disc. Pick the .iso, or the .cue together with its .bin files.";
	if (has(/NotReadable|NotFoundError|could not be read/i)) return "The file could not be read. If it is in a cloud drive, download it to the phone first, then pick it again.";
	if (has(/out of memory|cannot allocate|Out of bounds memory|memory limit|RangeError/i)) return "The phone ran out of memory. Close other apps and tabs, then try again.";
	if (has(/native code would not load/)) return "The copy made ready for this phone did not start. Play the disc again: it then runs without that copy.";
	if (has(/WebGL2/i)) return "This browser cannot draw the picture (it has no WebGL 2). Update the phone's software, then try again.";
	if (has(/CompileError|LinkError|failed to load|Failed to fetch|Load failed/i)) return "Part of the player did not load. Check the connection, then try again.";
	return "The game stopped because of a problem in the player. A report helps to fix it.";
}

// Why a pick cannot be played, or "" when it can.
async function pickProblem(files, img) {
	const packed = files.find((f) => /\.(zip|7z|rar|gz|cso|chd|pbp|ecm)$/i.test(f.name));
	if (packed) return `${packed.name} is a packed file. Unpack it first, then pick the .iso, or the .cue and .bin files, inside.`;
	if (!img) return "Pick one .iso or .bin file, or a .cue file together with its .bin files.";
	if (img.size === 0) return `${img.name} is empty.`;
	if (/\.cue$/i.test(img.name)) {
		const text = await img.text();
		const missing = cueFiles(text).filter((n) => !files.some((f) => f.name.toLowerCase() === n.toLowerCase()));
		if (missing.length) return `This .cue file also needs ${missing.join(", ")}. Pick them all together: touch and hold one file, then tap the others.`;
	}
	return "";
}

// The keys, as the player's own for a PS2 disc (docs/controls.md) and those
// any page has, and a standard controller's buttons (web/pad.js B).
const KEYS = {
	ArrowUp: "up", ArrowDown: "down", ArrowLeft: "left", ArrowRight: "right",
	Enter: "cross", Space: "cross", KeyZ: "cross", Escape: "circle", Backspace: "circle", KeyX: "circle", KeyS: "triangle", KeyA: "square", PageUp: "last", PageDown: "next",
};
const PAD_ACTS = [[B.SOUTH, "cross"], [B.EAST, "circle"], [B.WEST, "square"], [B.NORTH, "triangle"], [B.UP, "up"], [B.DOWN, "down"], [B.LEFT, "left"], [B.RIGHT, "right"], [B.L2, "last"], [B.R2, "next"], [16, "menu"]];

// What the foot's three buttons are on each device: the shapes of cross,
// triangle and square, letters by their place, or keys.
const SHAPES = [B.SOUTH, B.NORTH, B.WEST].map((b) => FACE.find((f) => f.button === b));
const CAPS = { xbox: ["A", "Y", "X"], nintendo: ["B", "X", "Y"], keys: ["Enter", "S", "A"] };

// The room shown while a game is made ready: cubes of glass.
const CUBES = [[0, 0, 0, 120, 22, 38], [-120, -150, -160, 70, 50, 12], [130, -110, -240, 84, 12, 60], [-130, 130, -120, 58, 35, 70], [120, 150, -60, 64, 60, 25], [10, -230, -320, 90, 20, 20], [-30, 240, -300, 76, 70, 50]];
function room() {
	$("room").replaceChildren(...CUBES.map(([x, y, z, size, a, b], i) => {
		const cube = document.createElement("div");
		cube.className = "ph-cube";
		for (const [k, v] of Object.entries({ "--s": `${size}px`, "--at": `translate3d(${x - size / 2}px, ${y - size / 2}px, ${z}px)`, "--a": `${a}deg`, "--b": `${b}deg`, "--t": `${14 + i * 3}s` })) cube.style.setProperty(k, v);
		for (const turn of ["", "rotateY(90deg)", "rotateY(180deg)", "rotateY(-90deg)", "rotateX(90deg)", "rotateX(-90deg)"]) {
			const side = document.createElement("i");
			side.style.transform = `${turn} translateZ(${size / 2}px)`;
			cube.append(side);
		}
		return cube;
	}));
}

export class Phone {
	// touch: the main pointer is a finger, so the touch pad is shown.
	constructor(touch) {
		this.touch = touch;
		// The launcher's own drawing (web/launcher.js), null for this page's
		// HTML: it waits, unseen, until one of them is known.
		this.face = null;
		$("home").parentNode.classList.add("wait");
		this.facing = new URLSearchParams(location.search).get("launcher") === "0" || sessionStorage.getItem(PLAIN) ? Promise.resolve(null) :
			loadLauncher({ touch, used: (d) => this.used(d), command: (c) => this.asked(c), stepped: (open) => this.stepped(open), failed: (e) => this.plain(e) });
		this.settings = load(SETTINGS, { full: ANDROID, turn: "auto", loud: false, speed: false, noHint: false });
		this.host = null; // attach's
		this.state = "home"; // home, busy, play or ended
		this.paused = false;
		this.oldKept = new Set(); // free games played on in an earlier version
		this.pauses = []; // [from, to] of each, to null while it lasts
		this.quitting = false;
		this.busy = null; // the work shown: {stop}
		this.disc = null; // the running stored disc's name
		this.rate = new Rate();
		this.fast = false; // the game is fast-forwarded
		this.keeps = false; // the run keeps its place (play.js start)
		this.system = null; // the running disc's console: "ps1", "ps2" or null
		this.items = []; // the library: {key, name (null: Insert a disc), free}
		this.sel = null; // the selected one's key, or CONTINUE
		this.held = new Map(); // a controller's controls held -> when they act again
		this.files = null; // the pick waiting for Play
		this.contexts = null; // made on a tap, not used yet
		this.context = null; // the game's AudioContext
		this.discs = 0; // how many are stored
		this.stores = false; // discs can be kept here
		this.states = new Map(); // disc -> its newest state {run, time}
		this.stale = []; // discs whose memory card is newer than their state
		this.anew = false; // the state to continue from was not to be had
		this.copied = false; // the disc was copied in this load of the page
		this.drew = false; // the game has shown a picture
		this.quiet = 0; // when the game's sound was first seen stopped, ms
		this.lock = null; // the screen wake lock
		this.install = null; // Android's install prompt
		document.body.classList.add("phone");
		document.documentElement.classList.add("phone");
		document.getElementById("phone").hidden = false;
		$("silent").hidden = !IOS;
		room();
		this.pad = new TouchPad($("pad"), {
			onchange: () => this.host?.touchChanged(),
			picture: () => this.arrange(),
		});
		this.pad.onanalog = () => Atomics.add(this.host.ctl, CONTROL.ANALOG_WORD, 1);
		this.wire();
		this.applyLoud();
		this.hint();
	}

	// host: play.js's {ctl, pushEvent, touchChanged, playStored, playFiles,
	// loadStates, ago, image, canStore, saveReport, sendDialog, hasGamedata, log, capture,
	// redraw}. The page is isolated and can play.
	attach(host) {
		this.host = host;
		// The dialog, the log and the build are the page's own, shown here.
		document.getElementById("phone").append(document.getElementById("send-dialog"));
		$("log").append(document.getElementById("log"));
		$("built").append(...document.getElementById("commit").childNodes);
		this.facing.then((face) => {
			this.face = face;
			this.known();
			if (this.state === "home") this.home(); // a test's run may have begun
		});
	}

	// The page is drawn by the launcher's module, or by its own HTML.
	known() {
		const root = $("home").parentNode;
		root.classList.remove("wait");
		root.classList.add(this.face ? "face" : "html");
		if (!this.face) return;
		// Help and the options of the build are panels of their own there.
		$("about").querySelector(".ph-sheet > div").append(...$("help").querySelectorAll("p"), $("built"));
		$("extra").querySelector(".ph-sheet > div").append($("more"));
		$("extra").querySelector("h2").textContent = PORT ? "Game options" : "Graphics";
		$("app").querySelector(".ph-sheet > div").append($("hint-text"), $("install"));
		$("app").querySelector("h2").textContent = $("hint-title").textContent;
		for (const id of ["about", "extra", "app"]) $(`${id}-close`).addEventListener("click", () => this.shut());
		this.face.m.device(DEVICE[this.device] ?? 0);
		this.pad.drawn(this.face);
		// What the page shows and hides, the module's picture follows.
		const see = new MutationObserver(() => this.sync());
		for (const e of root.children) if (e.tagName === "SECTION") see.observe(e, { attributes: true, attributeFilter: ["hidden"] });
		this.sync();
	}

	sync() {
		const p = this.front(), f = this.face, over = this.state === "play" || this.state === "ended";
		if (!p) f.close();
		else if (f.sheet !== p.firstElementChild) f.panel(p.firstElementChild, over);
		if (this.state !== "busy") f.room(null);
		f.show(p !== null || !over);
	}

	// The module broke: the page starts again with its own library, until its
	// tab is closed. The game's place was kept when it was paused.
	plain(e) {
		console.error("launcher.wasm:", e);
		sessionStorage.setItem(PLAIN, "1");
		location.reload();
	}

	// After each press in the module; open: it shows a panel, which the
	// browser's Back closes too.
	stepped(open) {
		if (this.state === "home" && open && !history.state?.panel) history.pushState({ panel: 1 }, "");
	}

	// What the module asks for, of the game chosen in it.
	asked(command) {
		if (this.state === "home") this.sel = this.face.key() ?? INSERT;
		if (command === "launch") this.play();
		else if (command === "restart") this.play(true);
		else if (command === "add") this.insert();
		else if (command === "remove") this.remove();
		else if (command === "continue") $("continue").click();
		else if (command === "saves") this.savesLines();
		else if (command === "closed") this.back();
	}

	// Back, in a panel of the page's own.
	back() {
		if (this.front() === $("menu")) $("resume").click();
		else this.shut();
	}

	// The library as the module takes it: a free game's cover is the page's.
	shelf() {
		const f = this.face, last = $("continue");
		f.library(this.items.slice(0, -1).map(({ name, stored }) => {
			const free = freeGame(name), info = this.about(name), state = this.states.get(name);
			return {
				key: name, title: title(name), system: this.systemOf(name) ?? "", serial: free?.serial ?? info.serial ?? "",
				note: state ? `kept ${when(state.time)}` : this.stale.includes(name) ? "load your save in the game" : free ? "free" : "",
				flags: (stored ? 2 + 8 : 0) | (state ? 4 : 0),
			};
		}));
		this.items.slice(0, -1).forEach(({ name }, i) => freeGame(name)?.cover && f.cover(i, `free/${encodeURIComponent(freeGame(name).cover)}`));
		if (PORT) f.send("heading", PORT.name);
		f.send("version", $("version").hidden ? "" : $("version").textContent);
		const rows = [["Help", "", () => this.open("about", $("about-close"))]];
		if ($("more").childElementCount) rows.unshift([PORT ? "Game options" : "Graphics", "", () => this.open("extra", $("extra-close"))]);
		if (!$("hint").hidden) rows.push([$("hint-title").textContent, "", () => this.open("app", $("app-close"))]);
		f.options(rows);
		const kept = !last.hidden && this.states.has(last.dataset.name);
		f.resume(kept ? [title(last.dataset.name), last.querySelector("small").textContent] : null, last.querySelector("canvas"));
		if (kept && !this.greeted) f.m.choose(-1, 0);
		this.greeted = true;
		// Two lines at most, so shorter than the HTML's; Help says the rest.
		if (this.discs === 0) f.send("notice", PORT ? `It needs your own disc: ${PORT.disc}. ${this.touch ? "Tap" : "Click"} Insert a disc.` : TRY?.free.length ? `${TRY.free[0].name} is free: press Play. Or insert a disc of your own.` : "Insert a disc of your own: an .iso or .bin file, or a .cue with its .bin files.", 0);
	}

	savesLines() {
		const { name, stored } = this.game(), state = stored ? this.states.get(name) : undefined, { dir } = this.about(name);
		const lines = (n) => [line("Place in the game", state ? when(state.time) : "none yet"), ...n.map((k, i) => line(`Memory card ${i + 1}`, k === 0 ? "No saves yet" : k === 1 ? "1 save" : `${k} saves`))];
		this.face.send("saves", lines([0, 0]));
		if (dir) cardSaves(dir).then((n) => this.face.send("saves", lines(n)));
	}

	refused(why) {
		const priv = "Open this page in the phone's own browser, up to date and not in a private tab.";
		$("home").parentNode.classList.remove("wait");
		$("refused").textContent = `This browser cannot run the player here. ${priv} (${why}.)`;
		$("refused").hidden = false;
		$("discs").hidden = true;
		$("foot").classList.add("off");
	}

	wire() {
		const tap = (id, f) => $(id).addEventListener("click", f);
		$("disc").addEventListener("change", (e) => this.pick([...e.target.files]));
		tap("play", () => this.playPicked(null));
		tap("play-on", () => this.playPicked(this.stateOf(this.host.image(this.files).name)));
		tap("unpick", () => this.unpick());
		tap("continue", () => this.playDisc($("continue").dataset.name, this.stateOf($("continue").dataset.name)));
		tap("go", () => this.play());
		tap("opts-open", () => this.options());
		tap("opts-close", () => this.shut());
		tap("saves-open", () => this.saves());
		tap("saves-close", () => this.shut());
		tap("anew", () => {
			this.shut();
			this.play(true);
		});
		this.wireDrop();
		this.used(this.touch ? "touch" : "keys");
		document.addEventListener("touchstart", () => this.used("touch"), { passive: true, capture: true });
		document.addEventListener("pointerdown", () => this.state === "home" && this.rest(), { passive: true, capture: true });
		$("page").addEventListener("click", () => this.page(1));
		new ResizeObserver(() => this.fit()).observe($("scroll"));
		$("disc").addEventListener("focus", () => this.select(INSERT));
		document.addEventListener("keydown", (e) => this.key(e));
		// A disc can be dropped on the library.
		$("home").addEventListener("dragover", (e) => e.preventDefault());
		$("home").addEventListener("drop", (e) => {
			e.preventDefault();
			if (this.host) this.pick([...e.dataTransfer.files]);
		});
		tap("busy-stop", () => this.busy?.stop?.());
		tap("busy-direct", () => this.busy?.direct?.());
		tap("resume", () => (this.state === "ended" ? this.leave() : this.resume()));
		tap("fast", () => {
			this.speed();
			this.resume();
		});
		tap("quit", () => this.quit());
		tap("report", () => this.host.saveReport());
		tap("send", () => this.host.sendDialog());
		tap("hint-no", () => {
			this.set("noHint", true);
			$("hint").hidden = true;
		});
		tap("install", () => {
			this.install?.prompt();
			this.install = null;
			$("hint").hidden = true;
		});
		addEventListener("beforeinstallprompt", (e) => {
			e.preventDefault();
			this.install = e;
			this.hint();
		});
		// The menu opens on the lift, not on a click: no click comes while
		// the other thumb is down. A finger that slid off does not open it.
		$("menu-open").addEventListener("touchend", (e) => {
			e.preventDefault();
			const { clientX: x, clientY: y } = e.changedTouches[0], r = $("menu-open").getBoundingClientRect();
			if (x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) this.menu();
		});
		tap("menu-open", () => this.menu());
		this.wireOptions(tap);
		document.addEventListener("visibilitychange", () => this.visible(!document.hidden));
		addEventListener("pagehide", () => this.visible(false));
		addEventListener("popstate", () => {
			if (this.state === "home") return this.shut();
			history.pushState({ play: 1 }, "");
			if (this.state === "play") this.pause();
		});
		// Any tap is a chance to start sound that did not start or was cut.
		for (const t of ["touchend", "click", "keydown"]) document.addEventListener(t, () => this.sound(), { capture: true, passive: true });
		// The stage never scrolls or zooms, wherever the finger lands.
		$("stage").addEventListener("touchmove", (e) => {
			if (e.cancelable && !e.target.closest("input")) e.preventDefault();
		}, { passive: false });
		for (const t of ["gesturestart", "contextmenu"]) document.addEventListener(t, (e) => {
			if (this.state !== "home") e.preventDefault();
		});
	}

	wireOptions(tap) {
		const pad = this.pad, p = pad.settings;
		const input = (id, get, set) => {
			const e = $(id), check = e.type === "checkbox";
			if (check) e.checked = get();
			else e.value = String(get());
			e.addEventListener("input", () => set(check ? e.checked : e.type === "range" ? Number(e.value) : e.value));
			return e;
		};
		const padSet = (f) => (v) => {
			f(v);
			pad.save();
			pad.place();
		};
		input("floating", () => p.floating, padSet((v) => (p.floating = v)));
		input("dead", () => p.dead, padSet((v) => (p.dead = v)));
		input("vibrate", () => p.vibrate, padSet((v) => (p.vibrate = v)));
		input("size", () => p.size, padSet((v) => (p.size = v)));
		input("opacity", () => p.opacity.landscape, padSet((v) => (p.opacity[pad.orient()] = v)));
		input("full", () => this.settings.full, (v) => {
			this.set("full", v);
			this.fullscreen(v);
		});
		input("turn", () => this.settings.turn, (v) => {
			this.set("turn", v);
			this.fullscreen(this.settings.full);
		});
		input("loud", () => this.settings.loud, (v) => {
			this.set("loud", v);
			this.applyLoud();
		});
		input("speed", () => this.settings.speed, (v) => this.set("speed", v));
		$("opt-vibrate").hidden = !pad.canVibrate;
		$("opt-full").hidden = !document.fullscreenEnabled || installed();
		$("opt-turn").hidden = typeof screen.orientation?.lock !== "function";
		$("opt-loud").hidden = !("audioSession" in navigator);
		if (!this.touch) for (const id of ["floating", "dead", "vibrate", "turn"]) $(id).closest("label").hidden = true;
		$("edit-open").hidden = !this.touch;
		tap("edit-open", () => this.edit(true));
		tap("edit-done", () => this.edit(false));
		tap("edit-less", () => pad.resize(-0.1));
		tap("edit-more", () => pad.resize(0.1));
		tap("edit-off", () => {
			pad.toggleOff();
			this.editing();
		});
		tap("edit-reset", () => {
			pad.reset();
			this.editing();
		});
		pad.onpick = () => this.editing();
	}

	set(key, value) {
		this.settings[key] = value;
		keep(SETTINGS, this.settings);
	}

	// ---- the start screen ----

	show(state) {
		this.state = state;
		$("home").hidden = state !== "home";
		$("busy").hidden = state !== "busy";
		$("stage").hidden = state !== "play" && state !== "ended";
	}

	// The Add to Home Screen card. An iPhone's home screen app keeps discs of
	// its own, apart from Safari's, so it says to add the page first.
	hint() {
		const inApp = installed();
		$("hint").hidden = this.settings.noHint || inApp || !(IOS || this.install);
		$("install").hidden = !this.install;
		$("hint-title").textContent = IOS ? "Add to Home Screen" : "Install as an app";
		$("hint-text").textContent = IOS ?
			`It then opens full screen, without the browser's bars. Tap Share, then Add to Home Screen. ${this.discs ? "The app keeps its own discs, so insert yours again there." : "Do this before you insert discs: the app keeps its own."}` :
			"It then opens full screen from the home screen, with the discs you inserted here.";
	}

	async home() {
		this.show("home");
		let names = [];
		// A private tab has no store, or one that refuses.
		this.stores = this.host.canStore;
		if (this.stores) names = await storedNames().catch(() => ((this.stores = false), []));
		if (this.stores) {
			const { list, stale } = await this.host.loadStates();
			this.states = new Map(list.map((s) => [s.disc, s]).reverse()); // the newest of each last
			this.stale = stale;
		}
		this.discs = names.length;
		this.hint();
		const info = load(DISCS, {});
		const played = (n) => info[n]?.played ?? 0;
		names.sort((a, b) => played(b) - played(a));
		const last = names.find((n) => played(n) > 0);
		const go = $("continue");
		go.hidden = !last;
		if (last) {
			go.dataset.name = last;
			const state = this.states.get(last);
			go.querySelector("b").textContent = state ? "Continue" : "Play again";
			go.querySelector("i").textContent = title(last);
			go.querySelector("small").textContent = state ? when(state.time) : "";
			await this.picture(go.querySelector("canvas"), last);
		}
		this.first();
		// The free games not stored yet are on offer beside the stored discs.
		const free = (TRY?.free ?? []).map((g) => g.disc).filter((n) => !names.includes(n));
		this.items = [...names, ...free].map((name) => ({ key: name, name, stored: names.includes(name) })).concat({ key: INSERT, name: null });
		this.count();
		$("discs").replaceChildren(...this.items.slice(0, -1).map((i) => this.tile(i, info[i.name])), $("insert"));
		this.fit();
		this.select(this.items.some((i) => i.key === this.sel) ? this.sel : this.items[0].key);
		if (this.face) this.shelf();
		// Whose disc each is, once for a disc: a case has its console's shape.
		for (const { name, stored } of this.items) {
			if (!stored || info[name]?.system !== undefined) continue;
			const is = await discInfo(name, await storedFiles(name).catch(() => []));
			this.note(name, { system: is?.system ?? null, serial: is?.serial ?? "" });
			const at = this.items.findIndex((i) => i.name === name);
			if (this.state !== "home" || at < 0) return;
			$("discs").children[at].replaceWith(this.tile(this.items[at], this.about(name)));
			this.count();
			if (this.sel === name) this.select(name);
			if (this.face) this.shelf();
		}
	}

	// What the page keeps of a disc (DISCS), and more of it.
	about(name) {
		return load(DISCS, {})[name] ?? {};
	}

	note(name, more) {
		const all = load(DISCS, {});
		all[name] = { ...all[name], ...more };
		keep(DISCS, all);
	}

	systemOf(name) {
		return freeGame(name)?.system ?? this.about(name).system ?? null;
	}

	// "7 PS2 discs", "4 PS2, 3 PS1" or, with a disc of neither, "3 discs".
	count() {
		const all = this.items.slice(0, -1).map((i) => this.systemOf(i.name)), n = all.length;
		const ps2 = all.filter((s) => s === "ps2").length, ps1 = all.filter((s) => s === "ps1").length;
		const kind = ps2 === n ? "PS2 " : ps1 === n ? "PS1 " : "";
		$("count").textContent = n > 0 && ps1 > 0 && ps2 > 0 && ps1 + ps2 === n ? `${ps2} PS2, ${ps1} PS1` : `${n} ${n ? kind : ""}disc${n === 1 ? "" : "s"}`;
	}

	// The selected case swings. After a minute with nothing pressed it stops
	// where it next faces front.
	rest() {
		clearTimeout(this.resting);
		const swing = () => $("discs").querySelector(".on .case")?.getAnimations()[0];
		swing()?.play();
		this.resting = setTimeout(() => {
			const a = swing();
			if (a) this.resting = setTimeout(() => a.pause(), (9000 - (a.currentTime % 6000)) % 6000);
		}, 60000);
	}

	// The grid's sizes, as the launcher works them out (launcher_resize): cases
	// get smaller to show more rows of a library that needs them. In points
	// (docs/look.md); a small window's are the browser's own.
	fit() {
		const z = this.touch ? 1 : Math.max(1, Math.min(innerWidth / 1366, innerHeight / 768));
		const w = innerWidth / z, h = innerHeight / z, narrow = w < 600, large = !narrow && h >= 560;
		const root = $("home").parentNode.style, discs = $("discs").style;
		root.setProperty("--zoom", large ? String(z) : "1");
		const cols = narrow ? 3 : 5, gap = large ? 32 : 12, CELL = 400 / 3;
		const pitch = narrow ? (w - 20) / cols : Math.min((w - (large ? 112 : 44)) / cols, large ? 192 : 170);
		const base = Math.min(large ? 1.5 : 1, pitch / 124), room = $("scroll").clientHeight - 24 + gap;
		if (room <= gap) return; // not shown
		const want = Math.min(Math.ceil(this.items.length / cols), large ? 3 : Infinity);
		let k = base, rows = Math.max(1, Math.floor(room / (CELL * k + gap)));
		while (rows < want) {
			const less = (room / (rows + 1) - gap) / CELL;
			if (less < 0.68 * base) break;
			[k, rows] = [Math.min(k, less), rows + 1];
		}
		k = Math.max(0.25, Math.min(k, (room - gap) / CELL));
		for (const [name, v] of [["--k", k], ["--cell", `${CELL * k}px`], ["--gap", `${gap}px`], ["--pitch", `${pitch}px`]]) discs.setProperty(name, String(v));
		this.more();
	}

	// More rows than fit: Page, where there is no finger to drag them with.
	more() {
		$("page").hidden = this.device === "touch" || $("discs").offsetHeight + 24 <= $("scroll").clientHeight;
	}

	page(way) {
		const cols = getComputedStyle($("discs")).gridTemplateColumns.split(" ").length, item = $("insert").offsetHeight;
		const rows = Math.max(1, Math.floor($("scroll").clientHeight / (item + 12)));
		const at = this.items.findIndex((i) => i.key === this.sel), n = this.items.length;
		if (way > 0 && at + cols * rows >= n) this.select(this.items[at === n - 1 ? 0 : n - 1].key);
		else this.select(this.items[Math.max(0, at + way * cols * rows)].key);
		this.current()?.focus({ preventScroll: true });
		this.current()?.closest(".ph-item, #ph-continue").scrollIntoView({ block: "nearest" });
	}

	// The first run's words, until a disc is here.
	first() {
		const insert = this.touch ? "tap" : "click";
		$("first").hidden = this.discs > 0;
		$("first").textContent = PORT ? `${PORT.about ? `${PORT.about} ` : ""}It needs your own disc: ${PORT.disc}. This page holds none of the game. To begin, ${insert} Insert a disc.` :
			TRY?.free.length ? `${TRY.free[0].name} is free: select it, then Play. To play a disc of your own, ${insert} Insert a disc and pick its .iso file, or its .cue and .bin files together.` :
			`To play a disc of your own, ${insert} Insert a disc and pick its .iso or .bin file, or its .cue and .bin files together.`;
	}

	// A game's case, as the app draws it: upright for a PS2 disc, square for
	// a PS1 one, with its cover, or its title where there is none.
	tile({ name, key }, info) {
		const free = freeGame(name), system = free?.system ?? info?.system ?? null;
		const make = (tag, className, ...inner) => {
			const e = Object.assign(document.createElement(tag), { className });
			e.append(...inner);
			return e;
		};
		const front = make("i", "front", make("b", "", title(name)));
		if (free?.cover) {
			front.style.backgroundImage = `url("free/${encodeURIComponent(free.cover)}")`;
			front.classList.add("cover");
		}
		const box = make("button", "ph-tile", make("i", "shade"), make("i", `case ${system ?? "none"}`, make("i", "back"), make("i", "spine"), make("i", "side"), front));
		box.type = "button";
		box.setAttribute("aria-label", [title(name), SYSTEM[system]].filter(Boolean).join(", "));
		box.addEventListener("click", () => (this.sel === key ? this.play() : this.select(key)));
		box.addEventListener("focus", () => box.matches(":focus-visible") && this.select(key));
		// A long press, or the mouse's other button, is Options.
		box.addEventListener("contextmenu", (e) => {
			e.preventDefault();
			if (this.front()) return;
			this.select(key);
			this.options();
		});
		let press = 0;
		const off = () => clearTimeout(press);
		box.addEventListener("touchstart", () => (press = setTimeout(() => box.dispatchEvent(new Event("contextmenu", { cancelable: true })), 600)), { passive: true });
		for (const t of ["touchend", "touchmove", "touchcancel"]) box.addEventListener(t, off, { passive: true });
		const li = make("li", "ph-item", box);
		li.dataset.key = key;
		return li;
	}

	// The game the foot's buttons are for, its name null for Insert a disc.
	game() {
		return this.sel === CONTINUE ? { name: $("continue").dataset.name, stored: true } : this.items.find((i) => i.key === this.sel) ?? { name: null };
	}

	select(key) {
		this.sel = key;
		const { name } = this.game();
		for (const li of $("discs").children) {
			const on = key === (li.dataset.key ?? INSERT);
			li.classList.toggle("on", on);
			if (li.dataset.key) li.firstChild.setAttribute("aria-current", String(on));
		}
		$("continue").classList.toggle("on", key === CONTINUE);
		this.rest();
		const box = $("sel"), free = freeGame(name), info = name ? this.about(name) : {};
		const head = box.querySelector("h2");
		head.textContent = name ? title(name) : "Insert a disc";
		head.className = "";
		if (head.scrollHeight > head.clientHeight + 4) head.className = "long";
		box.querySelector("p").textContent = name ? [SYSTEM[free?.system ?? info.system] ?? "Disc", free?.serial ?? info.serial, free ? "free" : ""].filter(Boolean).join("  ") : "a .cue, .iso or .bin file";
		// Insert a disc has nothing but itself at the foot.
		$("go").querySelector("span").textContent = name === null ? "Insert a disc" : "Play";
		$("opts-open").hidden = $("saves-open").hidden = name === null && this.items.length > 1;
		const state = this.states.get(name);
		$("sel-note").textContent = state ? `Kept ${when(state.time)}` : this.stale.includes(name) ? "Load your save in the game" : "";
	}

	// Starts the selected game, where it was left unless anew.
	play(anew = false) {
		if (!this.host || this.state !== "home") return;
		const { name, stored } = this.game();
		if (name === null) return this.insert();
		if (stored) this.playDisc(name, anew ? null : this.stateOf(name));
		else this.playFree(freeGame(name));
	}

	insert() {
		// A browser opens its picker for a tap, a click or a key only.
		if (navigator.userActivation && !navigator.userActivation.isActive) return this.problem("Insert a disc", "This browser opens files only for a tap, a click or a key: tap the disc, or press Enter.");
		$("disc").click();
	}

	// ---- the panels ----

	// The panel in front, or null.
	front() {
		return ["problem", "chosen", "about", "extra", "app", "remove", "opts", "saves", "menu"].map($).find((e) => !e.hidden) ?? null;
	}

	open(id, first) {
		$(id).hidden = false;
		$(id).scrollTop = 0;
		// Back closes it, as in an app.
		if (this.state === "home" && !history.state?.panel) history.pushState({ panel: 1 }, "");
		if (this.face) this.face.first = first;
		else first.focus({ preventScroll: true });
	}

	// Closes the panel in front, if it is one that can be left.
	shut() {
		const e = this.front();
		if (e === $("chosen")) this.unpick();
		else if (e && e !== $("menu")) e.hidden = true;
		if (this.face) {
			if (!e && this.face.m.get(6)) this.face.act("circle");
		} else if (this.state === "home") this.current()?.focus({ preventScroll: true });
	}

	// The selected one's own control.
	current() {
		return this.sel === CONTINUE ? $("continue") : this.sel === INSERT ? $("disc") : $("discs").querySelector(".on .ph-tile");
	}

	options() {
		const { name, stored } = this.game();
		$("opts").querySelector("h3").textContent = name ? title(name) : "";
		$("anew").hidden = !this.states.has(name);
		$("drop").hidden = !stored;
		this.open("opts", $("opts").querySelector("button:not([hidden]), input:not(:disabled)"));
	}

	saves() {
		const { name, stored } = this.game(), state = stored ? this.states.get(name) : undefined, { saved, dir } = this.about(name);
		$("saves").querySelector("h3").textContent = name ? title(name) : "No game is selected";
		$("save-place").textContent = state ? `Kept ${when(state.time)}` : stored && this.stale.includes(name) ? "Older than the memory card, so it is not used: start the game and load your save" :
			PORT ? "Not kept for this game: save in it, on its memory card" : "None yet. It is kept as you play";
		for (const id of ["save-card1", "save-card2"]) $(id).textContent = dir ? "" : "No saves yet";
		if (dir) cardSaves(dir).then((n) => n.forEach((k, i) => ($(`save-card${i + 1}`).textContent = k === 0 ? "No saves yet" : `${k === 1 ? "1 save" : `${k} saves`}${n[1 - i] === 0 ? `, last written ${when(saved)}` : ""}`)));
		const canvas = $("saves").querySelector("canvas");
		canvas.hidden = true;
		this.picture(canvas, name ?? "").then((has) => (canvas.hidden = !has));
		this.open("saves", $("saves-close"));
	}

	wireDrop() {
		$("drop").addEventListener("click", () => {
			$("opts").hidden = true;
			$("remove").querySelector("h3").textContent = title(this.game().name);
			this.open("remove", $("keep"));
		});
		$("keep").addEventListener("click", () => this.shut());
		$("drop-yes").addEventListener("click", () => {
			$("remove").hidden = true;
			this.remove();
		});
	}

	async remove() {
		const { name } = this.game();
		try {
			await forget(name);
			await this.host.loadStates([name]);
			const all = load(DISCS, {});
			const { saved, dir } = all[name] ?? {}; // its memory cards stay
			all[name] = dir ? { saved, dir } : undefined;
			keep(DISCS, all);
			await caches.open(THUMBS).then((c) => c.delete(this.thumb(name))).catch(() => {});
		} catch (e) {
			this.problem("The disc was not removed", plain(`${e.name}: ${e.message}`));
		}
		this.home();
	}

	// ---- the keys and a controller ----

	key(e) {
		this.used("keys");
		if (e.ctrlKey || e.metaKey || e.altKey || document.querySelector("dialog[open]")) return;
		if (this.state !== "home" && this.state !== "busy" && !this.front()) return; // the game's
		const at = document.activeElement, what = KEYS[e.code];
		if (!what) return;
		if (this.face) {
			// Of the list, not seen, the browser presses the button.
			if ((e.code === "Enter" || e.code === "Space") && this.face.list.contains(at)) return;
			e.preventDefault();
			return this.act({ triangle: "options", square: "saves" }[what] ?? what);
		}
		// A control's own keys stay its own.
		if (/^(up|down|left|right)$/.test(what) && at?.matches("select, input[type=range]")) return;
		if ((e.code === "Enter" || e.code === "Space") && at?.matches("button, summary, select, input")) return;
		e.preventDefault();
		this.act(what);
	}

	// A controller's buttons, once a frame: each acts as it goes down, and a
	// direction again while it is held.
	controller(now) {
		const pads = [...(navigator.getGamepads?.() ?? [])].filter((p) => p?.connected && p.mapping === "standard");
		const down = new Set();
		for (const { id, buttons, axes } of pads) {
			for (const [b, what] of PAD_ACTS) if (buttons[b]?.pressed) down.add(what);
			if (buttons.some((b) => b.pressed)) this.used({ 4: "sony", 7: "sony", 5: "nintendo" }[this.host.padType(id)] ?? "xbox");
			const [x = 0, y = 0] = axes;
			if (Math.max(Math.abs(x), Math.abs(y)) > 0.6) down.add(Math.abs(x) > Math.abs(y) ? (x > 0 ? "right" : "left") : y > 0 ? "down" : "up");
		}
		for (const what of this.held.keys()) if (!down.has(what)) this.held.delete(what);
		for (const what of down) {
			const again = this.held.get(what);
			if (again !== undefined && now < again) continue;
			this.held.set(what, /^(up|down|left|right)$/.test(what) ? now + (again === undefined ? 400 : 130) : Infinity);
			if (this.state === "play" && !this.front()) {
				if (what === "menu") this.pause();
			} else this.act(what);
		}
	}

	// The foot's buttons are those of the device used last.
	used(device) {
		if (device === this.device) return;
		this.device = device;
		this.face?.m.device(DEVICE[device]);
		this.face?.kick();
		if (device === "sony") device = "touch"; // the same shapes
		for (const [id, k] of [["go", 0], ["opts-open", 1], ["saves-open", 2]]) {
			const cap = $(id).querySelector("kbd");
			cap.className = device;
			cap.replaceChildren(device === "touch" ? shape(SHAPES[k]) : CAPS[device][k]);
			if (device === "xbox") cap.classList.add(`x${CAPS.xbox[k]}`);
		}
		const cap = $("page").querySelector("kbd");
		cap.className = device;
		cap.textContent = { keys: "PgDn", xbox: "RT", nintendo: "ZR" }[device] ?? "R2";
		$("home").parentNode.classList.toggle("keys", device === "keys");
		this.more();
	}

	// what: a direction, or the button a console's own screens use for it.
	act(what) {
		if (this.face) {
			if (this.state === "busy" && what === "circle") return this.busy?.stop?.();
			return this.face.act(what);
		}
		const panel = this.front();
		if (panel) return this.actIn(panel, what);
		if (this.state === "busy") return what === "circle" && !$("busy-stop").hidden ? $("busy-stop").click() : undefined;
		if (this.state !== "home") return;
		if (what === "cross") this.sel === CONTINUE ? $("continue").click() : this.play();
		else if (what === "triangle") this.options();
		else if (what === "square") this.saves();
		else if (what === "next" || what === "last") this.page(what === "next" ? 1 : -1);
		else if (what !== "circle" && what !== "menu") this.go(what);
	}

	// In a panel a direction goes to the next control.
	actIn(panel, what) {
		if (what === "next" || what === "last") return;
		if (what === "circle" || what === "menu") return panel === $("menu") ? $("resume").click() : this.shut();
		const all = [...panel.querySelectorAll("button, input, select, summary")].filter((e) => !e.disabled && e.checkVisibility());
		const at = all.indexOf(document.activeElement);
		if (what === "cross") return at >= 0 ? all[at].click() : undefined;
		const step = { up: -1, left: -1, down: 1, right: 1 }[what];
		if (step) all[(at + step + all.length) % all.length]?.focus();
	}

	go(way) {
		const across = getComputedStyle($("discs")).gridTemplateColumns.split(" ").length;
		const n = this.items.length, row = !$("continue").hidden;
		let to = this.sel;
		if (this.sel === CONTINUE) {
			if (way === "up") to = this.items[this.under ?? 0]?.key ?? INSERT;
		} else {
			const at = this.items.findIndex((i) => i.key === this.sel);
			const next = at + { left: -1, right: 1, up: -across, down: across }[way];
			if (next >= 0 && next < n) to = this.items[next].key;
			else if (way === "down" && row) [to, this.under] = [CONTINUE, at];
			else if (way === "down") to = INSERT;
		}
		this.select(to);
		this.current()?.focus({ preventScroll: true });
		this.current()?.closest(".ph-item, #ph-continue").scrollIntoView({ block: "nearest" });
	}

	// The run a disc is continued from, null when none is kept.
	stateOf(name) {
		return this.states.get(name)?.run ?? null;
	}

	// The last picture seen of a disc, taken at each pause.
	thumb(name) {
		return new Request(`disc-picture/${encodeURIComponent(name)}`);
	}

	async picture(canvas, name) {
		const g = canvas.getContext("2d");
		g.fillStyle = "#1a1b1e";
		g.fillRect(0, 0, 320, 240);
		try {
			const hit = await (await caches.open(THUMBS)).match(this.thumb(name));
			if (!hit) return false;
			g.drawImage(await createImageBitmap(await hit.blob()), 0, 0, 320, 240);
			return true;
		} catch {
			return false; // no Cache Storage: it stays dark
		}
	}

	async takePicture() {
		if (!this.disc || !this.drew) return;
		try {
			const shot = await this.host.capture();
			if (!shot) return;
			const full = new OffscreenCanvas(shot.w, shot.h);
			full.getContext("2d").putImageData(new ImageData(new Uint8ClampedArray(shot.pixels.buffer), shot.w, shot.h), 0, 0);
			const small = new OffscreenCanvas(320, 240);
			small.getContext("2d").drawImage(full, 0, 0, 320, 240);
			const blob = await small.convertToBlob({ type: "image/jpeg", quality: 0.8 });
			await (await caches.open(THUMBS)).put(this.thumb(this.disc), new Response(blob));
		} catch {
			// A tile without its picture is no reason to bother the player.
		}
	}

	// buttons: [label, f] each, then OK, unless null is the last.
	problem(head, text, ...buttons) {
		if (buttons.at(-1) === null) buttons.pop();
		else buttons.push(["OK", () => {}]);
		const box = $("problem");
		box.querySelector("h2").textContent = head;
		box.querySelector("p").textContent = text;
		box.querySelector(".ph-row").replaceChildren(...buttons.map(([label, f]) => {
			const b = Object.assign(document.createElement("button"), { type: "button", textContent: label });
			b.addEventListener("click", () => {
				box.hidden = true;
				f();
			});
			return b;
		}));
		this.open("problem", box.querySelector("button"));
	}

	async pick(files) {
		$("disc").value = ""; // the same file can be picked again
		if (this.state !== "home") return;
		if (files.length === 0) return;
		$("problem").hidden = true;
		const img = this.host.image(files);
		const wrong = await pickProblem(files, img).catch((e) => plain(`${e.name}: ${e.message}`));
		if (wrong) {
			this.unpick();
			return this.problem("This cannot be played", wrong);
		}
		this.files = files;
		const size = files.reduce((n, f) => n + f.size, 0);
		$("chosen").querySelector("h2").textContent = title(img.name);
		$("chosen").querySelector("p").textContent = this.stores ?
			`${gigs(size)}. It is copied into this browser first, so next time it starts from here.` :
			`${gigs(size)}. This tab cannot keep discs or saves (is it a private tab?). The disc plays from its file, this time only.`;
		const state = this.states.get(img.name);
		$("play-on").hidden = !state;
		if (state) $("play-on").textContent = `Continue, ${this.host.ago(state.time)}`;
		$("play").textContent = state ? "Start over" : "Play";
		this.open("chosen", state ? $("play-on") : $("play"));
	}

	// A free game that is not stored: fetched, then stored as a picked disc.
	// old: plays the earlier version that is, when this one does not come.
	async playFree(game, old = null) {
		this.tapped();
		const cut = new AbortController();
		const say = (at, total) => this.working({
			title: game.name, step: "Reading the disc", part: total ? at / total : 0, text: total ? `${gigs(at)} of ${gigs(total)}` : "",
			note: "Fetching it. Keep this page open.", stop: () => cut.abort(), stopText: "Cancel", moves: true,
		});
		say(0, 0);
		try {
			this.files = await fetchGame(game, say, cut.signal);
		} catch (e) {
			this.files = null;
			this.home();
			this.wake(false);
			if (!cut.signal.aborted && old) return old();
			if (!cut.signal.aborted) this.problem("The game was not fetched", "Check the connection, then try again.");
			return;
		}
		if (old) await this.host.loadStates([game.disc]); // whose program they hold
		this.playPicked(null);
	}

	unpick() {
		this.files = null;
		$("chosen").hidden = true;
	}

	// The tap on Play: what a browser gives only to a tap is asked for now.
	tapped() {
		$("problem").hidden = true;
		if (!this.contexts && !this.context) {
			try {
				this.contexts = RATES.map((sampleRate) => new AudioContext({ sampleRate, latencyHint: "interactive" }));
				for (const c of this.contexts) c.resume().catch(() => {});
			} catch {
				// startAudio makes one, and says what is wrong.
			}
		}
		if (this.settings.full) this.fullscreen(true);
		if (this.stores) navigator.storage.persist?.().catch(() => {});
		if (history.state?.play !== 1) history.pushState({ play: 1 }, "");
		this.wake(true);
	}

	// resume: the run to continue, null for a new start.
	async playPicked(resume) {
		const files = this.files, img = this.host.image(files);
		this.tapped();
		const size = files.reduce((n, f) => n + f.size, 0);
		const direct = ["Play without storing it", () => {
			this.tapped();
			this.disc = null;
			discInfo(img.name, files).then((is) => this.console(is?.system));
			this.working({ title: title(img.name), step: "Starting the game" });
			this.host.playFiles(files, resume);
		}];
		if (!this.stores) return direct[1]();
		const { fits, free } = await storeRoom(img.name, size);
		if (!fits) {
			return this.problem("Not enough space", `This disc needs ${gigs(size)}, and this browser may keep ${gigs(Math.max(0, free))} more. Remove a disc you no longer play, or play this one without storing it.`, direct);
		}
		this.unpick();
		this.store(img.name, files, size, direct, resume);
	}

	// Copies the disc into the store, then plays it.
	store(name, files, size, direct, resume) {
		const w = new Worker("disc-worker.js", { type: "module" });
		const t0 = performance.now();
		const stop = () => {
			w.terminate();
			this.home();
			this.wake(false);
			cut();
		};
		const cut = () => {
			// The copy cut short has no mark, so it is not listed; its files
			// are let go a little after the Worker ends.
			setTimeout(() => forget(name).catch(() => {}), 1000);
		};
		const step = "Reading the disc";
		const say = (done) => {
			const s = (performance.now() - t0) / 1000;
			const left = done > 0 && s > 2 ? `, about ${span((s * (size - done)) / done)} left` : "";
			this.working({ title: title(name), step, part: size ? done / size : 1, text: `${gigs(done)} of ${gigs(size)}${left}`, note: "Copying it into this browser. Keep this page open.", moves: true, stop, stopText: "Cancel", direct: () => {
				w.terminate();
				cut();
				direct[1]();
			} });
		};
		say(0);
		const failed = (raw) => {
			w.terminate();
			this.home();
			this.wake(false);
			this.problem("The disc was not copied", plain(raw), direct);
		};
		w.onmessage = ({ data }) => {
			if (data.stored) {
				w.terminate();
				this.note(name, { size, system: undefined, version: undefined }); // read anew by playDisc
				this.copied = true;
				this.playDisc(name, resume);
			} else if (data.error !== undefined) failed(`${data.error}: ${data.message}`);
			else say(data.done);
		};
		w.onerror = (e) => failed(e.message || "failed to load");
		w.postMessage({ name, files });
	}

	async playDisc(name, resume = null) {
		this.tapped();
		const free = freeGame(name);
		if (free?.was && !this.oldKept.has(name) && await this.older(free)) return this.renew(free, resume);
		this.disc = name;
		this.working({ title: title(name), step: "Reading the disc" });
		let { system, serial } = this.about(name);
		if (system === undefined) {
			const is = await discInfo(name, await storedFiles(name).catch(() => []));
			[system, serial] = [is?.system ?? null, is?.serial ?? ""];
		}
		this.note(name, { system, serial, played: Date.now() });
		this.console(system);
		// Its memory cards too, had an earlier version other ones.
		this.host.playStored(name, resume, null, free ? this.about(name).dir : undefined);
	}

	// Whether the stored copy of a free game is one of its earlier versions,
	// by game.was, their hashes (web/build.sh): never a disc
	// of the player's own that has its name.
	async older(game) {
		try {
			let { version } = this.about(game.disc);
			if (version === undefined) {
				const files = await storedFiles(game.disc);
				const all = new Blob(game.files.map((f) => files.find((g) => g.name === f.name) ?? ""));
				const sum = new Uint8Array(await crypto.subtle.digest("SHA-256", await all.arrayBuffer()));
				version = [...sum.subarray(0, 8)].map((b) => b.toString(16).padStart(2, "0")).join("");
				this.note(game.disc, { version });
			}
			return game.was.includes(version);
		} catch {
			return false;
		}
	}

	// A newer version of a stored free game takes the old one's place. The
	// memory cards come along (web/wasi.js carryCards). A place in the game
	// cannot: it holds the old version's program, so the player is asked.
	renew(game, resume) {
		const old = () => {
			this.oldKept.add(game.disc); // asked once
			this.playDisc(game.disc, resume);
		};
		const get = () => {
			this.oldKept.add(game.disc); // once, whatever comes
			this.playFree(game, old);
		};
		if (!this.states.has(game.disc)) return get();
		this.home().then(() => this.problem("There is a new version",
			"Your saves on its memory card come along. The place you left the game at belongs to the old version, and is lost with it.",
			["Get it and start over", get], ["Play the old one for now", old], null));
	}

	// The run took the memory cards of its disc's earlier version, into dir.
	carried(dir) {
		if (this.disc) this.note(this.disc, { dir });
	}

	// The running disc's console: the controller drawn is that one's.
	console(system) {
		this.system = system ?? null;
		$("stage").classList.toggle("ps1", system === "ps1");
		this.pad.setSkin(system === "ps1");
		this.pad.setHas(system !== "ps1", false); // until the game says (tick)
	}

	// The run wrote one of its disc's memory cards, in dir of /data.
	saved(dir) {
		if (this.disc) this.note(this.disc, { saved: Date.now(), dir });
	}

	// play.js playStored's conversion says the disc is not the port's
	// (web/port.js): text is its word on it. A disc just copied goes again.
	notThis(name, text) {
		if (this.copied) forget(name).catch(() => {}).then(() => this.home());
		this.home();
		this.wake(false);
		this.problem("Not this game's disc", text);
	}

	// ---- work before the game ----

	// part: 0 to 1, or none for work whose length is not known.
	// moves: the room behind it does too, while the processor has time for it:
	// not while a game is converted or starts.
	working({ title: head, step, part, text = "", note = "", stop, stopText = "", direct, moves = false }) {
		if (this.state !== "busy") this.show("busy");
		this.busy = { stop, direct };
		this.face?.room({ step, title: head, text, note, part, still: !moves, buttons: [stop && [stopText, stop], direct && ["Play without storing it", direct]].filter(Boolean) });
		$("room").classList.toggle("moves", moves);
		$("busy-title").textContent = head;
		$("busy-step").textContent = step;
		if (part === undefined) $("busy-bar").removeAttribute("value");
		else $("busy-bar").value = part;
		$("busy-text").textContent = text;
		$("busy-note").textContent = note;
		$("busy-stop").hidden = !stop;
		$("busy-stop").textContent = stopText;
		$("busy-direct").hidden = !direct;
	}

	// play.js playStored's conversion, each second and at each line it says.
	converting({ seconds, last, skip }) {
		if (this.state !== "busy") return;
		this.working({
			title: title(this.disc ?? ""),
			step: "Getting the game ready",
			text: `${span(Math.max(1, seconds))} so far`,
			note: skip ? "This is needed once for each disc. Without it the game runs, but slower." : "Storing the result.",
			stop: skip ? () => skip() : undefined,
			stopText: "Play now, slower",
		});
		$("busy-text").title = last;
	}

	// ---- playing ----

	// picture: what holds the canvas and the WebGPU GS's over it, if any.
	started(canvas, picture = canvas) {
		$("picture").append(picture);
		canvas.addEventListener("webglcontextlost", (e) => e.preventDefault());
		canvas.addEventListener("webglcontextrestored", () => this.host.redraw());
		this.drew = false;
		if (this.state !== "busy") this.working({ title: "", step: "Starting the game" });
	}

	// What the graphics chip does while the game waits for it (play.js).
	chip(state) {
		if (this.state !== "busy" || this.drew !== false) return;
		const head = $("busy-title").textContent;
		if (state === "checking") this.working({ title: head, step: "Checking the graphics chip", note: "This takes a few seconds." });
		else if (state !== "drawing") this.working({ title: head, step: "Starting the game" });
	}

	// For a player's report: what is open, and when the game stood still, in
	// seconds since the page was opened.
	report() {
		const at = (t) => (t === null ? null : Math.round(t / 100) / 10);
		return { state: this.state, paused: this.paused, menuOpen: !$("menu").hidden, hidden: document.hidden, now: at(performance.now()), pauses: this.pauses.map(([a, b]) => [at(a), at(b)]) };
	}

	// Each animation frame. drew: the game has shown a picture.
	tick(now, drew) {
		this.controller(now);
		if (drew && !this.drew) {
			this.drew = true;
			if (this.state === "busy") this.show("play");
			this.pad.place();
			this.wake(true);
			if (this.anew) this.toast("Your place in the game could not be used, so it starts from the beginning.", 6000);
			if (document.hidden) this.pause();
			else if (IOS && !this.settings.loud && !this.settings.toldSilent) {
				this.set("toldSilent", true);
				this.toast("No sound? Check the phone's silent mode.", 5000);
			}
		}
		if (this.state !== "play") return;
		const has = Atomics.load(this.host.ctl, CONTROL.PAD_WORD);
		if (has) this.pad.setHas((has & 1) !== 0, (has & 2) !== 0);
		const fast = Atomics.load(this.host.ctl, CONTROL.FAST_ON_WORD) === 1;
		if (fast !== this.fast) {
			this.fast = fast;
			this.arrange();
		}
		this.pad.tick(now);
		if (this.paused || !this.settings.speed) {
			this.rate.pause();
			if (!this.settings.speed) $("rate").hidden = true;
		} else if (this.rate.tick(now, this.host.frames())) {
			$("rate").hidden = false;
			$("rate").textContent = this.host.speedLine(this.rate);
		}
		if (this.paused || !this.context) return;
		if (this.context.state === "running") {
			if (this.quiet) this.toast("");
			this.quiet = 0;
		} else if (!this.quiet) this.quiet = now;
		else if (now - this.quiet > 1500 && $("toast").hidden) this.toast("Tap for sound");
	}

	// Whether the touch pad is the player's: no gamepad is connected.
	touchPad(gamepad) {
		const on = this.touch && this.state === "play" && !gamepad;
		if (on !== this.pad.active) {
			this.pad.setActive(on);
			this.arrange();
		}
		return on;
	}

	// The picture's place: above the pad when upright, else the whole screen.
	arrange() {
		const L = this.pad?.layout;
		if (!L) return;
		const pad = this.pad.active || this.pad.editing;
		const p = pad ? L.picture : { x: 0, y: 0, w: L.w, h: L.h };
		Object.assign($("picture").style, { left: `${p.x}px`, top: `${p.y}px`, width: `${p.w}px`, height: `${p.h}px` });
		$("stage").classList.toggle("upright", L.portrait && pad);
		$("body").style.top = this.face ? "0" : `${p.y + p.h}px`;
		// At least 48 px for a finger.
		const wide = Math.max(48, 2 * L.menu.hw), tall = Math.max(48, 2 * L.menu.hh);
		Object.assign($("menu-open").style, { left: `${L.menu.x}px`, top: `${L.menu.y}px`, width: `${wide}px`, height: `${tall}px`, margin: `${-tall / 2}px 0 0 ${-wide / 2}px` });
		$("menu-open").classList.toggle("editing", this.pad.editing);
		$("menu-open").classList.toggle("picked", this.pad.editing && this.pad.picked === "menu");
		$("opacity").max = this.face && !L.portrait ? "0.6" : "1"; // as they are drawn
		$("opacity").value = String(this.pad.settings.opacity[this.pad.orient()]);
		$("menu-open").setAttribute("aria-label", this.fast ? "Normal speed" : "Menu");
		if (!this.face) return void ($("menu-open").querySelector("span").textContent = this.fast ? "Normal speed" : "Menu");
		// The Menu light and the pad's body are the launcher's too.
		const { hw, hh, over } = L.menu, skin = (this.system === "ps1" ? 1 : 0) + (over || !pad ? 2 : 0), key = `${skin} ${hw} ${hh} ${this.fast}`;
		if (key === this.painted) return;
		this.painted = key;
		const art = this.face.pad(this.fast ? 23 : 19, 2 * hw * PAD_ROOM, 2 * hh * PAD_ROOM, skin, false);
		Object.assign(art.style, { width: `${2 * hw * PAD_ROOM}px`, height: `${2 * hh * PAD_ROOM}px` });
		$("menu-open").replaceChildren(art);
		$("body").replaceChildren(this.face.pad(20, 4, 4, skin & 1, false));
	}

	toast(text, ms = 0) {
		clearTimeout(this.toastTimer);
		$("toast").textContent = text;
		$("toast").hidden = text === "";
		if (ms) this.toastTimer = setTimeout(() => this.toast(""), ms);
	}

	hold(on) {
		Atomics.store(this.host.ctl, CONTROL.PAUSE_WORD, on ? 1 : 0);
		if (!on) Atomics.notify(this.host.ctl, CONTROL.PAUSE_WORD);
	}

	pause() {
		if (this.state !== "play" || this.paused) return;
		$("fast").textContent = this.fast ? "Normal speed" : "Fast forward";
		this.paused = true;
		this.pauses.push([performance.now(), null]);
		if (this.pauses.length > 100) this.pauses.shift();
		this.pad.release();
		this.hold(true);
		this.context?.suspend().catch(() => {});
		this.wake(false);
		this.toast("");
		this.quiet = 0;
		// As many lines as when it is kept, a moment later: the buttons under it
		// must not move away from a finger.
		if (this.keeps && $("kept").hidden) this.keeping("Save in the game before you leave: your place is not kept yet.");
		$("send").disabled = !this.host.hasGamedata();
		this.open("menu", $("resume"));
		this.takePicture();
	}

	// The pad's MENU: a game that is fast-forwarded is first back at its speed.
	menu() {
		if (this.fast && !this.paused) this.speed();
		else this.pause();
	}

	// Fast-forward on or off (core/fast_wasm.odin), which arrange shows.
	speed() {
		Atomics.add(this.host.ctl, CONTROL.FAST_WORD, 1);
	}

	// A state of the run was kept (web/store-worker.js), or, null, none can be.
	kept(state) {
		this.keeping(state ? "Your place is kept: you can close this page and continue later." : "Your place cannot be kept just now. Save in the game before you leave.");
	}

	keeping(text) {
		$("kept").textContent = text;
		$("kept").hidden = this.state !== "play";
	}

	continued(ok) {
		this.anew = !ok;
	}

	resume() {
		if (!this.paused) return;
		this.paused = false;
		this.pauses.at(-1)[1] = performance.now();
		$("menu").hidden = true;
		if (this.settings.full) this.fullscreen(true);
		document.getElementById("screen").focus({ preventScroll: true });
		this.hold(false);
		this.sound();
		this.wake(true);
	}

	// The page went out of sight, or came back: it waits for Resume, whose tap
	// also gives the sound back.
	visible(on) {
		if (!on) this.pause();
		else if (this.state === "busy") this.wake(true); // hiding the page took it
	}

	quit() {
		if (this.quitting) return;
		this.quitting = true;
		$("menu").hidden = true;
		this.working({ title: title(this.disc ?? ""), step: "Closing the game and storing its saves" });
		this.host.pushEvent(EV.QUIT);
		this.hold(false);
		setTimeout(() => this.leave(), QUIT_MS);
	}

	// play.js's end of the run: done {code}, and the error, if it had one.
	ended(done, error) {
		this.wake(false);
		if (this.quitting) return this.leave();
		this.hold(false);
		this.show("ended");
		$("kept").hidden = true;
		this.pad.setActive(false);
		const lines = (error ?? "") + this.host.log().slice(-2000);
		$("menu-title").textContent = done.code === 0 ? "The game ended" : "The game stopped";
		$("menu-text").textContent = done.code === 0 ? "" : plain(lines);
		$("menu-text").hidden = done.code === 0;
		$("resume").textContent = "Back to your games";
		for (const id of ["fast", "edit-open", "quit", "options", "menu-open"]) $(id).hidden = true;
		$("send").disabled = !this.host.hasGamedata();
		this.open("menu", $("resume"));
	}

	// A run cannot start twice in one page: back to the start screen is a
	// new load.
	leave() {
		location.reload();
	}

	// ---- the controls' editor, over the held game ----

	edit(on) {
		$("menu").hidden = on;
		$("edit").hidden = !on;
		this.pad.setEditing(on);
		this.editing();
	}

	editing() {
		const id = this.pad.picked;
		$("edit-name").textContent = id ? this.pad.nameOf(id) : "Drag a control. Pinch it to size it.";
		for (const b of ["edit-less", "edit-more", "edit-off"]) $(b).disabled = !id;
		$("edit-off").disabled ||= id === "menu"; // the way out of a game
		$("edit-off").textContent = id && this.pad.control(id).off ? "Show" : "Hide";
	}

	// ---- the phone ----

	// The game's AudioContext: the one a tap started at its rate, or null.
	audio(rate) {
		const mine = this.contexts?.find((c) => c.sampleRate === rate) ?? new AudioContext({ sampleRate: rate, latencyHint: "interactive" });
		for (const c of this.contexts ?? []) if (c !== mine) c.close().catch(() => {});
		this.contexts = null;
		this.context = mine;
		// A call, or another app's sound: iOS says "interrupted", then
		// "suspended", and lets the page go on by itself or on a tap.
		mine.addEventListener("statechange", () => {
			if (mine === this.context && !document.hidden) this.sound();
		});
		return mine;
	}

	sound() {
		const c = this.context;
		if (!c || this.paused || this.state !== "play" || c.state === "running" || c.state === "closed") return;
		c.resume().catch(() => {});
	}

	// Safari's audio session: "playback" sounds in silent mode too, and stops
	// other apps' sound; "auto" follows the silent switch.
	applyLoud() {
		if ("audioSession" in navigator) navigator.audioSession.type = this.settings.loud ? "playback" : "auto";
	}

	async wake(on) {
		this.awake = on;
		if (!on) {
			this.lock?.release().catch(() => {});
			this.lock = null;
			return;
		}
		if (this.lock && !this.lock.released) return;
		try {
			const lock = await navigator.wakeLock?.request("screen");
			if (this.awake) this.lock = lock;
			else lock?.release();
		} catch {
			// Low battery, or an old browser: the phone's own timeout.
		}
	}

	// Full screen with the pad in it, and the screen's turn, which Android
	// lets a page lock only there or in the installed app.
	async fullscreen(on) {
		try {
			if (on && document.fullscreenEnabled && !document.fullscreenElement && !installed()) {
				await document.documentElement.requestFullscreen({ navigationUI: "hide" });
			} else if (!on && document.fullscreenElement) await document.exitFullscreen();
			const o = screen.orientation;
			if (this.settings.turn === "auto") o?.unlock?.();
			else await o?.lock?.(this.settings.turn);
		} catch {
			// Refused: the page goes on as it is.
		}
	}
}
