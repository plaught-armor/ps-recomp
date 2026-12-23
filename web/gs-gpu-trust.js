// Whether the WebGPU GS may draw a game nobody asked it to draw, on this
// device, in this browser and with this version of the page: once it drew
// the check's scenes right (web/gs-gpu-check.js). What came of the check is
// kept, so it runs once. A check that began and never ended, as when the
// browser or the driver died of it, counts, and after TRIES of them no more
// is tried; so does a graphics chip lost LOSSES times while it drew.
const TRIES = 3;
const LOSSES = 2;
// A browser may take the graphics chip from a page out of sight, and the page
// may hear of it only once it is back: that long after is not a fault.
const BACK_MS = 3000;

export class Trust {
	// name: the localStorage key. version(): resolves to the page's. sure: the
	// player asked for it, so nothing is checked and nothing counted.
	constructor(name, version, sure = false) {
		this.name = name;
		this.version = version;
		this.sure = sure;
		this.checking = false;
		this.shownAt = -1e9;
		document.addEventListener("visibilitychange", () => (this.shownAt = performance.now()));
		addEventListener("pagehide", () => this.left());
	}

	// {check: whether it must draw the scenes first}, or {no: why it may not}.
	async begin() {
		if (this.sure) return { check: false };
		const adapter = await navigator.gpu.requestAdapter({ powerPreference: "high-performance" }).catch(() => null);
		if (!adapter) return { no: "this browser has no graphics chip to give" };
		const i = adapter.info ?? {};
		const key = [await this.version(), navigator.userAgent, i.vendor, i.architecture, i.device, i.description].join(" | ");
		this.kept = this.load();
		if (this.kept.key !== key) this.kept = { key, verdict: null, why: "", tries: 0, lost: 0 };
		const k = this.kept;
		if (k.verdict === "wrong") return { no: `the check of its pictures failed (${k.why})` };
		if (k.lost >= LOSSES) return { no: `the browser took it away ${k.lost} times` };
		if (k.verdict === "right") return { check: false };
		if (k.tries >= TRIES) return { no: `the check of its pictures did not end, ${k.tries} times` };
		k.tries++;
		if (!this.save()) return { no: "this browser keeps no settings" };
		this.checking = true;
		return { check: true };
	}

	// The check's end: "" when all was right, else what was wrong.
	checked(why) {
		if (!this.checking) return;
		this.checking = false;
		Object.assign(this.kept, { verdict: why === "" ? "right" : "wrong", why, tries: 0 });
		this.save();
	}

	// The player left before the check's end: no fault of its own.
	left() {
		if (!this.checking) return;
		this.checking = false;
		this.kept.tries--;
		this.save();
	}

	// The graphics chip is lost, or its shaders failed. Whether it may be
	// tried again in this run: the page was out of sight, which is no fault.
	lost(why) {
		const away = document.hidden || performance.now() - this.shownAt < BACK_MS;
		if (this.checking) {
			if (away) this.left();
			else this.checked(why);
		} else if (!away && !this.sure) {
			this.kept.lost++;
			this.save();
		}
		return away;
	}

	// What is kept of the check: "right", "wrong", or "" for nothing yet.
	verdict() {
		const k = this.load();
		return k.verdict === "wrong" || k.lost >= LOSSES || k.tries >= TRIES ? "wrong" : (k.verdict ?? "");
	}

	load() {
		try {
			return JSON.parse(localStorage.getItem(this.name)) ?? {};
		} catch {
			return {};
		}
	}

	save() {
		try {
			localStorage.setItem(this.name, JSON.stringify(this.kept));
			return true;
		} catch {
			return false;
		}
	}
}
