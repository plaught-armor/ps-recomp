#+build !wasi
// The loading screen: while a run started from the launcher has a child make
// its native code (convert.odin child_blob), a window of its own shows the
// launcher's room and what is being done, and closes before the game's opens.
// On Android it is the activity's window, as the launcher's was before it.
//
// The child's work comes first: the window opens only when that takes a
// while, and drawing takes LOADING_SHARE of one processor at the most.
package play

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "ps:core"
import ui "ps:launcher"
import sdl "vendor:sdl2"

// How long the child works before the window opens.
@(private = "file")
LOADING_AFTER :: 300 * time.Millisecond

// The most of one processor's time drawing takes.
@(private = "file")
LOADING_SHARE :: 0.04

// The longest the window waits for an event before it looks for the child's
// end.
@(private = "file")
LOADING_LOOK :: 50 // ms

// The room's button.
@(private = "file")
LOADING_STOP :: 1

@(private = "file")
loading: struct {
	on:      bool, // wanted, and it can be shown
	open:    bool,
	stopped: bool, // the player gave up
	closed:  bool, // by closing the window or the app
	title:   string,
	place:   sdl.Rect, // where the launcher's window was; no width: anywhere
	l:       Launcher, // for its room and nothing else
	w:       Window,
}

// What the launcher gives a run in PS_LOADING: where its window is, and the
// game's title.
loading_ask :: proc(place: sdl.Rect, title: string) {
	_ = os.set_env(core.env_name("LOADING"), fmt.tprintf("%d %d %d %d %s", place.x, place.y, place.w, place.h, title))
}

// Called as a run starts, on the thread the game's window is to be on. The
// children it starts are not asked.
loading_begin :: proc() {
	s := core.env("LOADING")
	if s == "" || compat_child() {
		return
	}
	loading.on = true
	for v in ([?]^i32{&loading.place.x, &loading.place.y, &loading.place.w, &loading.place.h}) {
		at := strings.index_byte(s, ' ')
		if at < 0 {
			break
		}
		n: int
		n, _ = strconv.parse_int(s[:at], 10)
		v^, s = i32(n), s[at + 1:]
	}
	loading.title = strings.clone(s)
	_ = os.set_env(core.env_name(PROGRESS), "1")
}

// Relay the output r of child p (relay), what is being done said in the room
// meanwhile. The last line, temp allocated.
loading_relay :: proc(r: ^os.File, p: os.Process, step: string) -> string {
	if !loading.on {
		return relay(r)
	}
	Work :: struct {
		r:    ^os.File,
		last: string,
		done: bool,
	}
	w := Work{r = r}
	t := thread.create_and_start_with_poly_data(&w, proc(w: ^Work) {
		w.last = strings.clone(relay(w.r), os.heap_allocator())
		sync.atomic_store(&w.done, true)
	})
	if t == nil {
		return relay(r)
	}
	from := time.tick_now()
	what, detail, counted := "Getting the game ready", "", false
	switch step {
	case "conversion":
		detail, counted = "Later starts are quicker.", true
	case "mods compile":
		what = "Getting the mods ready"
	}
	loading.l.room.key = 0
	sync.atomic_store(&relayed.total, 0)
	for !sync.atomic_load(&w.done) {
		switch {
		case loading.open:
			loading_frame(&w.done, what, detail, counted)
			if loading.stopped {
				_ = os.process_kill(p)
			}
		case time.tick_since(from) < LOADING_AFTER || !loading.on:
			time.sleep(5 * time.Millisecond)
		case:
			loading.on = loading_open()
		}
		if loading.stopped {
			break
		}
	}
	thread.join(t)
	thread.destroy(t)
	last := strings.clone(w.last, context.temp_allocator)
	delete(w.last, os.heap_allocator())
	return last
}

// The game's window is next: close the room's. Whether the player gave up, and
// there is to be no game: the run ends, and the library is next unless the app
// is being closed.
loading_end :: proc() -> (stopped: bool) {
	if loading.open {
		w := &loading.w
		if w.tex != nil {
			sdl.DestroyTexture(w.tex)
		}
		sdl.DestroyRenderer(w.renderer)
		sdl.DestroyWindow(w.win)
		core.back_launcher(false)
		sdl.Quit()
		delete(w.px)
		ui.destroy(&loading.l)
		loading.l, loading.w = {}, {}
	}
	_ = os.unset_env(core.env_name(PROGRESS))
	delete(loading.title)
	loading.title, loading.on, loading.open = "", false, false
	if loading.stopped {
		// A run that is recorded says so, as one stopped in its game does.
		core.perf_init()
		core.back_relaunch = true
		core.perf_why("back")
		if loading.closed {core.back_closed()}
	}
	return loading.stopped
}

// Whether the player gave up: no other child is worth starting.
loading_stopped :: proc() -> bool {
	return loading.stopped
}

// False, after a message, when there is no window: the work goes on without.
@(private = "file")
loading_open :: proc() -> bool {
	if sdl.Init({.VIDEO, .EVENTS, .GAMECONTROLLER}) != 0 {
		fmt.eprintln("loading: SDL_Init:", sdl.GetError())
		return false
	}
	core.input_init(false)
	w := &loading.w
	at := loading.place
	if at.w <= 0 || at.h <= 0 {
		at = {sdl.WINDOWPOS_CENTERED, sdl.WINDOWPOS_CENTERED, WINDOW_W, WINDOW_H}
	}
	w.win = sdl.CreateWindow("ps-recomp", at.x, at.y, at.w, at.h, {.RESIZABLE})
	if w.win != nil {
		w.renderer = sdl.CreateRenderer(w.win, -1, {})
	}
	if w.renderer == nil {
		fmt.eprintln("loading: no window:", sdl.GetError())
		if w.win != nil {
			sdl.DestroyWindow(w.win)
		}
		sdl.Quit()
		w^ = {}
		return false
	}
	sdl.SetWindowMinimumSize(w.win, ui.LAYOUT_W, ui.LAYOUT_H)
	core.back_launcher(true) // Back stops the work, not the app
	loading.open = true
	return true
}

// Draw the room once, then take events until the next picture is due or the
// work is done.
@(private = "file")
loading_frame :: proc(done: ^bool, what, detail: string, counted: bool) {
	l, w := &loading.l, &loading.w
	from := time.tick_now()
	if !window_fit(w, l) {
		loading.on = false
	}
	// How much of the game's code is compiled: nothing until the child has found
	// it all. The vector units' programs and storing it all are not counted.
	part: f32 = -1
	if counted {
		of := sync.atomic_load(&relayed.total)
		part = f32(sync.atomic_load(&relayed.done)) / f32(of) if of > 0 else 0
	}
	detail := detail
	if part >= 1 {detail = "Storing it for later starts."}
	if l.room.key == 0 || part != l.room.progress {
		ui.room_show(l, {
			on = true,
			step = what,
			title = loading.title,
			detail = detail,
			progress = part,
			buttons = {{LOADING_STOP, "Stop"}, {}},
			chosen = -1, // a key held from the launcher stops nothing
		})
	}
	ui.clock(l, u64(sdl.GetTicks()))
	launcher_draw(l, w.px)
	window_show(w, l)
	took := time.duration_milliseconds(time.tick_since(from))
	next := sdl.GetTicks() + max(ui.ROOM_PACE, u32(took / LOADING_SHARE))
	for !sync.atomic_load(done) {
		left := i32(next - sdl.GetTicks())
		if left <= 0 {
			return
		}
		e: sdl.Event
		if !sdl.WaitEventTimeout(&e, min(left, LOADING_LOOK)) {
			continue
		}
		if e.type == .DROPFILE {
			sdl.free(rawptr(e.drop.file)) // not now
			continue
		}
		was := l.room.key
		l.picked = 0
		a := window_event(w, l, e)
		ui.step(l, a)
		if a == .Quit || a == .Back || l.picked == LOADING_STOP {
			loading.stopped, loading.closed = true, a == .Quit
			return
		}
		if l.room.key != was {
			return // another button is chosen: at once
		}
	}
}
