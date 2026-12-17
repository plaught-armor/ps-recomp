// The store's copy of the memory card files, written as the run writes
// them (web/play-worker.js): a closed tab ends a run with no save of its
// /data, so a card waiting for that would lose the game's saves. A Worker
// of its own, because the play Worker never yields while the module runs
// and OPFS opens a file only asynchronously.
//
// The first message gives {port}, a MessagePort, which carries the rest:
// a Worker's own postMessage from the play Worker is delivered only when
// that Worker yields, which the run does not, while a port's is not
// (Chrome). On it, done in order: {path, bytes, at, size} stores one path
// (readers.js dataPut; bytes null removes it), and {drain: id} is answered
// {drained: id} once every earlier one is done. A failed write is posted
// as {log}. {ready} goes first, once the port is taken.
import { dataPut } from "./readers.js";

let queue = Promise.resolve();

onmessage = ({ data: { port } }) => {
	onmessage = null;
	port.onmessage = ({ data }) => {
		queue = queue.then(async () => {
			if (data.drain !== undefined) {
				port.postMessage({ drained: data.drain });
				return;
			}
			await dataPut(data.path, data.bytes, data.at, data.size).catch((e) =>
				port.postMessage({ log: `play: the memory card file ${data.path} cannot be stored (${e.name}: ${e.message})\n` }));
		});
	};
	port.postMessage({ ready: true });
};
