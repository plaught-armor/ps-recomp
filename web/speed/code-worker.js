// The converted PS2 code on a thread of its own: loads it, times it, and
// runs a frame's work at a steady pace (pace.js). Messages in: {do: "load", url},
// {do: "time", id, ms}, {do: "check"}, {do: "pace", laps, way, start, secs},
// {do: "pause"}. Out: {ready}, {done, ...}, {progress}, {slots}, {fail}.
import { FRAME, load, RUNS, runFrame, time } from "./code.js";
import { ASLEEP, clock, DROPPED, SLOT } from "./pace.js";

let code = null;
let beat = 0; // the pace now running; another number stops it
const send = (m) => postMessage(m);

const does = {
	async load({ url }) {
		const r = await fetch(url);
		if (!r.ok) throw new Error(`speed.wasm: ${r.status}`);
		code = await load(await r.arrayBuffer());
		const { log, ...check } = code.check;
		if (!check.ok) throw new Error(log);
		return { check, memoryBytes: code.memoryBytes() };
	},
	time({ id, ms }) {
		const run = id === "frame" ? (c, n) => { for (let k = 0; k < n; k++) runFrame(c, FRAME); return n; } : RUNS.find((r) => r.id === id).run;
		return time(code, run, ms, (rate) => send({ progress: id, rate }));
	},
	check: () => ({ wrong: code.recheck() }),
	// Which ways of waiting this Worker has.
	ways: () => ({ wait: sleeper() !== null }),
	async pace(m) {
		await pace(m, ++beat);
		return {};
	},
	pause: () => (beat++, {}),
};

// Memory another thread could wake this one through, all Atomics.wait needs:
// nobody does, so it sleeps for exactly its timeout. A page that is not
// cross-origin isolated can still get some from WebAssembly in some browsers.
let word;
function sleeper() {
	if (word !== undefined) return word;
	try {
		word = new Int32Array(new WebAssembly.Memory({ initial: 1, maximum: 1, shared: true }).buffer);
		Atomics.wait(word, 0, 0, 1);
	} catch {
		word = null;
	}
	return word;
}

// One message to itself: lets a pause in without giving the thread up.
const { port1, port2 } = new MessageChannel();
const hop = () => new Promise((r) => ((port1.onmessage = r), port2.postMessage(0)));

// A frame's work every slot from start, for secs seconds (0: until paused),
// waiting for each slot by way: "flat" does not wait, "sleep" sets a timer,
// "wait" sleeps in Atomics.wait, "spin" asks the clock until it is time and
// so keeps the thread busy, as the play page's own Worker does. Reports each
// slot's milliseconds of work, half a second of them at a time.
async function pace({ laps, way, start, secs }, mine) {
	const end = secs > 0 ? start + secs * 1000 : Infinity;
	let due = start, slots = [];
	while (due < end && beat === mine) {
		if (way === "flat") due = clock();
		else if (way === "sleep") {
			const left = due - clock();
			await new Promise((r) => setTimeout(r, left > 1.5 ? left - 1 : 0));
		} else if (way === "wait") {
			for (let left; (left = due - clock()) > 0; ) Atomics.wait(sleeper(), 0, 0, left);
		}
		while (way !== "sleep" && clock() < due);
		const from = clock();
		const behind = Math.floor((from - due) / SLOT);
		if (behind > 0) {
			const why = behind * SLOT > 1000 ? ASLEEP : DROPPED;
			for (let k = 0; k < behind && due < end; k++, due += SLOT) slots.push(why);
			if (due >= end) break;
		}
		runFrame(code, laps);
		slots.push(clock() - from);
		due += SLOT;
		if (slots.length >= 30) {
			send({ slots });
			slots = [];
			await hop();
		}
	}
	if (slots.length > 0) send({ slots });
}

onmessage = async ({ data }) => {
	try {
		send({ done: data.do, id: data.id, ...(await does[data.do](data)) });
	} catch (e) {
		send({ fail: data.do, message: String(e?.message ?? e).slice(0, 300) });
	}
};
send({ ready: true });
