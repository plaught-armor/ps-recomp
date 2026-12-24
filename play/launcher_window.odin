#+build !wasi
// The launcher's window: `play` with no disc image. Keyboard, controller and
// mouse each become an Action (launcher.odin), and a file or directory
// dropped on the window joins the library in place; a disc launched runs as a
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
import ui "ps:launcher"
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
WINDOW_W :: 960
WINDOW_H :: 720

Window :: struct {
	win:      ^sdl.Window,
	renderer: ^sdl.Renderer,
	tex:      ^sdl.Texture,
	px:       []u32,
	w, h:     int, // the picture
	of:       [2]i32, // the window's own pixels it is for
	held:     Action, // a direction held on a controller
	next:     u32, // when it next repeats, SDL ticks (ms, wrapping)
	stick:    Action, // the direction the left stick points
	trigger:  [2]bool, // the left and right triggers pressed past STICK_DEADZONE
	clean:    bool, // the texture holds the last picture
	back:     bool, // Android's Back closes what is open (core.back_launcher)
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
	// The controller database's mappings, and DEVICE= pinning the footer's
	// prompts, as in a game.
	core.input_init(false)
	when ODIN_PLATFORM_SUBTARGET == .Android {
		if left := core.playing_left(context.temp_allocator); left != "" && launcher_reload(&l, left) {
			ui.say(&l, "The phone closed this game. Its memory card is kept.")
		}
	}
	w: Window
	w.win = sdl.CreateWindow("ps-recomp", sdl.WINDOWPOS_CENTERED, sdl.WINDOWPOS_CENTERED, WINDOW_W, WINDOW_H, {.RESIZABLE})
	if w.win == nil {
		fmt.eprintln("SDL_CreateWindow:", sdl.GetError())
		return 1
	}
	defer sdl.DestroyWindow(w.win)
	sdl.SetWindowMinimumSize(w.win, ui.LAYOUT_W, ui.LAYOUT_H)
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
		ui.clock(&l, u64(sdl.GetTicks()))
		launcher_draw(&l, w.px)
		window_show(&w, &l)
		cmd := launcher_step(&l, window_wait(&w, &l))
		// Back closes a popup or the settings screen; on the bare list it
		// closes the app.
		if back := l.popup != .None || l.screen != .List; back != w.back {
			core.back_launcher(back)
			w.back = back
		}
		// The activity lets go of the documents library.tsv no longer
		// names (android/src/org/psrecomp/play/Documents.java forget).
		when ODIN_PLATFORM_SUBTARGET == .Android {
			if l.forget != .None && sdl.AndroidSendMessage(ANDROID_FORGET, 1 if l.forget == .Removed else 0) != 0 {
				fmt.eprintln("android: cannot ask to forget documents:", sdl.GetError())
			}
		}
		l.forget = .None
		if l.report {
			l.report = false
			when ODIN_PLATFORM_SUBTARGET == .Android {
				if sdl.AndroidSendMessage(ANDROID_REPORT, 0) != 0 {fmt.eprintln("android: no report shown:", sdl.GetError())}
			}
		}
		if l.check {
			l.check = false
			// The first scene plays as a game picked here does.
			when ODIN_PLATFORM_SUBTARGET == .Android {
				if check_begin() {
					return 0
				}
				ui.say(&l, "This app has no scenes to check with.")
			}
		}
		#partial switch cmd {
		case .Quit:
			return 0
		case .Launch:
			path := strings.clone(l.discs[l.sel].info[.Path], context.temp_allocator)
			id := strings.clone(l.discs[l.sel].id, context.temp_allocator)
			set := strings.clone(cover_id(l.games[l.game], l.discs[:]), context.temp_allocator)
			// Android: one window per activity and no exec of a child
			// that could draw to it, so the disc plays in this process
			// once the launcher's window is gone (main_android.odin).
			when ODIN_PLATFORM_SUBTARGET == .Android {
				_ = os.set_env(core.env_name("SET"), set)
				android_disc = strings.clone(path)
				loading_ask({}, l.games[l.game].title)
				return 0
			}
			// The room opens where this window is (loading.odin).
			at: sdl.Rect
			sdl.GetWindowPosition(w.win, &at.x, &at.y)
			sdl.GetWindowSize(w.win, &at.w, &at.h)
			loading_ask(at, l.games[l.game].title)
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
				ui.say(&l, fmt.tprintf("The game stopped: %s", last if last != "" else "(it printed nothing)"), true)
			}
		case .Add:
			// The activity opens the picker and drops each disc picked
			// (android/src/org/psrecomp/play/PlayActivity.java).
			when ODIN_PLATFORM_SUBTARGET == .Android {
				if sdl.AndroidSendMessage(ANDROID_PICK, 0) != 0 {
					fmt.eprintln("android: cannot ask for the picker:", sdl.GetError())
				}
			}
		case .Export:
			if home, err := os.user_home_dir(context.temp_allocator); err != nil {
				fmt.eprintln("play: no home directory to export to:", err)
				ui.say(&l, "The export failed (see the terminal).", true)
			} else {
				root, _ := filepath.join({home, "ps-recomp-ports"}, context.temp_allocator)
				launcher_export(&l, root)
			}
		}
	}
}

// Put what the last drawing changed of the picture on the window.
window_show :: proc(w: ^Window, l: ^Launcher) {
	if l.view.everything || !w.clean {
		sdl.UpdateTexture(w.tex, nil, raw_data(w.px), i32(w.w * 4))
		w.clean = true
	} else {
		for r in l.view.damage[:l.view.damages] {
			if r.w > 0 && r.h > 0 {
				to := sdl.Rect{i32(r.x), i32(r.y), i32(r.w), i32(r.h)}
				sdl.UpdateTexture(w.tex, &to, raw_data(w.px[r.y * w.w + r.x:]), i32(w.w * 4))
			}
		}
	}
	sdl.RenderClear(w.renderer)
	sdl.RenderCopy(w.renderer, w.tex, nil, nil)
	sdl.RenderPresent(w.renderer)
}

// Size the picture and its texture to the window's drawable size. False,
// after a message, when the texture cannot be made.
window_fit :: proc(w: ^Window, l: ^Launcher) -> bool {
	ow, oh: i32
	if sdl.GetRendererOutputSize(w.renderer, &ow, &oh) != 0 || ow <= 0 || oh <= 0 {
		ow, oh = WINDOW_W, WINDOW_H
	}
	if w.of == {ow, oh} && w.tex != nil {
		return true
	}
	if w.tex != nil {
		sdl.DestroyTexture(w.tex)
	}
	// A phone's points are its density's.
	dpi: f32
	when ODIN_PLATFORM_SUBTARGET == .Android {
		if sdl.GetDisplayDPI(sdl.GetWindowDisplayIndex(w.win), &dpi, nil, nil) != 0 {
			fmt.eprintln("SDL_GetDisplayDPI:", sdl.GetError())
			dpi = 0
		}
	}
	// A console's picture, shown as large as the window.
	pw, ph, k := ui.picture_size(int(ow), int(oh), dpi)
	w.tex = sdl.CreateTexture(w.renderer, .RGB888, .STREAMING, i32(pw), i32(ph))
	if w.tex == nil {
		fmt.eprintln("SDL_CreateTexture:", sdl.GetError())
		return false
	}
	sdl.SetTextureScaleMode(w.tex, .Linear)
	delete(w.px)
	w.w, w.h, w.of, w.clean = pw, ph, {ow, oh}, false
	l.view.onto = nil // a new picture, even where the old one was
	w.px = make([]u32, w.w * w.h)
	launcher_resize(l, w.w, w.h, dpi * k)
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
	if left := i32(ui.press_wait(l, u64(sdl.GetTicks()))); left >= 0 {
		if left == 0 {
			return ui.press_long(l)
		}
		timeout = left if timeout < 0 else min(timeout, left)
	}
	// A PS1 icon's next frame: a redraw then.
	if n := launcher_next_frame(l); n >= 0 {
		ms := i32(max(int(l.vblank + u64(n)) * ui.PAL_VBLANK_MS - int(sdl.GetTicks()), 1))
		timeout = ms if timeout < 0 else min(timeout, ms)
	}
	e: sdl.Event
	if !sdl.WaitEventTimeout(&e, timeout) {
		return .None
	}
	return window_event(w, l, e)
}

// What event e does. With no window (w.win nil, a test) a point of the mouse
// is the picture's.
window_event :: proc(w: ^Window, l: ^Launcher, e: sdl.Event) -> Action {
	core.input_event(e) // controller hotplug
	#partial switch e.type {
	case .KEYDOWN, .CONTROLLERBUTTONDOWN, .CONTROLLERAXISMOTION, .MOUSEBUTTONDOWN, .MOUSEMOTION, .MOUSEWHEEL, .DROPFILE, .WINDOWEVENT:
		l.input_at = u64(sdl.GetTicks())
	}
	if e.type == core.BACK_EVENT {
		// Android's Back, while core.back_launcher has it close; or the
		// phone check's result asks to go on with it.
		l.check ||= e.user.code == i32(core.Back.Check)
		return .Back if e.user.code == i32(core.Back.Close) else .None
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
		case .S:
			return .Actions
		case .A:
			return .Saves
		case .ESCAPE, .BACKSPACE:
			return .Back
		case .TAB:
			return .Menu
		case .DELETE:
			return .Remove
		case .X:
			return .Export
		case .INSERT:
			when ODIN_PLATFORM_SUBTARGET == .Android {
				return .Add
			}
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
			return ui.pad_x(l)
		case .Y:
			return ui.pad_y(l)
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
	case .MOUSEBUTTONDOWN:
		if e.button.button != sdl.BUTTON_LEFT {
			return .None
		}
		a, cmd := ui.pointer_down(l, mouse_x(w, e.button.x), mouse_y(w, e.button.y), int(e.button.clicks), u64(sdl.GetTicks()))
		launcher_do(l, cmd)
		return a
	case .MOUSEBUTTONUP:
		return ui.pointer_up(l)
	case .MOUSEMOTION:
		if e.motion.state & sdl.BUTTON_LMASK != 0 {
			return ui.pointer_move(l, mouse_x(w, e.motion.x), mouse_y(w, e.motion.y))
		}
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
	case .MOUSEWHEEL:
		if e.wheel.y > 0 {
			return .Up
		}
		if e.wheel.y < 0 {
			return .Down
		}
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

// A window point as a picture point.
@(private = "file")
mouse_x :: proc(w: ^Window, x: i32) -> int {
	if w.win == nil {
		return int(x)
	}
	ww, wh: i32
	sdl.GetWindowSize(w.win, &ww, &wh)
	return int(x) * w.w / max(int(ww), 1)
}

@(private = "file")
mouse_y :: proc(w: ^Window, y: i32) -> int {
	if w.win == nil {
		return int(y)
	}
	ww, wh: i32
	sdl.GetWindowSize(w.win, &ww, &wh)
	return int(y) * w.h / max(int(wh), 1)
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
