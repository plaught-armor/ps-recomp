// Copies a picked disc into the store (web/readers.js store) before it is
// played, for the phone's page (web/phone.js); the other page's play Worker
// copies it itself as the run starts. Gets {name, files}; posts {done, total}
// (bytes), then {stored: true}, or {error: <DOMException name>, message}.
import { store } from "./readers.js";

onmessage = async ({ data: { name, files } }) => {
	try {
		await store(name, files, (done, total) => (postMessage({ done, total }), true));
		postMessage({ stored: true });
	} catch (e) {
		postMessage({ error: e.name, message: e.message });
	}
};
