// The store's writer beside a run (web/play-worker.js): the play Worker
// never yields while the module runs, and OPFS opens a file only
// asynchronously, so what a run must keep if its page ends goes to this
// Worker as it is made. web/store.js does the writing.
//
// The first message gives {port}, a MessagePort, which carries the rest: a
// Worker's own postMessage from the play Worker is delivered only when that
// Worker yields, which the run does not, while a port's is not (Chrome).
// {memory, disc, run, fresh} with it: the module's shared memory, for the
// states it hands over, the disc they are kept under (absent: none are),
// the run's id and whether it is a new start (StateSlots); page: a port to
// the page, for what is said while the play Worker reads nothing; journal:
// the run and done of the play Worker's Front (store.js). {ready}
// answers on port, or {failed}. On the port:
//   {rec}             a change to /data, as Front.put gave it: flushed to
//                     the journal as this message is handled, then made in
//                     the files
//   {state: {ptr, len, frame, dir, cards}, busy}  a state in the module's
//                     memory, written to a slot; busy's word is cleared once
//                     its bytes are read
//   {drain}           answered {drained, errors} once all before it is done
// A failure goes to the page as {log}; a state written as {kept: {frame, time,
// bytes, wrote, ms}}, one not written as {unkept: why}.
//
// With {list: true} as the first message it makes what ended runs' journals
// hold and answers {states: statesList()}.
import { Journal, recover, statesForget, statesList, StateSlots } from "./store.js";

let journal = null;
let slots = null;
const errors = [];

const fail = (page, what, e) => {
	if (errors.push(what) > 1) return; // said once a run
	page.postMessage({ log: `play: ${what} cannot be stored (${e.name}: ${e.message})\n` });
};

onmessage = async ({ data }) => {
	if (data.list) {
		try {
			for (const disc of data.forget ?? []) await statesForget(disc);
			await recover();
			postMessage({ states: await statesList() });
		} catch (e) {
			postMessage({ failed: `${e.name}: ${e.message}` });
		}
		return;
	}
	const { port, memory, disc, run, fresh, journal: front, page = port } = data;
	onmessage = null;
	try {
		journal = await Journal.open(front);
	} catch (e) {
		port.postMessage({ failed: `${e.name}: ${e.message}` });
		return;
	}
	// Lets the port's messages in between a state's blocks, so a memory
	// card's write waits for none.
	const chan = new MessageChannel();
	let resume = null;
	chan.port1.onmessage = () => resume();
	const pause = () => new Promise((resolve) => {
		resume = resolve;
		chan.port2.postMessage(0);
	});
	const keep = async ({ state: s, busy }) => {
		const t = performance.now();
		try {
			slots ??= await StateSlots.open(disc, run, fresh);
			const meta = { time: Date.now(), frame: s.frame, dir: s.dir, cards: s.cards };
			const wrote = await slots.write(new Uint8Array(memory.buffer, s.ptr, s.len), meta, pause);
			page.postMessage({ kept: { frame: s.frame, time: meta.time, bytes: s.len, wrote, ms: Math.round(performance.now() - t) } });
		} catch (e) {
			page.postMessage({ unkept: `${e.name}: ${e.message}` });
		} finally {
			Atomics.store(busy, 0, 0);
		}
	};
	let state = Promise.resolve();
	port.onmessage = ({ data: m }) => {
		if (m.rec !== undefined) {
			let path = "a change";
			try {
				path = journal.take(m.rec).at(-1).path;
				journal.running?.then(() => {
					if (journal.failed !== null) fail(page, path, journal.failed);
				});
			} catch (e) {
				fail(page, path, e);
			}
		} else if (m.state !== undefined) {
			state = state.then(() => keep(m));
		} else if (m.drain !== undefined) {
			state.then(() => journal.close()).then(() => port.postMessage({ drained: m.drain, errors: [...errors] }));
		}
	};
	port.postMessage({ ready: true });
};
