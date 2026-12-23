// The measuring half of the speed page: plays packed GS streams
// (streams.js) on the player's own WebGPU GS (web/gs-gpu.js), checks the
// pictures against the software GS's and takes the times.
import { GsGpu, OP } from "./gs-gpu.js";
import { hash } from "./streams.js";

export const SLOT = 1000 / 60;
const AHEAD = 2; // frames on their way at most, as the player keeps them

export const at = (list, share) => {
	const s = [...list].sort((x, y) => x - y);
	return s.length === 0 ? null : s[Math.min(s.length - 1, Math.floor(s.length * share))];
};
const pause = (ms) => new Promise((r) => setTimeout(r, ms));

export async function makeRig(canvas, shaders) {
	const g = await GsGpu.make({ timestamps: true, canvas, shaders, specialize: "off", feedback: "exact" });
	const i = g.info ?? {};
	const done = () => g.device.queue.onSubmittedWorkDone();
	const check = () => {
		if (g.error) throw g.error;
		if (g.lost) throw new Error("the graphics chip stopped answering");
	};
	const mode = (specialize, feedback) => Object.assign(g.opts, { specialize, feedback });
	const frame = (scene, k) => {
		const [from, to] = scene.frames[k % scene.frames.length];
		const t = performance.now();
		g.exec(scene.stream, from, to);
		g.present();
		return performance.now() - t; // the processor's share
	};

	// The graphics chip's own time a frame since the last reset(), where its
	// clock can be read and no submission went untimed.
	let submits = 0;
	const reset = () => {
		submits = g.stats.submits;
		if (g.times) g.times.ms.length = 0;
	};
	const stamps = async (frames) => {
		if (!g.times) return null;
		await done();
		for (let n = -1; n !== g.times.ms.length; ) {
			n = g.times.ms.length;
			await pause(20);
		}
		const ms = g.times.ms, n = g.stats.submits - submits;
		if (ms.length === 0 || ms.some((v) => !(v > 0))) return null;
		if (n === frames) return at(ms, 0.5);
		return ms.length === n ? ms.reduce((a, b) => a + b, 0) / frames : null;
	};

	const rig = {
		name: [i.vendor, i.architecture, i.description].filter(Boolean).join(" ") || "not told",
		software: i.isFallbackAdapter === true || /swiftshader|llvmpipe|software|basic render/i.test(`${i.vendor} ${i.architecture} ${i.description}`),
		soft: g.soft,
		clock: g.times !== undefined,
		end: () => g.device.destroy(),

		// Every frame of a scene once from its start, sent back to back:
		// {gpuMs, method, cpuMs, wrong}. gpuMs is the chip's own clock's
		// ("clock") or, without one, the time from frame to frame until it said
		// it was done ("done"). wrong: null when the last picture, and for a
		// whole scene local memory, is the software GS's, else what is not.
		async once(scene, specialize, feedback) {
			mode(specialize, feedback);
			g.writeVram(scene.before);
			await done();
			const cpu = [], under = [], n = scene.frames.length, before = { ...g.stats };
			reset();
			const t = performance.now();
			for (let k = 0; k < n; k++) {
				cpu.push(frame(scene, k));
				under.push(done());
				if (under.length >= AHEAD) await under.shift();
			}
			await done();
			const wall = (performance.now() - t) / n;
			const gpuMs = await stamps(n);
			check();
			const work = ["batches", "dispatches", "serial", "snaps", "own", "special"].map((k) => [k, (g.stats[k] - before[k]) / n]);
			const screen = await g.readScreen();
			let wrong = screen.w === scene.w && screen.h === scene.h && hash(screen.data) === scene.pictures[n - 1] ? null : "picture";
			if (!wrong && scene.whole && hash(await g.readVram()) !== scene.memory) wrong = "memory";
			check();
			return { gpuMs: gpuMs ?? wall, method: gpuMs === null ? "done" : "clock", cpuMs: at(cpu, 0.5), wrong, work: Object.fromEntries(work) };
		},

		// Plays a scene until every batch has a shader of its own, or for most ms:
		// {seconds, share of batches that have one}.
		async warm(scene, feedback, most) {
			mode("async", feedback);
			const t = performance.now();
			let share = 0;
			for (let k = 0; performance.now() - t < most; k++) {
				const { batches, special } = g.stats;
				for (let i = 0; i < scene.frames.length; i++) {
					frame(scene, i);
					await done();
					await g.settled();
					if (performance.now() - t > most) break;
				}
				check();
				const now = (g.stats.special - special) / Math.max(1, g.stats.batches - batches);
				if (now === 1 || (k >= 4 && now === share)) return { seconds: (performance.now() - t) / 1000, share: now };
				share = now;
			}
			return { seconds: (performance.now() - t) / 1000, share };
		},

		// Draws a scene round and round, a frame a 60th of a second from the
		// screen's own beat, until stop(). A slot is dropped when the page is a
		// whole slot late or AHEAD frames are still being drawn, so a frame may
		// take longer than a slot while the ones around it make up for it.
		// taken() gives and clears {done, dropped, away, cpu, wall}.
		pace(scene, specialize, feedback) {
			mode(specialize, feedback);
			const fresh = () => ({ done: 0, dropped: 0, away: 0, cpu: [], wall: [] });
			let t = fresh(), next = performance.now() + SLOT, under = 0, k = 0, stopped = false, id = 0;
			reset();
			let hid = document.hidden;
			const see = () => (hid ||= document.hidden);
			document.addEventListener("visibilitychange", see);
			const beat = () => {
				if (stopped) return;
				id = requestAnimationFrame(beat);
				const now = performance.now();
				if (now < next - 3) return; // a faster screen: not this slot's turn
				const behind = Math.max(0, Math.floor((now - next) / SLOT));
				if (hid && !document.hidden) { // the page was away: that does not count
					hid = false;
					t.away++;
					next = now + SLOT;
					return;
				}
				t.dropped += behind;
				next += (behind + 1) * SLOT;
				if (under >= AHEAD) return void t.dropped++;
				under++;
				try {
					t.cpu.push(frame(scene, k++));
				} catch (e) {
					g.error ??= e;
					stopped = true;
					return;
				}
				done().then(() => {
					under--;
					t.done++;
					t.wall.push(performance.now() - now);
				}, () => under--);
			};
			id = requestAnimationFrame(beat);
			return {
				taken: () => {
					// Slots gone by with no beat at all.
					const gone = Math.floor((performance.now() - next) / SLOT);
					if (gone > 0 && !hid && !document.hidden) {
						t.dropped += gone;
						next += gone * SLOT;
					}
					const was = t;
					t = fresh();
					check();
					const all = was.done + was.dropped, ms = g.times ? g.times.ms.splice(0).filter((v) => v > 0) : [];
					return {
						frames: all, onTime: all === 0 ? null : Math.floor((1000 * was.done) / all) / 10, away: was.away,
						cpuMs: at(was.cpu, 0.5), gpuMs: at(ms, 0.5) ?? at(was.wall, 0.5), slowMs: at(ms, 0.95) ?? at(was.wall, 0.95),
					};
				},
				async stop() {
					stopped = true;
					document.removeEventListener("visibilitychange", see);
					cancelAnimationFrame(id);
					await done();
				},
			};
		},

		// Where a wrong picture starts: the first frame that is not the software
		// GS's, and what the reference (tests/gs_stream/gs.mjs) makes of that
		// frame from the memory the GPU had before it: {frame, pixels, most}.
		async diagnose(scene, specialize) {
			const { Gs } = await import("./gs-ref.js");
			mode(specialize, "exact");
			g.writeVram(scene.before);
			const seen = [];
			for (let k = 0; k < scene.frames.length; k++) {
				const [from, to] = scene.frames[k];
				const memory = await g.readVram();
				frame(scene, k);
				const got = await g.readScreen();
				check();
				const words = scene.stream.subarray(from, to);
				if (hash(got.data) === scene.pictures[k]) {
					for (let i = 0; i < words.length; i += words[i] >>> 8) if ((words[i] & 255) === OP.STATE || (words[i] & 255) === OP.CLUT) seen.push(words.subarray(i, i + (words[i] >>> 8)));
					continue;
				}
				const ref = new Gs(memory);
				for (const r of seen) ref.record(r, 0);
				ref.run(words);
				const want = ref.pics.at(-1).px;
				let pixels = 0, most = 0;
				for (let i = 0; i < want.length; i++) {
					if (want[i] === got.data[i]) continue;
					pixels++;
					for (let b = 0; b < 32; b += 8) most = Math.max(most, Math.abs(((want[i] >>> b) & 255) - ((got.data[i] >>> b) & 255)));
				}
				return { frame: k + 1, pixels, of: want.length, most };
			}
			return null; // right this time: it comes and goes
		},
	};
	return rig;
}

// The first n frames of a scene; memory's hash is for all of it only.
export const cut = (scene, n) => ({ ...scene, whole: n >= scene.frames.length, frames: scene.frames.slice(0, n) });
