#+build !wasi
// The launcher's window: `play` with no disc image. Keyboard, controller,
// mouse and touch each become an Action (launcher.odin; mouse and touch go
// through launcher_pointer.odin), and a file or directory dropped on the
// window joins the library in place; a disc launched runs as a
// child `play <disc image>` with this process's environment unchanged but
// for the TTY hint (core/env.odin), while the window hides. Its stderr
// reaches the terminal as it would without the launcher and is copied to
// the disc's play.log as plain lines; a run that fails shows its last
// stderr line.
//
// Hiding the window while a run plays, and dropping a file on it, are
// untested off Linux.
package play

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "ps:core"
import sdl "vendor:sdl2"

// A held direction repeats after REPEAT_FIRST ms, then every REPEAT_NEXT.
@(private = "file")
REPEAT_FIRST :: 400
@(private = "file")
REPEAT_NEXT :: 80

// A stick past this (of 32767) is a direction.
@(private = "file")
STICK_DEADZONE :: 16000

// The window's first size.
@(private = "file")
WINDOW_W :: 960
@(private = "file")
WINDOW_H :: 720

@(private = "file")
Window :: struct {
	win:      ^sdl.Window,
	renderer: ^sdl.Renderer,
	tex:      ^sdl.Texture,
	px:       []u32,
	w, h:     int,
	held:     Action, // a direction held on a controller
	next:     u32, // when it next repeats, SDL ticks (ms, wrapping)
	stick:    Action, // the direction the left stick points
	trigger:  [2]bool, // the left and right triggers pressed past STICK_DEADZONE
}

// Run the launcher; exe is the play executable it starts each disc with.
// The exit status: 0, or 1 on a failure.
launcher :: proc(exe: string) -> int {
	l: Launcher
	defer launcher_destroy(&l)
	if !launcher_init(&l) {
		return 1
	}
	if sdl.Init({.VIDEO, .EVENTS, .GAMECONTROLLER}) != 0 {
		fmt.eprintln("SDL_Init:", sdl.GetError())
		return 1
	}
	defer sdl.Quit()
	w: Window
	w.win = sdl.CreateWindow("ps-recomp", sdl.WINDOWPOS_CENTERED, sdl.WINDOWPOS_CENTERED, WINDOW_W, WINDOW_H, {.RESIZABLE})
	if w.win == nil {
		fmt.eprintln("SDL_CreateWindow:", sdl.GetError())
		return 1
	}
	defer sdl.DestroyWindow(w.win)
	sdl.SetWindowMinimumSize(w.win, LAYOUT_W, LAYOUT_H)
	w.renderer = sdl.CreateRenderer(w.win, -1, {})
	if w.renderer == nil {
		fmt.eprintln("SDL_CreateRenderer:", sdl.GetError())
		return 1
	}
	defer sdl.DestroyRenderer(w.renderer)
	defer delete(w.px)
	defer if w.tex != nil {sdl.DestroyTexture(w.tex)}
	// Its own path, so a run started from another directory finds it.
	self := exe
	if p, err := os.get_executable_path(context.allocator); err == nil {
		self = p
	}
	for {
		free_all(context.temp_allocator)
		if !window_fit(&w, &l) {
			return 1
		}
		l.vblank = u64(sdl.GetTicks()) / PAL_VBLANK_MS
		launcher_draw(&l, w.px)
		sdl.UpdateTexture(w.tex, nil, raw_data(w.px), i32(w.w * 4))
		sdl.RenderClear(w.renderer)
		sdl.RenderCopy(w.renderer, w.tex, nil, nil)
		sdl.RenderPresent(w.renderer)
		cmd := launcher_step(&l, window_wait(&w, &l))
		switch cmd {
		case .None:
		case .Quit:
			return 0
		case .Launch:
			path := strings.clone(l.discs[l.sel].info[.Path], context.temp_allocator)
			id := strings.clone(l.discs[l.sel].id, context.temp_allocator)
			set := strings.clone(cover_id(l.games[l.game], l.discs[:]), context.temp_allocator)
			sdl.HideWindow(w.win)
			ok, last := run_disc(self, path, id, set)
			sdl.FlushEvents(.FIRSTEVENT, .LASTEVENT)
			w.held, w.stick = .None, .None
			sdl.ShowWindow(w.win)
			sdl.RaiseWindow(w.win)
			if !launcher_reload(&l, path) {
				return 1
			}
			if !ok {
				launcher_toast(&l, fmt.tprintf("The run failed: %s", last if last != "" else "(it printed nothing)"))
			}
		case .Export:
			if home, err := os.user_home_dir(context.temp_allocator); err != nil {
				fmt.eprintln("play: no home directory to export to:", err)
				launcher_toast(&l, "The export failed (see the terminal).")
			} else {
				root, _ := filepath.join({home, "ps-recomp-ports"}, context.temp_allocator)
				launcher_export(&l, root)
			}
		}
	}
}

// Size the picture and its texture to the window's drawable size. False,
// after a message, when the texture cannot be made.
@(private = "file")
window_fit :: proc(w: ^Window, l: ^Launcher) -> bool {
	ow, oh: i32
	if sdl.GetRendererOutputSize(w.renderer, &ow, &oh) != 0 || ow <= 0 || oh <= 0 {
		ow, oh = WINDOW_W, WINDOW_H
	}
	if int(ow) == w.w && int(oh) == w.h && w.tex != nil {
		return true
	}
	if w.tex != nil {
		sdl.DestroyTexture(w.tex)
	}
	w.tex = sdl.CreateTexture(w.renderer, .RGB888, .STREAMING, ow, oh)
	if w.tex == nil {
		fmt.eprintln("SDL_CreateTexture:", sdl.GetError())
		return false
	}
	delete(w.px)
	w.w, w.h = int(ow), int(oh)
	w.px = make([]u32, w.w * w.h)
	launcher_resize(l, w.w, w.h)
	return true
}

// The next action: an event, or a held direction's repeat. A window event
// that needs only a redraw gives None.
@(private = "file")
window_wait :: proc(w: ^Window, l: ^Launcher) -> Action {
	timeout := i32(-1)
	if w.held != .None {
		now := sdl.GetTicks()
		if i32(now - w.next) >= 0 {
			w.next = now + REPEAT_NEXT
			return w.held
		}
		timeout = i32(w.next - now)
	}
	// A PS1 icon's next frame: a redraw then.
	if n := launcher_next_frame(l); n >= 0 {
		ms := i32(max(int(l.vblank + u64(n)) * PAL_VBLANK_MS - int(sdl.GetTicks()), 1))
		timeout = ms if timeout < 0 else min(timeout, ms)
	}
	e: sdl.Event
	if !sdl.WaitEventTimeout(&e, timeout) {
		return .None
	}
	core.input_event(e) // controller hotplug
	launcher_input_event(l, e)
	ww, wh: i32
	sdl.GetWindowSize(w.win, &ww, &wh)
	if p, ok := launcher_pointer_event(e, int(ww), int(wh), w.w, w.h); ok {
		return launcher_pointer(l, p)
	}
	#partial switch e.type {
	case .QUIT:
		return .Quit
	case .KEYDOWN:
		#partial switch e.key.keysym.sym {
		case .UP:
			return .Up
		case .DOWN:
			return .Down
		case .LEFT:
			return .Left
		case .RIGHT:
			return .Right
		case .PAGEUP:
			return .Page_Up
		case .PAGEDOWN:
			return .Page_Down
		case .LEFTBRACKET:
			return .Prev_Disc
		case .RIGHTBRACKET:
			return .Next_Disc
		case .RETURN, .KP_ENTER:
			return .Ok
		case .ESCAPE, .BACKSPACE:
			return .Back
		case .TAB:
			return .Menu
		case .DELETE:
			return .Remove
		case .X:
			return .Export
		}
	case .CONTROLLERBUTTONDOWN:
		#partial switch sdl.GameControllerButton(e.cbutton.button) {
		case .DPAD_UP:
			return press(w, .Up)
		case .DPAD_DOWN:
			return press(w, .Down)
		case .DPAD_LEFT:
			return press(w, .Left)
		case .DPAD_RIGHT:
			return press(w, .Right)
		case .LEFTSHOULDER:
			return .Prev_Disc
		case .RIGHTSHOULDER:
			return .Next_Disc
		case .A:
			return .Ok
		case .B:
			return .Back
		case .X:
			return .Menu
		case .Y:
			return launcher_y(l)
		case .START:
			return .Launch
		}
	case .CONTROLLERBUTTONUP:
		#partial switch sdl.GameControllerButton(e.cbutton.button) {
		case .DPAD_UP:
			release(w, .Up)
		case .DPAD_DOWN:
			release(w, .Down)
		case .DPAD_LEFT:
			release(w, .Left)
		case .DPAD_RIGHT:
			release(w, .Right)
		}
	case .CONTROLLERAXISMOTION:
		axis := sdl.GameControllerAxis(e.caxis.axis)
		if axis == .TRIGGERLEFT || axis == .TRIGGERRIGHT {
			// A trigger pressed pages, once per press.
			t := 0 if axis == .TRIGGERLEFT else 1
			down := int(e.caxis.value) > STICK_DEADZONE
			if down == w.trigger[t] {
				return .None
			}
			w.trigger[t] = down
			return .None if !down else (.Page_Up if t == 0 else .Page_Down)
		}
		if axis != .LEFTX && axis != .LEFTY {
			return .None
		}
		pad := sdl.GameControllerFromInstanceID(e.caxis.which)
		if pad == nil {
			return .None
		}
		x := int(sdl.GameControllerGetAxis(pad, .LEFTX))
		y := int(sdl.GameControllerGetAxis(pad, .LEFTY))
		dir := Action.None
		if max(abs(x), abs(y)) > STICK_DEADZONE {
			dir = (.Up if y < 0 else .Down) if abs(y) >= abs(x) else (.Left if x < 0 else .Right)
		}
		if dir == w.stick {
			return .None
		}
		release(w, w.stick)
		w.stick = dir
		return press(w, dir) if dir != .None else .None
	case .DROPBEGIN:
		// Every file of one drop, to DROPCOMPLETE, gets one toast.
		launcher_drop_begin(l)
	case .DROPFILE:
		// SDL's copy is ours to free.
		path := strings.clone_from_cstring(e.drop.file, context.temp_allocator)
		sdl.free(rawptr(e.drop.file))
		launcher_add(l, path)
	case .DROPCOMPLETE:
		launcher_drop_end(l)
	}
	return .None
}

// A held direction: act now, repeat while held.
@(private = "file")
press :: proc(w: ^Window, a: Action) -> Action {
	w.held, w.next = a, sdl.GetTicks() + REPEAT_FIRST
	return a
}

@(private = "file")
release :: proc(w: ^Window, a: Action) {
	if a != .None && w.held == a {
		w.held = .None
	}
}

// The device that sent SDL event e, as l's input device for the footer's
// labels (launcher_footer.odin): a key pressed, a controller's button
// pressed or its stick or trigger past the dead zone (the controller's kind
// with it), the mouse or a finger. A controller connected sends no input.
launcher_input_event :: proc(l: ^Launcher, e: sdl.Event) {
	#partial switch e.type {
	case .KEYDOWN:
		l.device = .Keys
	case .CONTROLLERBUTTONDOWN:
		l.device, l.pad = .Pad, pad_kind_of(e.cbutton.which)
	case .CONTROLLERAXISMOTION:
		if abs(int(e.caxis.value)) > STICK_DEADZONE {
			l.device, l.pad = .Pad, pad_kind_of(e.caxis.which)
		}
	case .MOUSEMOTION, .MOUSEBUTTONDOWN, .MOUSEWHEEL, .FINGERDOWN, .FINGERMOTION:
		l.device = .Mouse
	}
}

// Whose face buttons controller which has; an Xbox's when SDL cannot say.
@(private = "file")
pad_kind_of :: proc(which: sdl.JoystickID) -> Pad_Kind {
	pad := sdl.GameControllerFromInstanceID(which)
	return pad_kind(sdl.GameControllerGetType(pad) if pad != nil else .UNKNOWN)
}

// A controller type's face buttons: PlayStation's for SDL's PS3 to PS5,
// Nintendo's for a Switch Pro controller, else Xbox's.
pad_kind :: proc(t: sdl.GameControllerType) -> Pad_Kind {
	#partial switch t {
	case .PS3, .PS4, .PS5:
		return .PlayStation
	case .NINTENDO_SWITCH_PRO:
		return .Nintendo
	}
	return .Xbox
}

// SDL event e as a launcher pointer event (launcher_pointer.odin), at a
// picture point of the pw x ph picture shown in a ww x wh window (SDL's
// window units: they differ on a high-density display); false for any other
// event, and for the mouse events SDL makes from a touch, so one tap is not
// two (the finger's own events stand for it).
launcher_pointer_event :: proc(e: sdl.Event, ww, wh, pw, ph: int) -> (p: Pointer_Event, ok: bool) {
	at :: proc(v: i32, win, pic: int) -> int {
		return int(v) * pic / max(win, 1)
	}
	// A finger's point is a fraction of the window's size.
	frac :: proc(v: f32, pic: int) -> int {
		return clamp(int(v * f32(pic)), 0, max(pic - 1, 0))
	}
	#partial switch e.type {
	case .MOUSEMOTION:
		if e.motion.which == sdl.TOUCH_MOUSEID {
			return
		}
		return {kind = .Move, x = at(e.motion.x, ww, pw), y = at(e.motion.y, wh, ph)}, true
	case .MOUSEBUTTONDOWN, .MOUSEBUTTONUP:
		if e.button.which == sdl.TOUCH_MOUSEID {
			return
		}
		p = {x = at(e.button.x, ww, pw), y = at(e.button.y, wh, ph)}
		down := e.type == .MOUSEBUTTONDOWN
		switch e.button.button {
		case sdl.BUTTON_LEFT:
			p.kind = .Press if down else .Release
			return p, true
		case sdl.BUTTON_RIGHT:
			p.kind = .Back
			return p, down
		}
	case .MOUSEWHEEL:
		if e.wheel.which == sdl.TOUCH_MOUSEID || e.wheel.y == 0 {
			return
		}
		return {kind = .Wheel, wheel = int(e.wheel.y)}, true
	case .FINGERDOWN, .FINGERUP, .FINGERMOTION:
		kind := Pointer_Kind.Move
		if e.type == .FINGERDOWN {
			kind = .Press
		} else if e.type == .FINGERUP {
			kind = .Release
		}
		return {kind = kind, x = frac(e.tfinger.x, pw), y = frac(e.tfinger.y, ph), touch = true, finger = i64(e.tfinger.fingerId)}, true
	case .WINDOWEVENT:
		if e.window.event == .LEAVE {
			return {kind = .Leave}, true
		}
	}
	return
}

// Run `exe path` and wait for it, its stderr copied to the terminal and to
// the play.log of disc id, with PS_SET the id its game's pictures are kept
// under (cover_id). Whether it ended with status 0, and its last non-empty
// stderr line (temp allocated) or why it could not start.
run_disc :: proc(exe, path, id, set: string) -> (ok: bool, last: string) {
	dir, has_dir := core.disc_dir(id, context.temp_allocator)
	if !has_dir {
		return false, "no directory for the disc"
	}
	log_path := core.disc_path(dir, .Play_Log, context.temp_allocator)
	log, lerr := os.open(log_path, {.Write, .Create, .Trunc})
	if lerr != nil {
		fmt.eprintln("play: cannot write", log_path, lerr)
	}
	defer if log != nil {os.close(log)}
	r, wr, perr := os.pipe()
	if perr != nil {
		return false, fmt.tprint("cannot make a pipe:", perr)
	}
	defer os.close(r)
	// The run writes its stderr as it would to the terminal this one's
	// stderr is (convert.odin).
	if os.is_tty(os.stderr) {
		_ = os.set_env(core.env_name("TTY"), "1")
	}
	_ = os.set_env(core.env_name("SET"), set)
	p, serr := os.process_start({command = {exe, path}, stdin = os.stdin, stdout = os.stdout, stderr = wr})
	os.close(wr)
	if serr != nil {
		return false, fmt.tprint("cannot start", exe, serr)
	}
	last = tee(r, log)
	state, werr := os.process_wait(p)
	if werr != nil {
		return false, fmt.tprint("cannot wait for the run:", werr)
	}
	return state.exited && state.success && state.exit_code == 0, last
}

// Copy r to stderr as it is and to log (when not nil) as log_strip makes
// it, until r closes. The last non-empty line, temp allocated.
@(private = "file")
tee :: proc(r: ^os.File, log: ^os.File) -> string {
	buf, plain: [4096]u8
	line, last: [dynamic]u8
	line.allocator = context.temp_allocator
	last.allocator = context.temp_allocator
	esc: Log_Escape
	for {
		n, err := os.read(r, buf[:])
		if n > 0 {
			_, _ = os.write(os.stderr, buf[:n])
			k := log_strip(&esc, buf[:n], plain[:])
			for c in plain[:k] {
				if c != '\n' {
					append(&line, c)
					continue
				}
				if len(strings.trim_space(string(line[:]))) > 0 {
					clear(&last)
					append(&last, ..line[:])
				}
				clear(&line)
			}
			if log != nil {
				_, _ = os.write(log, plain[:k])
			}
		}
		if err != nil || n <= 0 {
			break
		}
	}
	if len(strings.trim_space(string(line[:]))) > 0 {
		return string(line[:])
	}
	return string(last[:])
}

// Where log_strip is in a terminal escape sequence, kept from one chunk of
// output to the next.
Log_Escape :: enum u8 {
	None,
	Esc, // after ESC
	Csi, // inside ESC [, until its final byte
}

// Copy src to dst (at least as long) as plain lines for a log: a carriage
// return (a line a terminal overwrites) a line break, every ESC sequence
// dropped (ESC [ ... to its final byte 0x40..0x7e; ESC and one byte
// otherwise). esc carries a sequence cut between chunks. The bytes written.
log_strip :: proc(esc: ^Log_Escape, src, dst: []u8) -> int {
	k := 0
	for c in src {
		switch esc^ {
		case .Esc:
			esc^ = .Csi if c == '[' else .None
			continue
		case .Csi:
			if c >= 0x40 && c <= 0x7e {
				esc^ = .None
			}
			continue
		case .None:
		}
		switch c {
		case 0x1b:
			esc^ = .Esc
		case '\r':
			dst[k] = '\n'
			k += 1
		case:
			dst[k] = c
			k += 1
		}
	}
	return k
}
