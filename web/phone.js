// The phone's page, in place of play.html's own when the main pointer is a
// finger (isPhone; ?phone=1 or 0 says so for a test): a start screen with
// the stored discs as tiles, the play stage with the touch pad (web/pad.js),
// and a menu. play.js runs the disc as ever and calls in here where the two
// differ (attach has what this page calls in play.js).
//
// A disc is stored first (web/disc-worker.js), with its progress, then
// played as a stored one, so its first run is converted too. A disc with a
// state to continue from (web/store.js statesList) goes on from it on a tap,
// and Start over is a button of its own.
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
import { CONTROL, EV } from "./layout.js";
import { own } from "./own.js";
import { TouchPad } from "./pad.js";
import { forget, storedNames, storeRoom } from "./readers.js";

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
const DISCS = own("ps-recomp-discs"); // name -> {size, played: ms}
const SETTINGS = own("ps-recomp-phone");
const THUMBS = own("disc-pictures"); // Cache Storage; web/sw.js removes only its builds'

// ---- plain words ----

const title = (name) => name.replace(/\.(iso|bin|cue|img)$/i, "").replace(/_/g, " ");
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
		const names = [...text.matchAll(/^\s*FILE\s+(?:"([^"]+)"|(\S+))/gim)].map((m) => (m[1] ?? m[2]).split(/[\\/]/).pop());
		const missing = names.filter((n) => !files.some((f) => f.name.toLowerCase() === n.toLowerCase()));
		if (missing.length) return `This .cue file also needs ${missing.join(", ")}. Pick them all together: touch and hold one file, then tap the others.`;
	}
	return "";
}

export class Phone {
	constructor() {
		this.settings = load(SETTINGS, { full: ANDROID, turn: "auto", loud: false, noHint: false });
		this.host = null; // attach's
		this.state = "home"; // home, busy, play or ended
		this.paused = false;
		this.quitting = false;
		this.busy = null; // the work shown: {stop}
		this.disc = null; // the running stored disc's name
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
		this.pad = new TouchPad($("pad"), {
			onchange: () => this.host?.touchChanged(),
			picture: () => this.arrange(),
		});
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
		this.home();
	}

	refused(why) {
		const priv = "Open this page in the phone's own browser, up to date and not in a private tab.";
		$("refused").textContent = `This browser cannot run the player here. ${priv} (${why}.)`;
		$("refused").hidden = false;
		$("pick").hidden = true;
	}

	wire() {
		const tap = (id, f) => $(id).addEventListener("click", f);
		$("disc").addEventListener("change", (e) => this.pick([...e.target.files]));
		tap("play", () => this.playPicked(null));
		tap("play-on", () => this.playPicked(this.stateOf(this.host.image(this.files).name)));
		tap("unpick", () => this.unpick());
		tap("continue", () => this.playDisc($("continue").dataset.name, this.stateOf($("continue").dataset.name)));
		tap("busy-stop", () => this.busy?.stop?.());
		tap("busy-direct", () => this.busy?.direct?.());
		tap("resume", () => (this.state === "ended" ? this.leave() : this.resume()));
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
			if (x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) this.pause();
		});
		tap("menu-open", () => this.pause());
		this.wireOptions(tap);
		document.addEventListener("visibilitychange", () => this.visible(!document.hidden));
		addEventListener("pagehide", () => this.visible(false));
		addEventListener("popstate", () => {
			if (this.state === "home") return;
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
		$("opt-vibrate").hidden = !pad.canVibrate;
		$("opt-full").hidden = !document.fullscreenEnabled || installed();
		$("opt-turn").hidden = typeof screen.orientation?.lock !== "function";
		$("opt-loud").hidden = !("audioSession" in navigator);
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
			`It then opens full screen, without the browser's bars. Tap Share, then Add to Home Screen. ${this.discs ? "The app keeps its own discs, so add yours again there." : "Do this before you add discs: the app keeps its own."}` :
			"It then opens full screen from the home screen, with the discs you added here.";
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
		// Discs come first once there are some.
		this.discs = names.length;
		$(this.discs ? "pick" : "refused").after($("hint"));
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
			go.querySelector("small").textContent = state ? this.host.ago(state.time) : "";
			this.picture(go.querySelector("canvas"), last);
		}
		$("discs-title").hidden = names.length === 0;
		$("discs").replaceChildren(...names.map((n) => this.tile(n, info[n])));
	}

	tile(name, info) {
		const li = document.createElement("li");
		const play = document.createElement("button");
		play.type = "button";
		play.className = "ph-tile";
		const canvas = Object.assign(document.createElement("canvas"), { width: 320, height: 240 });
		const b = Object.assign(document.createElement("b"), { textContent: title(name) });
		const i = Object.assign(document.createElement("i"), { textContent: info?.size ? gigs(info.size) : "" });
		const state = this.states.get(name);
		const small = document.createElement("small");
		if (state) small.textContent = `Continue, ${this.host.ago(state.time)}`;
		else if (this.stale.includes(name)) small.textContent = "You saved in the game since it was last kept: start it and load your save";
		play.append(canvas, b, i, small);
		play.addEventListener("click", () => this.playDisc(name, this.stateOf(name)));
		const over = document.createElement("button");
		over.type = "button";
		over.className = "ph-over";
		over.textContent = "Start over";
		over.setAttribute("aria-label", `Start ${title(name)} over`);
		over.hidden = !state;
		over.addEventListener("click", () => this.playDisc(name));
		this.picture(canvas, name);
		// Two taps, so a thumb does not remove a disc by accident.
		const drop = document.createElement("button");
		drop.type = "button";
		drop.className = "ph-drop";
		drop.textContent = "Remove";
		drop.setAttribute("aria-label", `Remove ${title(name)}`);
		drop.addEventListener("click", async () => {
			if (!drop.classList.contains("sure")) {
				drop.classList.add("sure");
				drop.textContent = "Remove this disc?";
				setTimeout(() => {
					drop.classList.remove("sure");
					drop.textContent = "Remove";
				}, 4000);
				return;
			}
			try {
				await forget(name);
				await this.host.loadStates([name]);
				const all = load(DISCS, {});
				delete all[name];
				keep(DISCS, all);
				await caches.open(THUMBS).then((c) => c.delete(this.thumb(name))).catch(() => {});
			} catch (e) {
				this.problem("The disc was not removed", plain(`${e.name}: ${e.message}`));
			}
			this.home();
		});
		li.append(play, over, drop);
		return li;
	}

	// The run a disc is continued from, null when none is kept.
	stateOf(name) {
		return this.states.get(name)?.run ?? null;
	}

	// The last picture seen of a disc, taken at each pause; a plain disc
	// until there is one.
	thumb(name) {
		return new Request(`disc-picture/${encodeURIComponent(name)}`);
	}

	async picture(canvas, name) {
		const g = canvas.getContext("2d");
		g.fillStyle = "#08282b";
		g.fillRect(0, 0, 320, 240);
		for (const [r, c] of [[78, "#0f3d3e"], [26, "#ff6a33"], [11, "#08282b"]]) {
			g.fillStyle = c;
			g.beginPath();
			g.arc(160, 120, r, 0, 2 * Math.PI);
			g.fill();
		}
		try {
			const hit = await (await caches.open(THUMBS)).match(this.thumb(name));
			if (hit) g.drawImage(await createImageBitmap(await hit.blob()), 0, 0, 320, 240);
		} catch {
			// No Cache Storage: the plain disc stays.
		}
	}

	async takePicture() {
		if (!this.disc || !this.drew) return;
		try {
			const shot = this.host.capture();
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

	problem(head, text, ...buttons) {
		const box = $("problem");
		box.hidden = false;
		box.querySelector("h2").textContent = head;
		box.querySelector("p").textContent = text;
		box.querySelector(".ph-row").replaceChildren(...[...buttons, ["OK", () => {}]].map(([label, f]) => {
			const b = Object.assign(document.createElement("button"), { type: "button", textContent: label });
			b.addEventListener("click", () => {
				box.hidden = true;
				f();
			});
			return b;
		}));
		box.scrollIntoView({ block: "center" });
	}

	async pick(files) {
		$("disc").value = ""; // the same file can be picked again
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
		$("chosen").hidden = false;
		$("chosen").querySelector("h2").textContent = title(img.name);
		$("chosen").querySelector("p").textContent = this.stores ?
			`${gigs(size)}. It is copied into this browser first, so next time it starts from here.` :
			`${gigs(size)}. This tab cannot keep discs or saves (is it a private tab?). The disc plays from its file, this time only.`;
		const state = this.states.get(img.name);
		$("play-on").hidden = !state;
		if (state) $("play-on").textContent = `Continue, ${this.host.ago(state.time)}`;
		$("play").textContent = state ? "Start over" : "Play";
		$("pick").hidden = true;
		$("chosen").scrollIntoView({ block: "center" });
	}

	// A test version's free game (web/try.js). It is fetched the first time
	// and stored as a picked disc is; then it is one of the stored.
	async playFree({ name, files: parts }, get) {
		if (!this.host) return; // not isolated yet, or refused
		const disc = this.host.image(parts).name;
		this.tapped();
		if (this.stores && (await storedNames().catch(() => [])).includes(disc)) return this.playDisc(disc, this.stateOf(disc));
		const cut = new AbortController();
		const say = (at, total) => this.working({
			title: name, step: "Fetching the free game", part: total ? at / total : 0, text: total ? `${gigs(at)} of ${gigs(total)}` : "",
			note: "Keep this page open.", stop: () => cut.abort(), stopText: "Cancel",
		});
		say(0, 0);
		try {
			this.files = await get(say, cut.signal);
		} catch (e) {
			this.home();
			this.wake(false);
			if (!cut.signal.aborted) this.problem("The game was not fetched", "Check the connection, then try again.");
			return;
		}
		this.playPicked(null);
	}

	unpick() {
		this.files = null;
		$("chosen").hidden = true;
		$("pick").hidden = false;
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
		const step = "Step 1 of 2: copying the disc into this browser";
		const say = (done) => {
			const s = (performance.now() - t0) / 1000;
			const left = done > 0 && s > 2 ? `, about ${span((s * (size - done)) / done)} left` : "";
			this.working({ title: title(name), step, part: size ? done / size : 1, text: `${gigs(done)} of ${gigs(size)}${left}`, note: "Keep this page open.", stop, stopText: "Cancel", direct: () => {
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
				const all = load(DISCS, {});
				all[name] = { ...all[name], size };
				keep(DISCS, all);
				this.copied = true;
				this.playDisc(name, resume);
			} else if (data.error !== undefined) failed(`${data.error}: ${data.message}`);
			else say(data.done);
		};
		w.onerror = (e) => failed(e.message || "failed to load");
		w.postMessage({ name, files });
	}

	playDisc(name, resume = null) {
		this.tapped();
		this.disc = name;
		const all = load(DISCS, {});
		all[name] = { ...all[name], played: Date.now() };
		keep(DISCS, all);
		this.working({ title: title(name), step: "Starting the game" });
		this.host.playStored(name, resume);
	}

	// play.js playStored's conversion says the disc is not the port's
	// (web/port.js): text is its word on it. A disc just copied goes again.
	refused(name, text) {
		if (this.copied) forget(name).catch(() => {}).then(() => this.home());
		this.home();
		this.wake(false);
		this.problem("Not this game's disc", text);
	}

	// ---- work before the game ----

	// part: 0 to 1, or none for work whose length is not known.
	working({ title: head, step, part, text = "", note = "", stop, stopText = "", direct }) {
		if (this.state !== "busy") this.show("busy");
		this.busy = { stop, direct };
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
			step: `${this.copied ? "Step 2 of 2: g" : "G"}etting the game ready for this phone`,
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

	// Each animation frame. drew: the game has shown a picture.
	tick(now, drew) {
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
		this.pad.tick(now);
		if (this.paused || !this.context) return;
		if (this.context.state === "running") {
			if (this.quiet) this.toast("");
			this.quiet = 0;
		} else if (!this.quiet) this.quiet = now;
		else if (now - this.quiet > 1500 && $("toast").hidden) this.toast("Tap for sound");
	}

	// Whether the touch pad is the player's: no gamepad is connected.
	touchPad(gamepad) {
		const on = this.state === "play" && !gamepad;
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
		const p = this.pad.active || this.pad.editing ? L.picture : { x: 0, y: 0, w: L.w, h: L.h };
		Object.assign($("picture").style, { left: `${p.x}px`, top: `${p.y}px`, width: `${p.w}px`, height: `${p.h}px` });
		$("stage").classList.toggle("upright", L.portrait);
		Object.assign($("menu-open").style, { left: `${L.menu.x}px`, top: `${L.menu.y}px` });
		$("opacity").value = String(this.pad.settings.opacity[this.pad.orient()]);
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
		this.paused = true;
		this.pad.release();
		this.hold(true);
		this.context?.suspend().catch(() => {});
		this.wake(false);
		this.toast("");
		this.quiet = 0;
		$("send").disabled = !this.host.hasGamedata();
		$("menu").hidden = false;
		this.takePicture();
	}

	// A state of the run was kept (web/store-worker.js), or, null, none can be.
	kept(state) {
		$("kept").textContent = state ? "Your place is kept: you can close this page and continue later." : "Your place cannot be kept just now. Save in the game before you leave.";
		$("kept").hidden = this.state !== "play";
	}

	continued(ok) {
		this.anew = !ok;
	}

	resume() {
		if (!this.paused) return;
		this.paused = false;
		$("menu").hidden = true;
		if (this.settings.full) this.fullscreen(true);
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
		$("resume").textContent = "Back to your discs";
		for (const id of ["edit-open", "quit", "options", "menu-open"]) $(id).hidden = true;
		$("send").disabled = !this.host.hasGamedata();
		$("menu").hidden = false;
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
		$("menu-open").hidden = on;
		this.pad.setEditing(on);
		this.editing();
	}

	editing() {
		const id = this.pad.picked;
		$("edit-name").textContent = id ? this.pad.nameOf(id) : "Drag a control. Pinch it to size it.";
		for (const b of ["edit-less", "edit-more", "edit-off"]) $(b).disabled = !id;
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
