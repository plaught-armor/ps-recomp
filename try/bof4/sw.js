const COMMIT = "0cea757f134709f078aba36cd87dce0dc2497e95+65b1073dade268c73df3c1fd38455b9e4077a1f2";
const OWN = "try-bof4";
const SHELL = ["index.html", "page.css", "readers.js", "wasi.js", "play.html", "play.js", "play-worker.js", "store-worker.js", "store.js", "state.js", "band.js", "band-worker.js", "learn.js", "native.js", "sdl.js", "net.js", "keys.js", "layout.js", "present.js", "audio.js", "own.js", "try.js", "disc-info.js", "launcher.js", "phone.js", "rate.js", "phone.css", "pad.js", "disc-worker.js", "manifest.webmanifest", "icon-180.png", "icon-192.png", "icon-512.png", "icon-maskable.png", "gs-gpu.js", "gs-gpu-page.js", "gs-gpu-worker.js", "gs-gpu-check.js", "gs-gpu-trust.js", "gs-gpu-bench.js", "gs-gpu-core.wgsl", "gs-gpu-pixel.wgsl", "gs-gpu-setup.wgsl", "gs-gpu-bin.wgsl", "gs-gpu-raster.wgsl", "gs-gpu-serial.wgsl", "gs-gpu-ordered.wgsl", "gs-gpu-mem.wgsl", "gs-gpu-probe.wgsl", "gs-gpu-show.wgsl", "port.js", "Inter-Regular.ttf", "Inter-Bold.ttf", "OFL-Inter.txt", "OFL-MPLUS1p.txt", "launcher.wasm", "play.wasm", "commit.txt", ];
// The pages' service worker. It does two things.
//
// It adds the cross-origin isolation headers (COOP, COEP, CORP) to every
// same-origin response, for a host that cannot send them (GitHub Pages):
// play.js registers it and reloads once.
//
// It keeps the build's own files (SHELL: the pages, their scripts,
// recomp.wasm, play.wasm and commit.txt) in a cache named for the build's
// commit, so the pages load with no network. Discs and play's data are in
// OPFS already (web/readers.js, play-worker.js), so a stored disc plays
// offline. web/build.sh writes COMMIT and SHELL at the top of this file,
// so every build has its own sw.js bytes and the browser installs it as a
// new worker. Install fetches the whole shell past the HTTP cache and
// checks that commit.txt names COMMIT (a host can serve an older file for
// a while after a deploy); if any fetch fails, the install fails and the
// old worker keeps its whole old cache. Activate deletes every other
// build's cache.
//
// A page loaded from cache while a newer build is deployed would run the
// old build once more. So each navigation, when online, asks the network
// for commit.txt (2 s at most); when it names another build, this worker
// is stale: it serves the shell from the network, as it would with no
// cache, and asks the browser to update it. Offline, or past the 2 s, the
// cache serves.
//
// A tree with changes builds COMMIT "<hash>-dirty", which stays the same
// across rebuilds: such a worker caches nothing. Requests other than GET,
// and paths outside SHELL (test discs, the test server's POSTs and
// signal queue), go to the network as they always did.
//
// A port's build (its COMMIT has a `+`, web/build.sh) and a test version
// (OWN, its name, else "") may be served beside the player's or another
// port's, on one origin, whose caches all scopes share: its cache is named
// for its scope, and only its own are deleted.
const PREFIX = OWN || COMMIT.includes("+") ? `ps-port-${new URL("./", self.location).pathname} ` : "ps-recomp-";
const CACHE = PREFIX + COMMIT;
const CACHING = !COMMIT.includes("-dirty");
const SCOPE = new URL("./", self.location).pathname;
// The one file the page can do without: it has a library of its own then.
const SPARE = "launcher.wasm";
const CHECK_MS = 2000;
let stale = false;

// The SHELL name for a same-origin URL, or "" when it is not one. The
// scope's own path is index.html.
function shellName(url) {
	if (url.origin !== self.location.origin || !url.pathname.startsWith(SCOPE)) return "";
	const name = url.pathname.slice(SCOPE.length) || "index.html";
	return SHELL.includes(name) ? name : "";
}

function isolated(res) {
	if (res.status === 0) return res;
	const headers = new Headers(res.headers);
	headers.set("Cross-Origin-Opener-Policy", "same-origin");
	headers.set("Cross-Origin-Embedder-Policy", "require-corp");
	headers.set("Cross-Origin-Resource-Policy", "same-origin");
	return new Response(res.body, { status: res.status, statusText: res.statusText, headers });
}

self.addEventListener("install", (e) => {
	self.skipWaiting();
	if (!CACHING) return;
	e.waitUntil((async () => {
		// addAll stores nothing unless every fetch is ok.
		const cache = await caches.open(CACHE);
		const fresh = (name) => new Request(name, { cache: "reload" });
		await cache.addAll(SHELL.filter((name) => name !== SPARE).map(fresh));
		if (SHELL.includes(SPARE)) await cache.add(fresh(SPARE)).catch(() => {});
		const commit = (await (await cache.match("commit.txt")).text()).trim();
		if (commit !== COMMIT) {
			await caches.delete(CACHE);
			throw new Error(`sw: commit.txt is ${commit}, not ${COMMIT}`);
		}
	})());
});

self.addEventListener("activate", (e) => e.waitUntil((async () => {
	for (const key of await caches.keys()) {
		if (key.startsWith(PREFIX) && key !== CACHE) await caches.delete(key);
	}
	await self.clients.claim();
})()));

// On a navigation, whether the deployed build is still this one.
async function check() {
	try {
		const res = await fetch(new Request("commit.txt", { cache: "no-store" }), { signal: AbortSignal.timeout(CHECK_MS) });
		if (!res.ok) return;
		const commit = (await res.text()).trim();
		if (commit !== COMMIT) {
			stale = true;
			self.registration.update().catch(() => {});
		}
	} catch {
		// Offline or slow: the cache serves.
	}
}

async function serve(req, name) {
	if (CACHING && req.method === "GET" && name) {
		if (req.mode === "navigate") await check();
		if (!stale) {
			const hit = await caches.match(name, { cacheName: CACHE });
			if (hit) return isolated(hit);
		}
	}
	return isolated(await fetch(req));
}

self.addEventListener("fetch", (e) => {
	const req = e.request;
	const url = new URL(req.url);
	if (url.origin !== self.location.origin) return;
	if (req.cache === "only-if-cached" && req.mode !== "same-origin") return;
	e.respondWith(serve(req, shellName(url)));
});
