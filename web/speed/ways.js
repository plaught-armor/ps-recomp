// The ways a frame's work can be run at a steady 60 a second, one run of a
// way, and which is best. A phone gives a thread that sleeps a slower chip
// or a slower clock, so the same work can take twice as long for resting
// between frames: what is measured is that, not the work.
import { FRAME, halves } from "./code.js";
import { ASLEEP, at, code, draw, DROPPED, SLOT } from "./pace.js";
import * as raster from "./raster.js";

export const LAYERS = 8;
export const SECS = 6; // a run, of which the first is left out
const SETTLE = 1;

// code: how the Worker waits (code-worker.js's pace), split: over two of
// them, depth: how many drawn frames may be under way.
export const WAYS = [
	{ id: "flat", name: "Code, one frame after another", code: "flat" },
	{ id: "sleep", name: "Code, sleeping by timer between frames", code: "sleep" },
	{ id: "wait", name: "Code, sleeping on a lock between frames", code: "wait" },
	{ id: "spin", name: "Code, never resting", code: "spin" },
	{ id: "split", name: "Code on two threads, never resting", code: "spin", split: true },
	{ id: "draw1", name: "Drawing, one frame at a time", depth: 1 },
	{ id: "draw2", name: "Drawing, two frames under way", depth: 2 },
	{ id: "both", name: "Code never resting, and drawing, together", code: "spin", depth: 2 },
];

// How much of the made-up frame to repeat: 11 of the 16.7 ms at most, so a
// device that cannot do the whole frame still shows which way is best and
// whether it slows down. No drawing where even one layer would be late.
export function load(codeMs, drawMs) {
	const share = Math.min(1, 11 / codeMs);
	return {
		share,
		laps: Object.fromEntries(Object.entries(FRAME).map(([k, n]) => [k, Math.max(1, Math.round(n * share))])),
		layers: drawMs ? Math.min(LAYERS, Math.floor((LAYERS * 11) / drawMs)) : 0,
	};
}

// What one stretch of running gave.
export const tally = () => ({ code: [], codeDropped: 0, wall: [], gpu: [], drawDropped: 0 });
const kept = (done, dropped) => (done + dropped === 0 ? null : Math.round((1000 * done) / (done + dropped)) / 10);
const two = (v) => (v === null ? null : Number(v.toPrecision(3)));
export function summary(t) {
	const s = {};
	if (t.code.length + t.codeDropped > 0) Object.assign(s, { codeMs: two(at(t.code, 0.5)), codeSlowMs: two(at(t.code, 0.95)), codeOnTime: kept(t.code.length, t.codeDropped) });
	if (t.wall.length + t.drawDropped > 0) Object.assign(s, { drawMs: two(at(t.wall, 0.5)), drawSlowMs: two(at(t.wall, 0.95)), gpuMs: two(at(t.gpu, 0.5)), gpuSlowMs: two(at(t.gpu, 0.95)), drawOnTime: kept(t.wall.length, t.drawDropped) });
	s.onTime = Math.min(s.codeOnTime ?? 100, s.drawOnTime ?? 100);
	return s;
}

// Runs a way until stop, or for secs, telling the tally that into() gives.
// rig: {workers: [one or two], laps, r: raster or null}.
export function start(rig, way, secs, into) {
	const parts = !way.code ? [] : way.split ? halves(rig.laps).map((laps, k) => ({ w: rig.workers[k], laps })) : [{ w: rig.workers[0], laps: rig.laps }];
	const c = parts.length === 0 ? null : code(parts, way.code, secs, (ms) => {
		const t = into();
		if (!t || ms === ASLEEP) return;
		if (ms === DROPPED) t.codeDropped++;
		else t.code.push(ms);
	});
	const d = !way.depth || !rig.r ? null : draw(rig.r, way.depth, ({ wall, gpu }) => {
		const t = into();
		if (!t) return;
		t.wall.push(wall);
		if (gpu !== null) t.gpu.push(gpu);
	}, (n) => into() && (into().drawDropped += n));
	const stop = () => (c?.stop(), d?.stop());
	const done = (c ? c.done : new Promise((r) => setTimeout(r, secs * 1000))).finally(() => d?.stop());
	return { stop, done };
}

export async function measure(rig, way) {
	const t = tally();
	const from = performance.now() + 60 + SETTLE * 1000; // the chip finds its pace first
	const run = start(rig, way, SECS, () => (performance.now() < from ? null : t));
	await run.done;
	const s = summary(t);
	// Nothing waited for a slot, so on time is: done within one.
	if (way.code === "flat") s.onTime = s.codeOnTime = kept(t.code.filter((ms) => ms <= SLOT).length, t.code.filter((ms) => ms > SLOT).length);
	return s;
}

// The best of runs ({way id: summary}): for the code the way that rests most
// among those that keep up with room to spare, else the one with the quickest
// slow frames. Resting is worth having only if it costs nothing.
export function best(runs) {
	const tried = ["wait", "sleep", "spin", "split"].filter((id) => runs[id]?.codeMs);
	const top = Math.max(...tried.map((id) => runs[id].onTime));
	const code = tried.find((id) => runs[id].onTime >= top - 0.5 && runs[id].codeSlowMs <= 0.8 * SLOT)
		?? tried.sort((a, b) => runs[a].codeSlowMs - runs[b].codeSlowMs)[0] ?? "spin";
	const one = runs.draw1?.onTime ?? 0, both = runs.draw2?.onTime ?? 0;
	return { code, depth: one > both + 0.5 ? 1 : 2 };
}
