// How a run keeps up, for the phone page's "Show speed" line: once a second,
// the frames the game made in it, and the share of the display's frames due
// at 60 a second that showed a new one of the game's. A game drawing 30 a
// second still makes 60 (one is shown twice), so 100 is full speed.
const FRAME_MS = 1001 / 60;
const EVERY_MS = 1000;

export class Rate {
	constructor() {
		this.fps = null;
		this.onTime = null;
		this.pause();
	}

	// The run stands still: nothing is due.
	pause() {
		this.at = 0;
		this.last = -1;
	}

	// Each animation frame: frames is the run's count so far. Whether a new
	// second's numbers are there.
	tick(now, frames) {
		if (this.last < 0) {
			Object.assign(this, { at: now, last: frames, first: frames, shownAt: now, shown: 0, due: 0 });
			return false;
		}
		if (frames !== this.last) {
			this.shown++;
			this.due += Math.max(1, Math.round((now - this.shownAt) / FRAME_MS));
			this.shownAt = now;
			this.last = frames;
		}
		if (now - this.at < EVERY_MS) return false;
		// Frames due since the last one shown, in a run that hangs.
		const due = this.due + Math.max(0, Math.floor((now - this.shownAt) / FRAME_MS) - 1);
		this.fps = ((frames - this.first) * 1000) / (now - this.at);
		this.onTime = due > 0 ? (100 * this.shown) / due : 0;
		Object.assign(this, { at: now, first: frames, shown: 0, due: 0 });
		return true;
	}
}
