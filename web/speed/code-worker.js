// The converted PS2 code on a thread of its own: loads it, times it, and
// runs the heat test's steady load. Messages in: {do: "load", url},
// {do: "time", id, ms}, {do: "check"}, {do: "heat", laps}, {do: "pause"},
// {do: "stop"}. Out: {ready}, {done, ...}, {progress}, {tick}, {frame}, {fail}.
import { FRAME, load, RUNS, runFrame, time } from "./code.js";

let code = null;
let beat = 0; // the heat loop now running; another number stops it
const send = (m) => postMessage(m);
const clock = () => performance.timeOrigin + performance.now();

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
	heat({ laps }) {
		steady(laps, ++beat);
		return {};
	},
	pause: () => (beat++, {}),
};

// One frame's work every 60th of a second, on a clock of its own: the page
// may be drawn less often (a phone saving power) without the test noticing.
// Frames whose turn has passed are skipped, and counted late.
async function steady(laps, mine) {
	const T = 1000 / 60;
	let due = clock(), k = 0;
	while (beat === mine) {
		const wait = due - clock();
		// Below a millisecond or two a timer cannot be asked for.
		await new Promise((r) => (wait > 1.5 ? setTimeout(r, wait - 1) : setTimeout(r, 0)));
		if (beat !== mine) return;
		let start = clock();
		if (start - due > 500) due = start; // the page was asleep, not slow
		const skipped = Math.max(0, Math.floor((start - due) / T));
		due += skipped * T;
		send({ tick: k, end: due + T });
		start = clock();
		runFrame(code, laps);
		const now = clock();
		send({ frame: k, ms: now - start, onTime: now <= due + T + 1, skipped });
		k++;
		due += T;
	}
}

onmessage = async ({ data }) => {
	try {
		send({ done: data.do, id: data.id, ...(await does[data.do](data)) });
	} catch (e) {
		send({ fail: data.do, message: String(e?.message ?? e).slice(0, 300) });
	}
};
send({ ready: true });
