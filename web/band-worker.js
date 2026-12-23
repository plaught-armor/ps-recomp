// A band Worker of the play Worker's pool (web/band.js): its first message
// is the pool's data; it answers {ready} once it has instantiated the
// module, then {log} for what band_entry writes to fd 2. Past ready it
// never yields: it waits on its ctl word for a spawn.
//
// band.js is imported here, not at the top: under a service worker (sw.js,
// the only way a static host is isolated) Safari's engine fails to load all
// but the first of several Workers started at once from one module that has
// imports (WebKitGTK 2.52), with no word on why.
onmessage = async ({ data }) => {
	onmessage = null;
	try {
		const { bandWorker } = await import("./band.js");
		await bandWorker(data, () => postMessage({ ready: true }), (text) => postMessage({ log: text }));
	} catch (e) {
		postMessage({ error: `${e?.name}: ${e?.message}\n${e?.stack}` });
	}
};
