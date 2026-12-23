// Running the same frame's work 60 times a second in different ways, and
// counting what was kept up with. The code's half is code-worker.js's pace;
// this is the page's half: putting the Workers' slots together, and drawing.
//
// A slot is a 60th of a second. One frame of delay is allowed, as a game
// with one picture in hand allows it: a slot is dropped only when the work
// has fallen a whole slot behind, or, drawing, when as many pictures as may
// be under way still are. On time is the share of slots not dropped, so a
// frame that takes 15 ms in a row of others is on time and one of 20 ms is,
// until the ones after it cannot catch up.

export const SLOT = 1000 / 60;
export const DROPPED = -1;
export const ASLEEP = -2; // the page was away: the slot does not count
export const clock = () => performance.timeOrigin + performance.now();

export const at = (a, share) => {
	const s = Array.from(a).sort((x, y) => x - y);
	return s.length === 0 ? null : s[Math.min(s.length - 1, Math.floor(s.length * share))];
};

// The slots of one or two Workers running parts of a frame side by side:
// each frame's time is its slower part's. on(ms) for each slot, in order;
// ms is DROPPED or ASLEEP when it was so for either.
export function joined(workers, on) {
	const lanes = workers.map(() => []);
	let done = 0;
	return (k, times) => {
		for (const t of times) lanes[k].push(t);
		const ready = Math.min(...lanes.map((l) => l.length));
		for (let i = 0; i < ready; i++) {
			const part = lanes.map((l) => l[i]);
			on(part.includes(ASLEEP) ? ASLEEP : part.includes(DROPPED) ? DROPPED : Math.max(...part), done++);
		}
		if (ready > 0) lanes.forEach((l) => l.splice(0, ready));
	};
}

// Starts the parts of a frame ({w, laps} each) on their Workers, on one
// clock. on as joined's. secs 0: until stop. Resolves done when they end.
export function code(parts, way, secs, on) {
	const start = clock() + 60;
	const add = joined(parts, on);
	const quits = [];
	const done = Promise.all(parts.map(({ w, laps }, k) => new Promise((resolve, reject) => {
		const hear = ({ data }) => {
			if (data.slots) add(k, data.slots);
			else if (data.fail) end(reject, new Error(data.message));
			else if (data.done === "pace") end(resolve);
		};
		const end = (f, v) => (w.removeEventListener("message", hear), f(v));
		quits.push(() => w.postMessage({ do: "pause" }));
		w.addEventListener("message", hear);
		w.postMessage({ do: "pace", laps, way, start, secs });
	})));
	return { done, stop: () => quits.forEach((q) => q()) };
}

// Draws a frame a slot from the screen's own beat, with up to depth frames
// under way. on({wall, gpu}) for each frame done, in milliseconds: wall from
// handing it over to hearing it is finished, gpu what the graphics chip
// itself measured, null where it cannot. drop(n) for slots dropped.
export function draw(raster, depth, on, drop) {
	let next = clock() + 60, under = 0, stopped = false, id = 0;
	const beat = () => {
		if (stopped) return;
		id = requestAnimationFrame(beat);
		const now = clock();
		if (now < next - 3) return; // a faster screen: not this slot's turn yet
		let behind = Math.floor((now - next) / SLOT);
		if (behind * SLOT > 1000) return void (next = now + SLOT); // away
		if (behind > 0) drop(behind);
		next += (Math.max(0, behind) + 1) * SLOT;
		if (under >= depth) return drop(1);
		under++;
		const { wall, gpu } = raster.timed();
		wall.then(async (took) => {
			under--;
			if (!stopped) on({ wall: took, gpu: await gpu });
		}, () => (under--, stopped || drop(1)));
	};
	id = requestAnimationFrame(beat);
	return { stop: () => ((stopped = true), cancelAnimationFrame(id)) };
}
