// The play page: picks the disc, makes the shared buffers (web/layout.js),
// runs play-worker.js, and on the main thread draws frames (web/present.js),
// plays the audio ring (web/audio.js) and feeds the keyboard and gamepads
// into the control buffer.
//
// The Worker never yields, so all of this goes through SharedArrayBuffers,
// which need cross-origin isolation. A server that sends COOP and COEP
// (tests/wasi/serve.py) gives it directly; elsewhere web/sw.js adds them
// and the page reloads once under it.
//
// Test mode, play.html?test=1[&wasm=<url>][&disc=<url>...][&env=<K=V>...]
// [&input=0][&store=url][&seconds=<n>][&convert=1]: runs that module (play.wasm by
// default) on the disc files read from those URLs, if any (the module's
// argument is the .cue among them, else the only one), with those
// environment variables. The files are copied into the browser's storage
// and read from there first, as a picked disc is, unless store=url.
// convert=1 first runs `play --convert-store` on the disc, which stores
// /data as Play does (playStored), and then the test run starts from that
// stored /data instead of an empty one, so it takes the native code a
// player's run takes. It needs a build with a commit (not -dirty), whose
// blobs play takes as cached; the report gives the conversion's
// convertMs, the functions it left as convertLeft, and its failure in
// errors.
// Only test mode has the fake standard gamepad, driven by window.testPad.
// Once the first frame is drawn the page presses A on it and the Z key for
// half a second each (not with input=0, which leaves emulation untouched),
// then, when the module exits or after <n> seconds (default 20), posts
// each file the module wrote, ring.pcm (every sample it queued) and the
// run's gamedata.tsv when it wrote one, to `file/<name>`, then
// window.testState() to `result`, both on the same origin
// (tests/wasi/serve.py --play).
//
// Netplay, &net=<room>&player=1|2 (tests/wasi/serve.py --net): the module
// plays that slot of a two-player session (PS_NET_PEER=<room>,
// PS_NET_PLAYER), and its datagrams go over a WebRTC data channel to the
// page with the other slot, found through the server's /signal in that
// room. Host candidates only, no STUN, and /signal answers loopback only:
// both pages on one machine.
// In test mode the files go to `file/p<N>/<name>` and the state to
// `result?player=<N>`.
//
// Save a report, for a player's bug: once a run starts the button opens a
// new GitHub issue in another tab, its body a short summary (commit, cores
// rounded as coresBucket does, the disc's title: its serial, never the
// file's name, median fps, seconds with audio dropouts, error count), a
// place for what went wrong, and the report itself (issueReport: fps and
// silent audio a second, errors, the log's tail cut to fit the URL); and it
// downloads ps-recomp-report-<title>-<date>.json, testState() without the
// browser's user agent or the player's file names, plus the game's title,
// the commit and the machine's rounded cores and memory, kept in case more
// is asked for. testState()'s history is one entry a second of the run
// (the last REPORT_SECONDS): frames presented, the page's animation frames
// (tick) and the frames the audio worklet played as silence for an empty
// ring. No backend exists (the site is static), so the player files it.
//
// Send game data, the run's gamedata.tsv (core/gamedata.odin, written
// every GAMEDATA_EVERY vblanks; the Worker posts each write): enabled once
// the first write arrives. The click shows a dialog with the file's size,
// its first rows and the issue's exact text, and says the issue is public;
// Cancel sends nothing. Open issue opens a new GitHub issue titled
// "Game data: <serial or disc id> <build>" (gamedataIssue) and downloads
// the file as it was shown, gzipped, for the player to drag in; a
// maintainer's game-data label then has .github/workflows/game-data.yml
// check it (tools/gamedata) and open a pull request adding it under games/.
import { PORT, portEnv, portLog, portRefused, portShow } from "./port.js";
import { SCANCODE_OF_CODE } from "./keys.js";
import { LEARN_OUT, learnArgs, learnDeliver, learnSeed, VU_OUT, vuArgs, vuSeed } from "./learn.js";
import { AUDIO, CONTROL, EV, NET, PAD, PRESENT, errorText } from "./layout.js";
import { serveLink } from "./net.js";
import { gsGpuStart } from "./gs-gpu-page.js";
import { isPhone, Phone } from "./phone.js";
import { Present } from "./present.js";
import { forget, storedNames } from "./readers.js";
import { own, TRY } from "./own.js";
import { drawing, tryCommit, tryGpu, tryShow } from "./try.js";

const $ = (id) => document.getElementById(id);
const params = new URLSearchParams(location.search);
const test = params.get("test") === "1";
// The phone's page (web/phone.js): its start screen, touch pad and menu. Null
// with a mouse, where the page below is all, but in a test version.
const phone = isPhone(params) || (TRY && !test && params.get("phone") !== "0") ? new Phone(isPhone(params)) : null;
const errors = [];
const violation = (e) => errors.push(`csp: ${e.effectiveDirective} blocked ${e.blockedURI || "inline"}`);
document.addEventListener("securitypolicyviolation", violation);

// The worker posts its output a line at a time, thousands of lines while a
// game boots. Each line is appended as its own text node, and the log
// scrolls at most once a frame (tick): scrolling reads the log's height,
// which lays out the whole log, so doing it per line made the page's thread
// fall seconds behind and starved netplay's data channel.
let logMoved = false;
function log(text) {
	$("log").append(text);
	logMoved = true;
}

function scrollLog() {
	if (!logMoved) return;
	logMoved = false;
	$("log").scrollTop = $("log").scrollHeight;
}

// Cross-origin isolation, through web/sw.js when the server does not send
// the headers. Resolves to whether the page is isolated and has
// SharedArrayBuffer.
async function isolate() {
	if (crossOriginIsolated) {
		// Another build's worker, of a folder above this one, isolates this
		// page too, but keeps none of it for offline: this folder's own takes
		// the page over (sw.js claims it).
		const by = navigator.serviceWorker?.controller;
		if (by && by.scriptURL !== new URL("sw.js", location.href).href) navigator.serviceWorker.register("sw.js").catch((e) => errors.push(`service worker: ${e.message}`));
		if (typeof SharedArrayBuffer === "function") return true;
		// A reload cannot help: the browser withholds it even when isolated.
		return refuse("The page is cross-origin isolated, but this browser does not provide SharedArrayBuffer");
	}
	const KEY = own("ps-recomp-sw-reload");
	if (navigator.serviceWorker && !sessionStorage.getItem(KEY)) {
		try {
			await navigator.serviceWorker.register("sw.js");
			await navigator.serviceWorker.ready;
			sessionStorage.setItem(KEY, "1");
			location.reload();
			return new Promise(() => {}); // the reload takes over
		} catch (e) {
			errors.push(`service worker: ${e.message}`);
		}
	}
	sessionStorage.removeItem(KEY);
	return refuse(window.isSecureContext ? "The page could not be cross-origin isolated" :
		"The page is not in a secure context (use https or localhost), so it cannot be cross-origin isolated");
}

// Shows why the player cannot run. Returns false, for isolate().
function refuse(why) {
	$("isolation").textContent = `${why}. The player needs SharedArrayBuffer, which only an isolated page has.`;
	$("isolation").hidden = false;
	phone?.refused(why);
	return false;
}

// The shared buffers, made once the page is isolated (SharedArrayBuffer
// does not exist before).
let shared = null;
let ctl = null;
let ctlView = null;
let tickAt = null; // CONTROL.TICK_AT

function makeShared() {
	shared = {
		control: new SharedArrayBuffer(CONTROL.SIZE),
		audio: new SharedArrayBuffer(AUDIO.SIZE),
		present: new SharedArrayBuffer(PRESENT.SIZE),
	};
	ctl = new Int32Array(shared.control);
	ctlView = new DataView(shared.control);
	tickAt = new BigInt64Array(shared.control, CONTROL.TICK_AT, 1);
	const P = new Int32Array(shared.present, 0, PRESENT.SLOTS / 4);
	Atomics.store(P, PRESENT.LATEST_WORD, -1);
	Atomics.store(P, PRESENT.READING_WORD, -1);
}

// ---- netplay ----

const netRoom = params.get("net");
const netPlayer = params.get("player") ?? "1";
let netLink = null;

// The signal server's queue for this page: post sends a message to the
// other page, next waits for one from it.
function signalBox() {
	const url = `signal?room=${encodeURIComponent(netRoom)}&peer=${netPlayer}`;
	return {
		async post(m) {
			const r = await fetch(url, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(m) });
			if (!r.ok) throw new Error(`net: signal: ${r.status}`);
		},
		async next() {
			for (;;) {
				const r = await fetch(url);
				if (r.status === 200) return r.json();
				if (r.status !== 204) throw new Error(`net: signal: ${r.status}`);
			}
		},
	};
}

// connect for serveLink (web/net.js): a data channel to the other page,
// unordered and never resent, as UDP. Player 1 offers, player 2 answers;
// each sends its description once ICE gathering is done, so the candidates
// go with it.
async function connectPeer(_bind, _peer, deliver) {
	const box = signalBox();
	const pc = new RTCPeerConnection({ iceServers: [] });
	const gathered = () =>
		new Promise((resolve) => {
			const check = () => pc.iceGatheringState === "complete" && resolve();
			pc.addEventListener("icegatheringstatechange", check);
			check();
		});
	let channel;
	const wire = (c) => {
		channel = c;
		c.binaryType = "arraybuffer";
		c.onmessage = (e) => deliver(new Uint8Array(e.data));
	};
	if (netPlayer === "1") {
		wire(pc.createDataChannel("net", { ordered: false, maxRetransmits: 0 }));
		await pc.setLocalDescription(await pc.createOffer());
		await gathered();
		await box.post({ sdp: pc.localDescription });
		await pc.setRemoteDescription((await box.next()).sdp);
	} else {
		const offered = new Promise((resolve) => pc.addEventListener("datachannel", (e) => resolve(e.channel), { once: true }));
		await pc.setRemoteDescription((await box.next()).sdp);
		await pc.setLocalDescription(await pc.createAnswer());
		await gathered();
		await box.post({ sdp: pc.localDescription });
		wire(await offered);
	}
	if (channel.readyState !== "open") {
		await new Promise((resolve, reject) => {
			channel.onopen = resolve;
			channel.onclose = () => reject(new Error("net: the data channel closed before it opened"));
		});
	}
	channel.onclose = () => log("net: the data channel closed\n");
	return {
		// A datagram the channel cannot take now is dropped, as a socket's
		// would be; the protocol resends.
		send(d) {
			if (channel.readyState === "open" && channel.bufferedAmount < 1 << 16) channel.send(d);
		},
		close() {
			pc.close();
		},
	};
}

// The NET buffer for the Worker, and the link that serves it; env gets
// the module's netplay settings. Throws when the page cannot play.
function startNet(env) {
	if (!crossOriginIsolated) throw new Error("net: the page is not cross-origin isolated, so netplay cannot run");
	if (!/^[\w-]{1,64}$/.test(netRoom)) throw new Error(`net: not a room name: ${netRoom}`);
	if (netPlayer !== "1" && netPlayer !== "2") throw new Error(`net: player ${netPlayer} is not 1 or 2`);
	const buffer = new SharedArrayBuffer(NET.SIZE);
	netLink = serveLink(buffer, connectPeer);
	netLink.done.catch((e) => {
		errors.push(String(e?.message ?? e));
		log(`${e?.message ?? e}\n`);
	});
	env.PS_NET_PEER = netRoom;
	env.PS_NET_PLAYER = netPlayer;
	return buffer;
}

// ---- the disc ----

let files = [];

// The file play is given: the .cue when there is one, else the only one.
function image(list) {
	return list.find((f) => /\.cue$/i.test(f.name)) ?? (list.length === 1 ? list[0] : null);
}

function pick(list) {
	files = [...list];
	const img = image(files);
	$("picked").textContent = img ? `Disc: ${img.name}` + (files.length > 1 ? ` (+${files.length - 1} files)` : "") :
		"Pick one image, or a .cue together with its track files.";
	$("start").disabled = !img || worker !== null;
	showStates();
}

// Plays a picked disc: a new start, or resume, a run to continue. store:
// whether it is copied into the store as it starts.
function playPicked(resume = null, list = files, store = canStore) {
	const { name } = image(list);
	start({ wasm: "play.wasm", args: [`/disc/${name}`], files: list, store: store ? name : undefined, disc: name, keepState: canStore, resume });
}

// The disc's copy into the store so far; hidden once it is over.
function onCopy({ at, total }) {
	const mib = (n) => Math.round(n / 2 ** 20);
	$("copy").hidden = at >= total;
	$("copy-text").textContent = `Storing the disc: ${mib(at)} of ${mib(total)} MiB (${Math.floor((at / total) * 100)}%)`;
}

// ---- stored discs ----

const canStore = typeof navigator.storage?.getDirectory === "function";
let storeInfo = null; // how the running disc is read: the Worker's {store}

// ---- states to continue from ----

let states = []; // web/store.js statesList: the newest of each disc's runs
let staleStates = []; // discs whose states are older than their memory cards
let stored = []; // the stored discs' names

// Asks a Worker of its own for the states, which first makes what a run cut
// short left in its journal (web/store-worker.js); forget: discs whose
// states go. Not while a disc runs.
function loadStates(forget = []) {
	if (!canStore || worker !== null || PORT) return Promise.resolve(); // start: a port has none
	return new Promise((resolve) => {
		const w = new Worker("store-worker.js", { type: "module" });
		const end = (why) => {
			w.terminate();
			if (why) log(`The states to continue from cannot be read (${why}).\n`);
			showStates();
			resolve();
		};
		w.onmessage = ({ data }) => {
			if (data.states) {
				states = data.states.list;
				staleStates = data.states.stale;
			}
			end(data.failed);
		};
		w.onerror = (e) => end(e.message || "worker failed to load");
		w.postMessage({ list: true, forget });
	});
}

const ago = (time) => {
	const min = Math.max(0, Math.round((Date.now() - time) / 60000));
	return min < 1 ? "just now" : min < 60 ? `${min} min ago` : new Date(time).toLocaleString();
};

// Lists them, each with Continue: for a stored disc at once, for another
// once it is picked again (a page may not keep a picked file).
function showStates() {
	const list = $("states");
	const img = image(files);
	const items = states.map(({ disc, run, time }) => {
		const li = document.createElement("li");
		const here = stored.includes(disc);
		const picked = !here && img?.name === disc;
		if (!here && !picked) {
			li.textContent = `Pick ${disc} again to continue it (${ago(time)}).`;
			return li;
		}
		const go = document.createElement("button");
		go.type = "button";
		go.textContent = `Continue ${disc} (${ago(time)})`;
		go.disabled = worker !== null;
		go.addEventListener("click", () => {
			askPersist();
			if (here) playStored(disc, run);
			else playPicked(run);
		});
		li.append(go);
		return li;
	});
	for (const disc of staleStates) {
		if (states.some((s) => s.disc === disc)) continue;
		const li = document.createElement("li");
		li.textContent = `${disc}: its memory card was written after the last state, so start it and load your save.`;
		items.push(li);
	}
	list.replaceChildren(...items);
	list.hidden = items.length === 0;
}

// Asked on a click: some browsers grant it only on a user gesture. Without
// it a browser may clear the store when space is short, or, as Safari does,
// after some days without a visit.
let persisted = null;
function askPersist() {
	if (canStore) navigator.storage.persist?.().then((ok) => (persisted = ok)).catch(() => {});
}

// Lists the stored discs, each with Play and Forget, while nothing runs.
async function showStored() {
	if (!canStore) return;
	const list = $("stored");
	let names;
	try {
		names = stored = await storedNames();
	} catch (e) {
		errors.push(`stored discs: ${e.message}`);
		return;
	}
	list.replaceChildren(...names.map((name) => {
		const li = document.createElement("li");
		const play = document.createElement("button");
		play.type = "button";
		play.textContent = `Play ${name} (stored)`;
		play.disabled = worker !== null;
		play.addEventListener("click", () => {
			askPersist();
			playStored(name);
		});
		const drop = document.createElement("button");
		drop.type = "button";
		drop.textContent = "Forget";
		drop.disabled = worker !== null;
		drop.addEventListener("click", () => forget(name).catch((e) => log(`Forget ${name}: ${e.message}\n`)).then(() => loadStates([name])).then(showStored));
		li.append(play, " ", drop);
		return li;
	}));
	list.hidden = names.length === 0;
	showStates();
}

// The build's commit (commit.txt), null for a dev build (-dirty) or none:
// play keys stored native code by it and stores none for a dev build.
let commit = null;

// Runs `play --convert-store` in a Worker: message() is its message but
// for the module, on(data) gets what it posts, and stop() ends it. A
// function the compiler cannot compile ends the module with a trap. The next
// Worker then converts all but that one, which the interpreter runs, so it
// costs its own native code and not the game's: up to CONVERT_TRIES times,
// after which the conversion has failed. done has them all as left.
const CONVERT_TRIES = 12;
function conversion(message, on) {
	const left = [];
	let conv = null;
	const go = () => {
		conv = new Worker("play-worker.js", { type: "module" });
		conv.onmessage = ({ data }) => {
			if (data.failing && !left.includes(data.failing) && left.length < CONVERT_TRIES) {
				conv.terminate();
				left.push(data.failing);
				on({ log: `${data.failing.toString(16).padStart(8, "0")} cannot be converted; converting the rest\n` });
				go();
			} else {
				on(data.done !== undefined ? { ...data, left } : data);
			}
		};
		conv.onerror = (e) => on({ error: e.message || "worker failed to load" });
		const { env = {}, ...msg } = message();
		conv.postMessage({ ...msg, wasm: "play.wasm", env: left.length > 0 ? { ...env, PS_CONVERT_SKIP: left.map((pc) => pc.toString(16)).join(",") } : env, failSaves: false, memoryMax, ...shared });
	};
	go();
	return () => conv.terminate();
}

// What the log says of the functions a conversion left, "" for none.
const leftNote = (left) => left.length === 0 ? "" : `${left.length} function${left.length > 1 ? "s" : ""} of this game cannot be converted and ${left.length > 1 ? "are" : "is"} interpreted: ${left.map((pc) => pc.toString(16).padStart(8, "0")).join(" ")}.\n`;

// Plays a stored disc. First a Worker runs `play --convert-store`, which
// converts the disc's code to native code and stores it in /data unless
// this build's is there already; then the game starts and takes it.
// While it converts the page shows the time so far and Skip, which stops
// the conversion and plays the disc interpreted now; it is tried again on
// the next Play. A failed conversion stores nothing (failSaves: false)
// and the game starts interpreted. Once the Worker says {saving} it is
// writing /data, so Skip goes away and the page waits for it. resume: the
// run to continue (statesList), null for a new start.
//
// A port's page (web/port.js) does the same for a disc just picked, whose
// files are given: they are stored as the conversion reads them. A port's
// first run is so converted too, its patches in it.
// carry: play-worker.js's.
function playStored(name, resume = null, files = null, carry = null) {
	let from = files ? { files, store: name } : { stored: name };
	const play = () => start({ wasm: "play.wasm", args: [`/disc/${name}`], ...from, disc: name, keepState: true, resume, carry });
	if (commit === null) return play();
	$("start").disabled = true;
	for (const b of $("stored").querySelectorAll("button")) b.disabled = true;
	const box = $("convert");
	const skip = $("skip");
	const t0 = performance.now();
	let last = "";
	const show = () => {
		const seconds = Math.round((performance.now() - t0) / 1000);
		$("convert-text").textContent = `Converting ${name} to native code (${seconds} s)${last ? `: ${last}` : ""}`;
		phone?.converting({ seconds, last, skip: skip.hidden ? null : skip.onclick });
	};
	const timer = setInterval(show, 1000);
	let over = false;
	const finish = (note, then = play) => {
		if (over) return;
		over = true;
		clearInterval(timer);
		stop();
		box.hidden = true;
		skip.onclick = null;
		then(); // clears the log, so the note goes after
		if (note) log(note);
	};
	skip.hidden = false;
	const stop = conversion(() => ({ args: ["--convert-store", `/disc/${name}`], ...from, env: portEnv() }), (data) => {
		if (data.store !== undefined) {
			if (files && data.store.kind === "opfs") from = { stored: name };
			onStore(data.store);
		} else if (data.log !== undefined) {
			portLog(data.log);
			const line = data.log.trim().split("\n").pop();
			if (line) last = line;
			show();
		} else if (data.saving !== undefined) {
			skip.hidden = true;
			show();
		} else if (data.done !== undefined) {
			if (portRefused(data.done.code)) {
				finish("", () => {});
				$("start").disabled = false;
				if (phone) {
					$("port-note").hidden = true; // the phone's page says it in its own box
					phone.notThis(name, $("port-note").textContent);
				}
				return (files ? forget(name).catch(() => {}) : Promise.resolve()).then(showStored);
			}
			finish(data.done.code === 0 ? leftNote(data.left) : `The native code was not made (${last || `exit ${data.done.code}`}); this run is interpreted.\n`);
		} else if (data.error !== undefined) {
			finish(`The native code was not made (${data.error.split("\n")[0]}); this run is interpreted.\n`);
		}
	});
	skip.onclick = () => finish("Conversion skipped; this run is interpreted.\n");
	show();
	box.hidden = false;
}

// The Worker's word on the disc: stored, or why not.
function onStore(info) {
	storeInfo = info;
	$("copy").hidden = true;
	if (info.error) log(`The disc is not stored (${info.error}); it is read as ${info.kind === "file" ? "picked" : "served"} instead.\n`);
	showStored();
}

// ---- the keyboard ----

// Pushes an event into the control ring; drops it when the ring is full.
function pushEvent(type, a = 0, b = 0, c = 0) {
	const w = Atomics.load(ctl, CONTROL.RING_WRITE_WORD);
	const r = Atomics.load(ctl, CONTROL.RING_READ_WORD);
	if (((w - r) | 0) >= CONTROL.RING_LEN) return;
	const at = CONTROL.RING + (w & (CONTROL.RING_LEN - 1)) * CONTROL.EVENT_SIZE;
	ctlView.setInt32(at, type, true);
	ctlView.setInt32(at + 4, a, true);
	ctlView.setInt32(at + 8, b, true);
	ctlView.setInt32(at + 12, c, true);
	Atomics.store(ctl, CONTROL.RING_WRITE_WORD, (w + 1) | 0);
}

function onKey(e) {
	const scancode = SCANCODE_OF_CODE.get(e.code);
	if (scancode === undefined) return;
	e.preventDefault();
	pushEvent(e.type === "keydown" ? EV.KEYDOWN : EV.KEYUP, scancode, e.repeat ? 1 : 0);
}

function wireKeyboard(canvas) {
	canvas.addEventListener("keydown", onKey);
	canvas.addEventListener("keyup", onKey);
	canvas.addEventListener("focus", () => Atomics.store(ctl, CONTROL.FOCUS_WORD, 1));
	canvas.addEventListener("blur", () => Atomics.store(ctl, CONTROL.FOCUS_WORD, 0));
	canvas.addEventListener("pointerdown", () => canvas.focus());
}

// ---- gamepads ----

// SDL_GameControllerButton of each standard-mapping button index.
// Standard: 0 A, 1 B, 2 X, 3 Y, 4 LB, 5 RB, 6 LT, 7 RT, 8 back, 9 start,
// 10 LS, 11 RS, 12-15 up down left right, 16 guide. LT and RT are axes.
const SDL_BUTTON_OF_STANDARD = [0, 1, 2, 3, 9, 10, -1, -1, 4, 6, 7, 8, 11, 12, 13, 14, 5];
// SDL_GameControllerType: XBOXONE 2, PS4 4, NINTENDO_SWITCH_PRO 5, PS5 7.
const PS5_PRODUCTS = new Set(["0ce6", "0df2"]);

function padType(id) {
	// Chromium: "... (STANDARD GAMEPAD Vendor: 054c Product: 09cc)";
	// Firefox: "054c-09cc-...".
	const m = /Vendor: ([0-9a-f]{4}) Product: ([0-9a-f]{4})/i.exec(id) ?? /^([0-9a-f]{1,4})-([0-9a-f]{1,4})-/i.exec(id);
	if (!m) return 0;
	const vendor = m[1].padStart(4, "0").toLowerCase(), product = m[2].padStart(4, "0").toLowerCase();
	if (vendor === "045e") return 2;
	if (vendor === "054c") return PS5_PRODUCTS.has(product) ? 7 : 4;
	if (vendor === "057e") return 5;
	return 0;
}

const encoder = new TextEncoder();
let nextInstance = 0;
// Per slot: the browser pad's index there (or null), and the last rumble
// request seen.
const slots = Array.from({ length: CONTROL.PADS_MAX }, () => ({ index: null, rumbleSeq: 0 }));

const padAt = (i) => CONTROL.PADS + i * CONTROL.PAD_SIZE;
const axis = (v) => Math.max(-32768, Math.min(32767, Math.round(v * 32767)));

function connect(i, pad) {
	const at = padAt(i);
	new Uint8Array(shared.control, at, CONTROL.PAD_SIZE).fill(0);
	ctlView.setInt32(at + PAD.INSTANCE, nextInstance++, true);
	ctlView.setInt32(at + PAD.TYPE, pad.type ?? padType(pad.id), true);
	ctlView.setInt32(at + PAD.RUMBLE_OK, pad.vibrationActuator ? 1 : 0, true);
	const name = encoder.encode(pad.id.replace(/\s*\(.*\)\s*$/, "") || "Gamepad").slice(0, PAD.NAME_MAX);
	new Uint8Array(shared.control, at + PAD.NAME, name.length).set(name);
	slots[i].index = pad.index;
	slots[i].rumbleSeq = 0;
	write(i, pad);
	Atomics.store(ctl, (at + PAD.CONNECTED) / 4, 1);
}

function disconnect(i) {
	Atomics.store(ctl, (padAt(i) + PAD.CONNECTED) / 4, 0);
	slots[i].index = null;
}

// The pad's buttons and axes into slot i, and its rumble requests out.
function write(i, pad) {
	const at = padAt(i);
	let buttons = 0;
	pad.buttons.forEach((b, s) => {
		const sdl = SDL_BUTTON_OF_STANDARD[s] ?? -1;
		if (sdl >= 0 && b.pressed) buttons |= 1 << sdl;
	});
	ctlView.setUint32(at + PAD.BUTTONS, buttons >>> 0, true);
	const a = pad.axes;
	const values = [a[0] ?? 0, a[1] ?? 0, a[2] ?? 0, a[3] ?? 0, pad.buttons[6]?.value ?? 0, pad.buttons[7]?.value ?? 0];
	values.forEach((v, k) => ctlView.setInt16(at + PAD.AXES + k * 2, axis(v), true));
	const seq = Atomics.load(ctl, (at + PAD.RUMBLE_SEQ) / 4);
	if (seq !== slots[i].rumbleSeq) {
		slots[i].rumbleSeq = seq;
		pad.vibrationActuator?.playEffect("dual-rumble", {
			duration: ctlView.getInt32(at + PAD.RUMBLE_MS, true),
			strongMagnitude: ctlView.getInt32(at + PAD.RUMBLE_LO, true) / 0xffff,
			weakMagnitude: ctlView.getInt32(at + PAD.RUMBLE_HI, true) / 0xffff,
		}).catch(() => {});
	}
}

// Test mode's fake standard gamepad: the gate sets window.testPad.buttons
// (17 booleans) and .axes (4 numbers in -1..1).
function fakePad() {
	const t = window.testPad;
	if (!t) return null;
	return {
		id: "Test pad (STANDARD GAMEPAD Vendor: 045e Product: 0000)",
		index: -1,
		mapping: "standard",
		connected: true,
		buttons: Array.from({ length: 17 }, (_, k) => ({ pressed: !!t.buttons?.[k], value: t.buttons?.[k] ? 1 : 0 })),
		axes: Array.from({ length: 4 }, (_, k) => t.axes?.[k] ?? 0),
		vibrationActuator: null,
	};
}

function pollPads() {
	const pads = [...(navigator.getGamepads?.() ?? [])].filter((p) => p && p.connected && p.mapping === "standard");
	if (test) {
		const fake = fakePad();
		if (fake) pads.unshift(fake);
	}
	// The touch pad is there while no gamepad is.
	if (phone?.touchPad(pads.length > 0)) pads.push(phone.pad.gamepad);
	const byIndex = new Map(pads.map((p) => [p.index, p]));
	slots.forEach((s, i) => {
		if (s.index !== null && !byIndex.has(s.index)) disconnect(i);
	});
	for (const pad of pads) {
		const i = slots.findIndex((s) => s.index === pad.index);
		if (i >= 0) {
			write(i, pad);
			continue;
		}
		const free = slots.findIndex((s) => s.index === null);
		if (free >= 0) connect(free, pad);
	}
}

// The touch pad's state into its slot, from inside the touch event.
function touchChanged() {
	const i = slots.findIndex((s) => s.index === phone.pad.gamepad.index);
	if (i >= 0) write(i, phone.pad.gamepad);
}

// ---- audio ----

let audioContext = null;
const audioStats = { frames: 0, rms: 0, reports: 0, silent: 0 };

async function startAudio(rate) {
	try {
		audioContext?.close();
		// A phone starts sound only from a tap, so its page has one ready.
		audioContext = phone?.audio(rate) ?? new AudioContext({ sampleRate: rate, latencyHint: "interactive" });
		await audioContext.audioWorklet.addModule("audio.js");
		const node = new AudioWorkletNode(audioContext, "ring", {
			numberOfInputs: 0,
			outputChannelCount: [2],
			processorOptions: { audio: shared.audio },
		});
		node.port.onmessage = ({ data }) => {
			audioStats.frames += data.frames;
			audioStats.rms = Math.max(audioStats.rms, data.rms);
			audioStats.reports++;
			audioStats.silent += data.silent;
		};
		node.connect(audioContext.destination);
		await audioContext.resume();
	} catch (e) {
		errors.push(`audio: ${e.message}`);
		log(`audio: ${e.message}\n`);
	}
}

// ---- running ----

let worker = null;
let present = null;
// ?gpu=1: the WebGPU GS draws PS2 games where the browser has it, from their
// first frame; gpu=later: once it is ready, as a test version does by itself
// (web/try.js).
const gpuWanted = params.get("gpu");
let gpu = null; // web/gs-gpu-page.js's, for the run
// How long a game's start waits for the graphics chip, at most (gpuhold= for
// tests, in ms).
const GPU_HOLD_MS = Number(params.get("gpuhold") ?? 6000);
let done = null;
let startedAt = 0; // performance.now() at start()
let firstPresentMs = null; // from start() to the first frame seen
let endedAt = null; // performance.now() when done was set
let written = []; // test mode: [name, bytes] of the module's files
let gamedata = null; // the run's gamedata.tsv as last written (Uint8Array)

function onMessage({ data }) {
	if (data.log !== undefined) {
		portLog(data.log);
		return log(data.log);
	}
	if (data.csp !== undefined) return errors.push(data.csp);
	if (data.title !== undefined) {
		document.title = data.title || "ps-recomp player";
		return;
	}
	if (data.audio !== undefined) return startAudio(data.audio);
	if (data.saved !== undefined) return phone?.saved(data.saved);
	if (data.carried !== undefined) return phone?.carried(data.carried);
	if (data.bands !== undefined) return void (how.bands = data.bands);
	if (data.compiled !== undefined) return void (how.compiled += data.compiled);
	if (data.gamedata !== undefined) {
		gamedata = data.gamedata;
		$("send").disabled = false;
		return;
	}
	if (data.store !== undefined) return onStore(data.store);
	if (data.copy !== undefined) return onCopy(data.copy);
	if (data.kept !== undefined) return onKept(data.kept);
	if (data.unkept !== undefined) {
		keptInfo.failed = data.unkept;
		phone?.kept(null);
		log(`No state to continue from is kept now: ${data.unkept}.\n`);
		return;
	}
	if (data.continued !== undefined) {
		keptInfo.continued = data.continued;
		phone?.continued(data.continued.ok);
		log(data.continued.ok ? `Continued from frame ${data.continued.frame}.\n` : "The state could not be continued; the game starts anew.\n");
		return;
	}
	if (data.learn !== undefined) return learnCompile(data.learn);
	if (data.vu !== undefined) return vuConvert(data.vu);
	if (data.fullscreen !== undefined) {
		if (phone) return; // its own menu does that, with the pad in it
		if (data.fullscreen && !document.fullscreenElement) (gpu?.picture ?? $("screen")).requestFullscreen?.().catch(() => {});
		else if (!data.fullscreen && document.fullscreenElement) document.exitFullscreen().catch(() => {});
		return;
	}
	if (data.error !== undefined) {
		errors.push(data.error);
		log(`\n${data.error}\n`);
		done = { code: -1, ...data.times };
		endedAt = performance.now();
		written = data.files ?? [];
	} else if (data.done !== undefined) {
		done = data.done;
		endedAt = performance.now();
		written = data.files ?? [];
		log(`\nExited with code ${done.code}.\n`);
	} else {
		return;
	}
	gpu?.stop();
	log("Reload the page to play again.\n");
	audioContext?.close();
	audioContext = null;
	phone?.ended(done, errors.at(-1));
}

const how = { bands: 0, compiled: 0 }; // what the play Worker said, for the speed line
// The phone page's "Show speed" line: how the run keeps up, who draws, how
// many threads the software GS has, and how much of the game's code is
// compiled.
function speedLine(rate) {
	return `${Math.round(rate.fps)} fps, ${Math.round(rate.onTime)}% on time\n${gpu?.shown ? "graphics chip" : "processor"} draws, ` +
		`threads: ${how.bands > 1 ? how.bands : "no"}, compiled: ${how.compiled > 0 ? how.compiled : "no"}`;
}

// The states the run has kept: how many, the last one's {frame, time, bytes,
// wrote, ms}, why one was not, and how a continue went.
const keptInfo = { count: 0, last: null, failed: null, continued: null };
function onKept(kept) {
	keptInfo.count++;
	keptInfo.last = kept;
	$("kept").textContent = `Kept to continue from at ${new Date(kept.time).toLocaleTimeString()}.`;
	$("kept").hidden = false;
	phone?.kept(kept);
}

// The page is going out of sight, perhaps for good: a phone may end it with
// no other word. The run keeps a state at its next vblank.
function hiding() {
	if (ctl && worker && done === null) Atomics.add(ctl, CONTROL.SAVE_WORD, 1);
}
document.addEventListener("visibilitychange", () => document.visibilityState === "hidden" && hiding());
addEventListener("pagehide", hiding);

// The most pages the module's memory may take (web/wasi.js makeMemory): 1
// GiB on a phone or tablet, whose browser gives a tab about 2 GiB in all and
// may count or refuse a larger reservation. An iPad says it is a Mac.
const HANDHELD = /iPhone|iPad|iPod|Android|Mobile/.test(navigator.userAgent) || (/Macintosh/.test(navigator.userAgent) && navigator.maxTouchPoints > 1);
const memoryMax = params.has("memory") ? Number(params.get("memory")) * 16 : HANDHELD ? 16384 : 65536;

// &keep=<seconds>: a state that often, for tests/wasi/kill.mjs.
const KEEP_MS = params.has("keep") ? Number(params.get("keep")) * 1000 : undefined;

// A mid-run compile the play Worker asked for: a learned compile
// (web/learn.js LearnImports, `play --learned <psx | ee>`) or a VU
// conversion (VuImports, `play --convert-vu`). Each runs in a Worker of its
// own (an `out` run) and hands its blob to the play Worker. Its log goes to
// the page's; the instantiate's time is said, for the cost of a mid-run
// compile on this browser. One Worker of each kind runs at a time: a new
// compile of that kind, or a new run (start), ends the one before, whose
// blob would be dropped anyway (its generation is not the one in flight).
const convs = { learn: null, vu: null };
function convStop() {
	for (const kind in convs) {
		convs[kind]?.terminate();
		convs[kind] = null;
	}
}
// what names the compile in the log; noun, in learnDeliver's.
function convRun(kind, what, noun, args, seed, transfer, outName, buffer, gen) {
	convs[kind]?.terminate();
	const t0 = performance.now();
	const conv = new Worker("play-worker.js", { type: "module" });
	convs[kind] = conv;
	let over = false;
	const finish = (blob) => {
		if (over) return;
		over = true;
		conv.terminate();
		if (convs[kind] === conv) convs[kind] = null;
		learnDeliver(buffer, blob, log, gen, noun);
	};
	conv.onmessage = ({ data }) => {
		if (data.log !== undefined) {
			log(data.log);
		} else if (data.done !== undefined) {
			const files = new Map(data.files ?? []);
			log(`play: mid-run ${what}: exit ${data.done.code}, ${Math.round(performance.now() - t0)} ms (worker start, fetch and compile ${data.done.compileMs} ms, run ${data.done.runMs} ms)\n`);
			finish(data.done.code === 0 ? (files.get(outName) ?? null) : null);
		} else if (data.error !== undefined) {
			log(`play: mid-run ${what} failed: ${data.error.split("\n")[0]}\n`);
			finish(null);
		}
	};
	conv.onerror = (e) => {
		log(`play: mid-run ${what} failed: ${e.message || "worker failed to load"}\n`);
		finish(null);
	};
	conv.onmessageerror = () => {
		log(`play: mid-run ${what} failed: a message from its worker could not be read\n`);
		finish(null);
	};
	conv.postMessage({ wasm: "play.wasm", args, out: true, seed, memoryMax }, transfer);
}
function learnCompile({ records, interp, buffer, gen, cpu }) {
	convRun("learn", "learned compile", "learned", learnArgs(cpu).slice(1), learnSeed(records, interp), [records.buffer, interp.buffer], LEARN_OUT, buffer, gen);
}
function vuConvert({ exe, vu0, vu1, buffer, gen }) {
	convRun("vu", "VU conversion", "VU", vuArgs(vu0, vu1).slice(1), vuSeed(exe, vu0, vu1), [exe.buffer, vu0.buffer, vu1.buffer], VU_OUT, buffer, gen);
}

// The run's history, a second an entry while it runs: {t: seconds since
// start, fps: frames presented, ticks: tick calls, silent: audio frames
// played as silence, chip: frames the graphics chip finished, when it draws,
// paused: the page held the run at the second's end}. The last REPORT_SECONDS only.
const REPORT_SECONDS = 600;
const history = [];
const sample = { at: 0, frames: 0, ticks: 0, silent: 0, chip: 0 }; // the second so far

function record(now) {
	const frames = Atomics.load(new Int32Array(shared.present, 0, 4), PRESENT.FRAMES_WORD);
	sample.ticks++;
	if (now - sample.at < 1000) return;
	if (history.length === REPORT_SECONDS) history.shift();
	const chip = gpu?.shown ? gpu.finished() : null;
	history.push({
		t: Math.round((now - startedAt) / 1000), fps: frames - sample.frames, ticks: sample.ticks, silent: audioStats.silent - sample.silent,
		...(chip !== null && { chip: chip - sample.chip }), ...(phone?.paused && { paused: true }),
	});
	Object.assign(sample, { at: now, frames, ticks: 0, silent: audioStats.silent, chip: chip ?? 0 });
}

// Visible hitches. A new image is a tick whose frame() uploaded a texture:
// the host uploads the screen only when the GS changed it (gs.scan_fresh).
// A gap is the ticks since the previous new image. The cadence is the larger
// of the medians of the last CADENCE_GAPS gaps and of the last 3, so a change
// of rate (60 to 30 fps) costs at most 2 hitches. A hitch is a gap over the
// cadence, its extra ticks gap - cadence. Its pace ticks are gap - dF * k
// (floored at 0), dF the frames run since the previous image and k the ticks
// one frame spans (frameTicks: 2 on a 120 Hz display): a gap the game
// filled with frames that drew nothing is extra but not pace. rafMs keeps the last RAF_KEEP tick
// intervals, to show the rAF rate the ticks stand for.
const CADENCE_GAPS = 31;
const HITCH_LIST = 1000; // hitches listed, the first ones
const RAF_KEEP = 1024;
// OKAMI-60 STEP 12 timing: tickAt keeps each tick's time (timeOrigin ms) by
// tick number. A hitch's edge is the tick at last + cadence, where the image
// was due; its class compares the image's stamp (the Worker's first present
// of that texture version, web/layout.js IMAGE_BYTE) with the edge: within
// PHASE_MS phase, later workerLate, earlier mainLate when a tick interval in
// the gap is over MAIN_LATE_MS, else other. imgs keeps the first IMG_KEEP
// images as [present frame, gap, tick - stamp ms, FRAME_WORD delta]; shown
// keeps every shown slot's present() ms and bytes copied.
const PHASE_MS = 1;
const MAIN_LATE_MS = 20;
const IMG_KEEP = 4096;
const SHOWN_KEEP = 8192;
const hitch = {
	at: 0, tick: 0, last: -1, gaps: [], count: 0, extra: 0, pace: 0, list: [], next: null, images: 0, raf: new Float64Array(RAF_KEEP), nraf: 0,
	tickAt: new Float64Array(RAF_KEEP), lastFrame: 0, shownFrame: 0, classes: { phase: 0, workerLate: 0, mainLate: 0, other: 0 },
	imgs: [], cost: new Float32Array(SHOWN_KEEP), copied: new Int32Array(SHOWN_KEEP), nshown: 0,
};
const median = (a) => [...a].sort((x, y) => x - y)[a.length >> 1];
const cadence = (g) => Math.max(median(g), median(g.slice(-3)));
// The display ticks one emulated frame (NTSC, 16.683 ms) spans, from the
// median tick interval: 1 at 60 Hz or below, 2 at 120 Hz.
const FRAME_MS = 16.683;
const frameTicks = () => {
	const n = Math.min(hitch.nraf, RAF_KEEP);
	return n > 0 ? Math.max(1, Math.round(FRAME_MS / median(hitch.raf.subarray(0, n)))) : 1;
};

const r2 = (x) => Math.round(x * 100) / 100;

// A hitch's class and timing: [class, stamp - edge ms, max tick interval ms].
function hitchClass(c, stamp) {
	const gap = hitch.tick - hitch.last;
	if (gap >= RAF_KEEP || stamp <= 0) return ["other", null, null];
	let maxRaf = 0;
	for (let i = hitch.last + 1; i <= hitch.tick; i++)
		maxRaf = Math.max(maxRaf, hitch.tickAt[i % RAF_KEEP] - hitch.tickAt[(i - 1) % RAF_KEEP]);
	const d = stamp - hitch.tickAt[(hitch.last + c) % RAF_KEEP];
	const cls = Math.abs(d) <= PHASE_MS ? "phase" : d > 0 ? "workerLate" : maxRaf > MAIN_LATE_MS ? "mainLate" : "other";
	return [cls, r2(d), r2(maxRaf)];
}

function noteShown(frame, timing) {
	if (frame === hitch.shownFrame) return;
	hitch.shownFrame = frame;
	if (hitch.nshown >= SHOWN_KEEP) return;
	hitch.cost[hitch.nshown] = timing.cost;
	hitch.copied[hitch.nshown++] = timing.copied;
}

function noteTick(now, fresh, frame, timing) {
	if (hitch.at > 0) hitch.raf[hitch.nraf++ % RAF_KEEP] = now - hitch.at;
	hitch.at = now;
	hitch.tick++;
	const at = performance.timeOrigin + now;
	hitch.tickAt[hitch.tick % RAF_KEEP] = at;
	noteShown(frame, timing);
	if (!fresh) return;
	hitch.images++;
	if (hitch.imgs.length < IMG_KEEP)
		hitch.imgs.push([frame, hitch.last >= 0 ? hitch.tick - hitch.last : null, timing.image > 0 ? r2(at - timing.image) : null, frame - hitch.lastFrame]);
	const dF = frame - hitch.lastFrame;
	hitch.lastFrame = frame;
	if (hitch.last >= 0) {
		const gap = hitch.tick - hitch.last;
		if (hitch.next) hitch.next[3] = gap;
		hitch.next = null;
		if (hitch.gaps.length > 0) {
			const c = cadence(hitch.gaps);
			if (gap > c) {
				const [cls, d, maxRaf] = hitchClass(c, timing.image);
				hitch.count++;
				hitch.extra += gap - c;
				const pace = Math.max(0, gap - dF * frameTicks());
				hitch.pace += pace;
				hitch.classes[cls]++;
				const img = hitch.imgs.at(-1);
				if (hitch.list.length < HITCH_LIST) hitch.list.push((hitch.next = [frame, gap, c, null, cls, d, img[2], img[3], maxRaf, pace]));
			}
		}
		hitch.gaps.push(gap);
		if (hitch.gaps.length > CADENCE_GAPS) hitch.gaps.shift();
	}
	hitch.last = hitch.tick;
}

// The report's hitches: list entries are [present frame, gap, cadence,
// the gap after it, class, stamp - edge ms, tick - stamp ms, FRAME_WORD
// delta, max tick interval ms, pace ticks]; present is the shown slots' present() ms
// and bytes copied.
function hitchState() {
	const raf = hitch.raf.subarray(0, Math.min(hitch.nraf, RAF_KEEP));
	return {
		rafMedianMs: raf.length ? Math.round(median(raf) * 100) / 100 : null,
		ticks: hitch.tick, images: hitch.images,
		cadence: hitch.gaps.length ? cadence(hitch.gaps) : null,
		count: hitch.count, extraTicks: hitch.extra, paceTicks: hitch.pace, list: [...hitch.list],
		classes: { ...hitch.classes }, imgs: [...hitch.imgs], present: shownState(),
	};
}

function shownState() {
	const n = hitch.nshown;
	if (n === 0) return null;
	const cost = [...hitch.cost.subarray(0, n)].sort((x, y) => x - y), copied = [...hitch.copied.subarray(0, n)].sort((x, y) => x - y);
	return {
		shown: n, msMedian: r2(cost[n >> 1]), msP95: r2(cost[Math.floor(n * 0.95)]), msMax: r2(cost[n - 1]),
		bytesMedian: copied[n >> 1], bytesMax: copied[n - 1],
	};
}

function tick() {
	const now = performance.now();
	if (ctl) {
		Atomics.store(tickAt, 0, BigInt(Math.round((performance.timeOrigin + now) * 1000)));
		Atomics.add(ctl, CONTROL.TICK_WORD, 1);
	}
	if (worker && firstPresentMs === null && Atomics.load(new Int32Array(shared.present, 0, 4), PRESENT.FRAMES_WORD) > 0)
		firstPresentMs = Math.round(now - startedAt);
	phone?.tick(now, firstPresentMs !== null);
	if (worker && done === null) record(now);
	if (present) {
		try {
			const images = present.images;
			present.frame();
			if (worker && done === null) noteTick(now, present.images !== images, present.shown, present.shownTiming);
		} catch (e) {
			errors.push(`present: ${e.message}`);
			present = null;
		}
	}
	pollPads();
	scrollLog();
	requestAnimationFrame(tick);
}

// msg: {wasm, args} plus {files} or {urls}, and in test mode {env, test}.
function start(msg) {
	// A state holds the console and not a port's own variables, so a port
	// keeps none and continues none.
	if (PORT) msg = { ...msg, env: { ...portEnv(), ...msg.env }, keepState: false, resume: null };
	if (phone) phone.keeps = !!msg.keepState;
	if (netRoom !== null) {
		msg = { ...msg, env: { ...msg.env } };
		msg.net = startNet(msg.env);
	}
	convStop();
	$("start").disabled = true;
	$("log").textContent = "";
	const canvas = $("screen");
	const byItself = gpuWanted === null && phone !== null && !test && netRoom === null;
	const gpuLater = byItself || gpuWanted === "later";
	// A game that starts while the graphics chip is checked would share the
	// processor with that check, and stutter: it waits, but not for long.
	const gpuUntil = byItself ? performance.timeOrigin + performance.now() + GPU_HOLD_MS : 0;
	if (byItself) gpu = tryGpu({ screen: canvas, control: shared.control, system: phone.system, stallMs: Number(params.get("gpustall") ?? 0) || undefined, log, onState: (state) => phone.chip(state) });
	else if (gpuWanted === "1" || gpuLater) gpu = gsGpuStart({ screen: canvas, later: gpuLater ? shared.control : null, opts: test ? JSON.parse(params.get("gpuopts") ?? "{}") : {}, waitMs: test ? Number(params.get("gpuwait") ?? 30000) : undefined, log });
	present = new Present(canvas, shared.present);
	canvas.focus();
	phone?.started(canvas, gpu?.picture);
	worker = new Worker("play-worker.js", { type: "module" });
	worker.onmessage = onMessage;
	worker.onerror = (e) => onMessage({ data: { error: e.message || "worker failed to load" } });
	startedAt = performance.now();
	Object.assign(sample, { at: startedAt, frames: 0, ticks: 0, silent: audioStats.silent });
	$("report").disabled = false;
	const say = new MessageChannel();
	say.port1.onmessage = onMessage;
	worker.postMessage({ ...msg, ...shared, memoryMax, stateMs: KEEP_MS, page: say.port2, gpu: gpu?.port, gpuLater, gpuUntil }, [say.port2, ...(gpu ? [gpu.port] : [])]);
	showStates();
	for (const b of $("stored").querySelectorAll("button")) b.disabled = true;
}

// The gate's view of the run.
async function testState() {
	const shot = present?.capture();
	let checksum = null;
	if (shot && crypto.subtle) {
		const h = new Uint8Array(await crypto.subtle.digest("SHA-256", shot.pixels));
		checksum = [...h].map((b) => b.toString(16).padStart(2, "0")).join("");
	}
	return {
		isolated: crossOriginIsolated,
		controlled: !!navigator.serviceWorker?.controller,
		frames: Atomics.load(new Int32Array(shared.present, 0, 4), PRESENT.FRAMES_WORD),
		capture: shot && { w: shot.w, h: shot.h, frame: shot.frame, sha256: checksum },
		audio: { ...audioStats, state: audioContext?.state ?? null },
		sabUpload: present?.sabUpload ?? null,
		done,
		store: storeInfo,
		persisted,
		states: { ...keptInfo },
		gpu: gpu && gpu.report(),
		draws: phone ? { ...drawing } : null, // who draws, and why the graphics chip does not
		how: { ...how },
		page: phone && phone.report(),
		seconds: Math.round((performance.now() - startedAt) / 1000),
		firstPresentMs,
		convertMs,
		convertLeft,
		files: written.map(([name, bytes]) => ({ name, size: bytes.length })),
		net: netLink && { player: netPlayer, ...netLink.stats },
		history: [...history],
		hitches: hitchState(),
		log: $("log").textContent,
		errors: [...errors],
		userAgent: navigator.userAgent,
	};
}

const ISSUES = "https://github.com/plaught-armor/ps-recomp/issues/new";
// The longest new-issue URL sent: GitHub refuses or cuts longer ones (about
// 8 KiB), so the log's tail in the report is cut to fit.
const ISSUE_URL_MAX = 7500;
const REPORT_ERRORS = 10; // errors put in the issue, the first ones
const REPORT_ERROR_CHARS = 160;

// The issue's report section: the run's state as text, cut to what `fit`
// accepts, in this order: the fps seconds (newest kept), then errors (first
// kept), then the log's tail. Built without an await, as the issue tab must
// open within the click.
function issueReport(fit) {
	const lines = $("log").textContent.replace(/```/g, "'''").split("\n");
	// Fps a second, run-length: "60x120" is 120 seconds at 60.
	const runs = [];
	for (const h of history) {
		const last = runs[runs.length - 1];
		if (last && last.fps === h.fps) last.n++;
		else runs.push({ t: h.t, fps: h.fps, n: 1 });
	}
	const at = (nRuns, nErr, nLog) => {
		const kept = runs.slice(runs.length - nRuns);
		const from = kept[0]?.t ?? Infinity;
		const silent = history.filter((h) => h.silent > 0 && h.t >= from).map((h) => `${h.t}:${h.silent}`);
		return [
			"<details><summary>Report</summary>",
			"",
			`Isolated: ${crossOriginIsolated}, memory: ${memoryBucket() ?? "?"} GiB, first frame: ${firstPresentMs ?? "?"} ms, frames: ${Atomics.load(new Int32Array(shared.present, 0, 4), PRESENT.FRAMES_WORD)}`,
			`Audio: ${audioContext?.state ?? "none"}, ${audioStats.silent} silent frames`,
			`Disc read: ${storeInfo ? JSON.stringify({ ...storeInfo, name: undefined }).slice(0, 200) : "?"}`,
			`Drawn by: ${gpu?.shown ? "the graphics chip" : `the processor (${drawing.why || drawing.state})`}, paused: ${phone?.paused ? "yes" : "no"}`,
			`Exit: ${done ? JSON.stringify(done).slice(0, 200) : "running"}`,
			"",
			`Fps a second, fps x seconds (from t ${kept[0]?.t ?? 0} s): ${kept.map((r) => (r.n > 1 ? `${r.fps}x${r.n}` : r.fps)).join(" ")}`,
			`Silent audio over those seconds (second:frames): ${silent.join(" ") || "none"}`,
			"",
			`Errors (${errors.length}):`,
			...errors.slice(0, nErr).map((e) => `- ${e.slice(0, REPORT_ERROR_CHARS)}`),
			"",
			"Log, last lines:",
			"```",
			...lines.slice(lines.length - nLog),
			"```",
			"</details>",
		].join("\n");
	};
	// The largest n in [0, hi] with ok(n), by halving; ok is monotone.
	const most = (hi, ok) => {
		let lo = 0;
		for (let i = 0; i < 32 && lo < hi; i++) {
			const mid = (lo + hi + 1) >> 1;
			if (ok(mid)) lo = mid;
			else hi = mid - 1;
		}
		return lo;
	};
	const nRuns = most(runs.length, (n) => fit(at(n, 0, 0)));
	const nErr = most(Math.min(errors.length, REPORT_ERRORS), (n) => fit(at(nRuns, n, 0)));
	const nLog = most(lines.length, (n) => fit(at(nRuns, nErr, n)));
	return at(nRuns, nErr, nLog);
}

// n rounded down to the first of steps (largest first) it reaches, or null:
// the class of the machine, never the exact one. The host's cores to 1, 2,
// 4, 8 or 16, as game data's host row (core/gamedata.odin); its memory to
// 1, 2, 4 or 8 GiB.
const bucket = (n, steps) => steps.find((c) => (n ?? 0) >= c) ?? null;
const coresBucket = () => bucket(navigator.hardwareConcurrency, [16, 8, 4, 2, 1]);
const memoryBucket = () => bucket(navigator.deviceMemory, [8, 4, 2, 1]);

// The browser saves blob as name.
function download(blob, name) {
	const a = document.createElement("a");
	a.href = URL.createObjectURL(blob);
	a.download = name;
	a.click();
	setTimeout(() => URL.revokeObjectURL(a.href), 60000);
}

// Save a report's click (the comment at the top). The issue tab opens
// first, before any await, or the browser blocks it as a popup.
async function saveReport() {
	const sha = $("sha").textContent;
	const title = document.title.slice(0, 100); // the URL stays short
	const now = performance.now();
	const fps = history.map((h) => h.fps).sort((a, b) => a - b);
	const name = `ps-recomp-report-${title.replace(/[^\w.-]+/g, "_")}-${new Date().toISOString().slice(0, 10)}.json`;
	const summary = [
		`Commit: ${sha}`,
		`Cores: ${coresBucket() ?? "?"}`,
		`Disc: ${title || "?"}`,
		`Run: ${Math.round(((endedAt ?? now) - startedAt) / 1000)} s${done ? `, exited with code ${done.code}` : ""}`,
		`Median fps: ${fps.length ? fps[fps.length >> 1] : "?"} (over ${fps.length} s)`,
		`Seconds with audio dropouts: ${history.filter((h) => h.silent > 0).length}`,
		`Errors: ${errors.length}`,
		"",
		"**What went wrong** (what you saw, and where in the game):",
		"",
		"",
		"",
	].join("\n");
	const note = `\n\nThe full report was saved as ${name}; attach it only if asked.`;
	const url = (body) => `${ISSUES}?${new URLSearchParams({ title: `Web player: ${title} ${sha.slice(0, 7)}`, body })}`;
	const body = summary + issueReport((r) => url(summary + r + note).length <= ISSUE_URL_MAX) + note;
	window.open(url(body), "_blank", "noopener");
	try {
		const report = await testState();
		// Nothing that names the player's files or browser: the file may be
		// attached to the public issue.
		delete report.userAgent;
		delete report.files;
		if (report.store) report.store = { ...report.store, name: undefined };
		Object.assign(report, { title: document.title, commit: sha, cores: coresBucket(), deviceMemory: memoryBucket() });
		download(new Blob([JSON.stringify(report, null, 1)], { type: "application/json" }), name);
	} catch (e) {
		log(`Save a report: ${e.message}\n`);
	}
}

const SEND_ROWS = 40; // rows of the file the dialog shows

// Send game data's issue for the file bytes: its title, as tools/gamedata
// place names the file (the id row's serial, else its disc id, and the
// build's first 7 characters), a body of what the file holds, and the
// download's name. No await: the issue tab opens within the click.
function gamedataIssue(bytes) {
	const rows = new TextDecoder().decode(bytes).split("\n");
	if (rows.at(-1) === "") rows.pop();
	const field = (kind) => rows.find((r) => r.startsWith(`${kind}\t`))?.split("\t") ?? [];
	const id = field("id");
	const end = field("end");
	const game = id[2] || id[1] || "unknown";
	const build = id[4] ?? "?";
	const counts = new Map();
	for (const r of rows) {
		const kind = r.split("\t", 1)[0];
		counts.set(kind, (counts.get(kind) ?? 0) + 1);
	}
	const name = `gamedata-${game}-${build.slice(0, 7)}.tsv.gz`;
	const body = [
		`Game: ${game}`,
		`Build: ${build}`,
		`Cores: ${coresBucket() ?? "?"}, memory: ${memoryBucket() ?? "?"} GiB`,
		`Run: ${end[1] ?? "?"} at frame ${end[2] ?? "?"}`,
		`Rows: ${[...counts].map(([k, n]) => `${k} ${n}`).join(", ")}`,
		"",
		`**Drag ${name} into this box before you submit.** It was downloaded with this issue; a maintainer's game-data label has the repository check it and add it under games/.`,
		"",
	].join("\n");
	return { title: `Game data: ${game} ${build.slice(0, 7)}`, body, name, rows };
}

// What the dialog shows is what Open issue sends: the file as it was when
// the dialog opened, though the run goes on writing it.
let sendShown = null;

function sendDialog() {
	const bytes = gamedata;
	const issue = gamedataIssue(bytes);
	const more = issue.rows.length - SEND_ROWS;
	$("send-name").textContent = issue.name;
	$("send-size").textContent = `${bytes.length} bytes, ${issue.rows.length} rows, before gzip`;
	$("send-rows").textContent = issue.rows.slice(0, SEND_ROWS).join("\n") + (more > 0 ? `\n(and ${more} more rows)` : "");
	$("send-body").textContent = `${issue.title}\n\n${issue.body}`;
	sendShown = { issue, bytes };
	$("send-dialog").showModal();
}

async function sendGamedata() {
	const { issue, bytes } = sendShown;
	window.open(`${ISSUES}?${new URLSearchParams({ title: issue.title, body: issue.body })}`, "_blank", "noopener");
	try {
		const gz = await new Response(new Blob([bytes]).stream().pipeThrough(new CompressionStream("gzip"))).blob();
		download(gz, issue.name);
	} catch (e) {
		log(`Send game data: ${e.message}\n`);
	}
}

async function main() {
	portShow(phone !== null);
	if (phone) tryShow();
	fetch("commit.txt").then((r) => (r.ok ? r.text() : "?")).then((t) => {
		$("sha").textContent = t.trim();
		if (phone) tryCommit(t.trim());
		// A port's build adds its own version, `+<hash>` (web/build.sh).
		commit = /^([0-9a-f]{40})(?:\+[0-9a-f]+)?$/.exec(t.trim())?.[1] ?? null;
	});
	if (!(await isolate())) {
		if (test) await postReport({ isolated: crossOriginIsolated, errors, userAgent: navigator.userAgent });
		return;
	}
	makeShared();
	wireKeyboard($("screen"));
	phone?.attach({
		ctl, pushEvent, touchChanged, playStored,
		playFiles: (list, resume) => playPicked(resume, list, false),
		loadStates: (forget) => loadStates(forget).then(() => ({ list: states, stale: staleStates })),
		ago,
		image, canStore, saveReport, sendDialog, padType,
		hasGamedata: () => gamedata !== null,
		log: () => $("log").textContent,
		capture: async () => (await gpu?.capture()) ?? present?.capture(),
		frames: () => Atomics.load(new Int32Array(shared.present, 0, 4), PRESENT.FRAMES_WORD),
		speedLine,
		redraw: () => (present = new Present($("screen"), shared.present)),
	});
	$("disc").addEventListener("change", (e) => pick(e.target.files));
	$("drop").addEventListener("dragover", (e) => {
		e.preventDefault();
		$("drop").classList.add("over");
	});
	$("drop").addEventListener("dragleave", () => $("drop").classList.remove("over"));
	$("drop").addEventListener("drop", (e) => {
		e.preventDefault();
		$("drop").classList.remove("over");
		pick(e.dataTransfer.files);
	});
	$("start").addEventListener("click", () => {
		askPersist();
		if (PORT && canStore) playStored(image(files).name, null, files);
		else playPicked();
	});
	$("nocopy").addEventListener("click", () => Atomics.add(ctl, CONTROL.NO_COPY_WORD, 1));
	$("report").addEventListener("click", saveReport);
	$("send").addEventListener("click", sendDialog);
	$("send-ok").addEventListener("click", sendGamedata);
	requestAnimationFrame(tick);
	if (!test) {
		if (phone) return; // it lists them itself
		await loadStates();
		showStored();
		return;
	}
	showStored();
	window.testState = testState;
	window.testPhone = phone && { phone, control: shared.control };
	window.loseGpu = () => gpu?.lose();
	const wasm = params.get("wasm") ?? "play.wasm";
	const urls = [];
	for (const disc of params.getAll("disc")) {
		const head = await fetch(disc, { method: "HEAD" });
		const name = decodeURIComponent(new URL(disc, location.href).pathname.split("/").pop());
		urls.push({ name, url: disc, size: Number(head.headers.get("Content-Length")) });
	}
	const img = image(urls);
	if (urls.length && !img) throw new Error("test: several discs and no .cue among them");
	const env = {};
	for (const kv of params.getAll("env")) {
		const eq = kv.indexOf("=");
		if (eq <= 0) throw new Error(`test: env=${kv} is not K=V`);
		env[kv.slice(0, eq)] = kv.slice(eq + 1);
	}
	$("picked").textContent = `Test: ${wasm}` + (img ? ` on ${img.name}` : "");
	const store = img && canStore && params.get("store") !== "url" ? img.name : undefined;
	const convert = params.get("convert") === "1";
	if (convert && img) await testConvert(img, urls, env);
	start({ wasm, args: img ? [`/disc/${img.name}`] : [], urls, store, env, test: true, useStore: convert });
	await selfTest(Number(params.get("seconds") ?? 20) * 1000, params.get("input") !== "0");
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// Test mode's input (when `input`) and report, after start().
async function selfTest(limit, input) {
	const t0 = performance.now();
	const frames = new Int32Array(shared.present, 0, 4);
	const over = () => done !== null || performance.now() - t0 > limit;
	while (!over() && Atomics.load(frames, PRESENT.FRAMES_WORD) === 0) await sleep(50);
	if (input && !over()) {
		window.testPad ??= { buttons: [], axes: [] };
		await sleep(500); // the pad's add first
		window.testPad.buttons[0] = true;
		await sleep(500);
		window.testPad.buttons[0] = false;
		const canvas = $("screen");
		const key = (type) => canvas.dispatchEvent(new KeyboardEvent(type, { code: "KeyZ", bubbles: true }));
		key("keydown");
		await sleep(500);
		key("keyup");
	}
	while (!over()) await sleep(100);
	await sleep(1000); // the last log lines
	const report = await testState();
	const dir = netRoom !== null ? `p${netPlayer}/` : "";
	// The run's game data as the page last got it, for Send (gamedataIssue).
	const posted = gamedata === null ? written : [...written, ["gamedata.tsv", gamedata]];
	for (const [name, bytes] of posted) {
		const r = await fetch(`file/${dir}${encodeURIComponent(name)}`, { method: "POST", body: bytes }).catch((e) => e);
		if (!r.ok) report.errors.push(`file/${dir}${name}: ${r.status ?? r.message}`);
	}
	await postReport(report);
}

// Test mode's convert=1: `play --convert-store` on the test disc in a
// Worker, /data stored as playStored's conversion stores it, before the
// test run. Its time goes in the report as convertMs, a failure in errors.
let convertMs = null;
let convertLeft = []; // the functions it could not convert (conversion)
function testConvert(img, urls, env) {
	const t0 = performance.now();
	return new Promise((resolve) => {
		const end = (note) => {
			stop();
			convertMs = Math.round(performance.now() - t0);
			if (note) errors.push(note);
			resolve();
		};
		const stop = conversion(() => ({ args: ["--convert-store", `/disc/${img.name}`], urls, env }), (data) => {
			if (data.done !== undefined) convertLeft = data.left;
			if (data.done !== undefined) end(data.done.code === 0 ? "" : `test: convert exit ${data.done.code}`);
			else if (data.error !== undefined) end(`test: convert: ${data.error.split("\n")[0]}`);
		});
	});
}

// Test mode's report, to tests/wasi/serve.py.
async function postReport(report) {
	await fetch(netRoom !== null ? `result?player=${encodeURIComponent(netPlayer)}` : "result", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(report) })
		.catch(() => {});
}

main().catch((e) => {
	errors.push(errorText(e));
	log(`${e.message}\n`);
	if (test) postReport({ isolated: crossOriginIsolated, errors, userAgent: navigator.userAgent });
});
