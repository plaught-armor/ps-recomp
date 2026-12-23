// What the browser says about itself and the device it is on. Only what the
// page shows: no user agent string, no language, no time zone, no ids.

const nav = navigator;
const W = (...b) => {
	try {
		return WebAssembly.validate(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, ...b]));
	} catch {
		return false;
	}
};

// iPhones by screen, in CSS pixels, and pixel ratio: Safari does not say
// which model it is on, so several share a line.
const IPHONES = {
	"440x956@3": ["iPhone 17 Pro Max", "iPhone 16 Pro Max"],
	"402x874@3": ["iPhone 17 Pro", "iPhone 17", "iPhone 16 Pro"],
	"420x912@3": ["iPhone Air"],
	"430x932@3": ["iPhone 16 Plus", "iPhone 15 Pro Max", "iPhone 15 Plus", "iPhone 14 Pro Max"],
	"393x852@3": ["iPhone 16", "iPhone 15 Pro", "iPhone 15", "iPhone 14 Pro"],
	"390x844@3": ["iPhone 16e", "iPhone 14", "iPhone 13 Pro", "iPhone 13", "iPhone 12 Pro", "iPhone 12"],
	"428x926@3": ["iPhone 14 Plus", "iPhone 13 Pro Max", "iPhone 12 Pro Max"],
	"375x812@3": ["iPhone 13 mini", "iPhone 12 mini", "iPhone 11 Pro", "iPhone XS", "iPhone X"],
	"414x896@3": ["iPhone 11 Pro Max", "iPhone XS Max"],
	"414x896@2": ["iPhone 11", "iPhone XR"],
	"375x667@2": ["iPhone SE (3rd)", "iPhone SE (2nd)", "iPhone 8"],
};

// Android phones by the pixels they really have, their threads and the maker
// of their graphics chip, for a browser that keeps the model to itself. Only
// ones all three tell apart: most Android phones share these with many.
const ANDROIDS = [
	["1344x2992 1008x2244", 9, /arm|valhall|mali/i, ["Pixel 8 Pro"]],
	["1080x2400", 9, /arm|valhall|mali/i, ["Pixel 8", "Pixel 8a"]],
	["1344x2992 1008x2244", 8, /arm|valhall|mali/i, ["Pixel 9 Pro XL"]],
	["1280x2856 960x2142", 8, /arm|valhall|mali/i, ["Pixel 9 Pro"]],
	["1080x2424", 8, /arm|valhall|mali/i, ["Pixel 9", "Pixel 9a"]],
];
export function androids({ system, cores, screen: text }, chip) {
	const [lo, hi, ratio] = (text ?? "").match(/[\d.]+/g)?.map(Number) ?? [];
	if (!/Android/.test(system) || !ratio) return [];
	const near = (size) => size.split("x").every((v, k) => Math.abs(v - [lo, hi][k] * ratio) <= 4);
	return ANDROIDS.find(([sizes, n, maker]) => n === cores && maker.test(chip) && sizes.split(" ").some(near))?.[3] ?? [];
}

export async function device() {
	const ua = nav.userAgent;
	const m = (re) => ua.match(re)?.[1];
	const touchMac = /Macintosh/.test(ua) && nav.maxTouchPoints > 1;
	const ios = /iPhone|iPad|iPod/.test(ua) || touchMac;
	const d = { system: "unknown", browser: "unknown", models: [], cores: nav.hardwareConcurrency ?? null };
	const version = m(/Version\/([\d.]+)/);
	if (/Edg\//.test(ua)) d.browser = `Edge ${m(/Edg\/(\d+)/)}`;
	else if (/OPR\//.test(ua)) d.browser = `Opera ${m(/OPR\/(\d+)/)}`;
	else if (/SamsungBrowser/.test(ua)) d.browser = `Samsung Internet ${m(/SamsungBrowser\/(\d+)/)}`;
	else if (/CriOS|FxiOS/.test(ua)) d.browser = /CriOS/.test(ua) ? `Chrome ${m(/CriOS\/(\d+)/)} on Safari's engine` : `Firefox ${m(/FxiOS\/(\d+)/)} on Safari's engine`;
	else if (/Firefox\//.test(ua)) d.browser = `Firefox ${m(/Firefox\/(\d+)/)}`;
	else if (/Chrome\//.test(ua)) d.browser = `Chrome ${m(/Chrome\/(\d+)/)}`;
	else if (version) d.browser = `${/Linux/.test(ua) ? "WebKit" : "Safari"} ${version}`;
	else if (ios) d.browser = "an app on Safari's engine";

	const lo = Math.min(screen.width, screen.height), hi = Math.max(screen.width, screen.height);
	if (ios) {
		const pad = touchMac || /iPad/.test(ua);
		// Since iOS 26 the user agent stops at 18; Safari's own version is the
		// system's.
		const said = m(/OS (\d+_\d+)/)?.replace("_", ".");
		d.system = `${pad ? "iPadOS" : "iOS"} ${version ?? (said ? `${said} or later` : "")}`.trim();
		d.models = pad ? ["iPad"] : (IPHONES[`${lo}x${hi}@${devicePixelRatio}`] ?? ["iPhone"]);
	} else if (/Android/.test(ua)) {
		// Chrome says Android 10 and model K on every phone.
		d.system = /Android 10; K\)/.test(ua) ? "Android" : `Android ${m(/Android ([\d.]+)/) ?? ""}`.trim();
		const said = m(/Android [\d.]+; ([^;)]+?)(?: Build\/[^;)]*)?\)/);
		if (said && said !== "K") d.models = [said];
	} else if (/Windows/.test(ua)) d.system = "Windows";
	else if (/Macintosh/.test(ua)) (d.system = "macOS"), (d.models = ["Mac"]);
	else if (/CrOS/.test(ua)) (d.system = "ChromeOS"), (d.models = ["Chromebook"]);
	else if (/Linux/.test(ua)) (d.system = "Linux"), (d.models = lo === 800 && hi === 1280 ? ["Steam Deck"] : []);
	try {
		const h = await nav.userAgentData?.getHighEntropyValues(["model", "platformVersion"]);
		if (h?.model) d.models = [h.model];
		if (h?.platform === "Android") d.system = `Android ${parseInt(h.platformVersion)}`;
		if (h?.platform === "Windows") d.system = parseInt(h.platformVersion) >= 13 ? "Windows 11" : "Windows 10";
	} catch {}
	d.screen = `${lo} x ${hi} at ${Math.round(devicePixelRatio * 100) / 100}`;
	return d;
}

// Pictures a second the screen shows, from the middle gap of 40.
export function refresh() {
	return new Promise((resolve) => {
		const gaps = [];
		let last = 0;
		const give = () => resolve(gaps.length < 5 ? null : Math.round(1000 / gaps.sort((a, b) => a - b)[gaps.length >> 1]));
		const quit = setTimeout(give, 2500);
		const step = (t) => {
			if (last) gaps.push(t - last);
			last = t;
			if (gaps.length < 40) requestAnimationFrame(step);
			else clearTimeout(quit), give();
		};
		requestAnimationFrame(step);
	});
}

// The smallest step this page's clock takes, in milliseconds.
function tick() {
	let least = Infinity;
	for (let k = 0; k < 5; k++) {
		const a = performance.now();
		let b = a;
		while (b === a) b = performance.now();
		least = Math.min(least, b - a);
	}
	return Math.round(least * 1000) / 1000;
}

export function features() {
	return {
		crossOriginIsolated: globalThis.crossOriginIsolated === true,
		simd: W(1, 5, 1, 96, 0, 1, 123, 3, 2, 1, 0, 10, 10, 1, 8, 0, 65, 0, 253, 15, 253, 98, 11),
		relaxedSimd: W(1, 5, 1, 96, 0, 1, 123, 3, 2, 1, 0, 10, 15, 1, 13, 0, 65, 1, 253, 15, 65, 2, 253, 15, 253, 128, 2, 11),
		threads: W(1, 4, 1, 96, 0, 0, 3, 2, 1, 0, 5, 4, 1, 3, 1, 1, 10, 11, 1, 9, 0, 65, 0, 254, 16, 2, 0, 26, 11),
		tailCalls: W(1, 4, 1, 96, 0, 0, 3, 2, 1, 0, 10, 6, 1, 4, 0, 18, 0, 11),
		jspi: "Suspending" in WebAssembly,
		webgpu: "gpu" in nav,
		audioWorklet: "AudioWorkletNode" in globalThis,
		wakeLock: "wakeLock" in nav,
		clockStepMs: tick(),
	};
}
