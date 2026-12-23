// Copies a picked disc into the store (web/readers.js store) and says how far
// it is, for the phone's page (web/phone.js), which stores a disc before it
// plays it. Gets {name, files}; posts {done, total} (bytes) about ten times a
// second, then {stored: true}, or {error: <DOMException name>, message}.
import { store } from "./readers.js";

const EVERY_MS = 100;

onmessage = async ({ data: { name, files } }) => {
	const total = files.reduce((n, f) => n + f.size, 0);
	let done = 0, said = 0;
	// store() reads each file through its stream(); this one counts.
	for (const f of files) {
		const reader = f.stream().getReader();
		const read = async () => {
			const r = await reader.read();
			if (r.value) done += r.value.length;
			const now = performance.now();
			if (now - said >= EVERY_MS) {
				said = now;
				postMessage({ done, total });
			}
			return r;
		};
		Object.defineProperty(f, "stream", { value: () => ({ getReader: () => ({ read }) }) });
	}
	try {
		await store(name, files);
		postMessage({ stored: true });
	} catch (e) {
		postMessage({ error: e.name, message: e.message });
	}
};
