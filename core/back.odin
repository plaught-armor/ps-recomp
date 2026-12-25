package core

@(require) import "core:fmt" // used only on Android
import "core:sync"
import "core:time"
import sdl "vendor:sdl2"

// Android's Back in a game (PlayActivity.onBackPressed) asks the player
// what they want: the library, a report, fast-forward. It holds the console while they answer. Java
// pushes BACK_EVENT on its own thread (play/main_android.odin nativeBack),
// as SDL_PushEvent allows: code Hold at once, then the answer, Keep or
// Library. The console's event loop reads it with the others (back_hold).
// In the launcher, while something is open over its list
// (back_launcher), Java pushes Close instead, and the launcher closes it.
// Elsewhere nothing pushes it, and every proc here does nothing.
BACK_EVENT :: sdl.EventType(u32(sdl.EventType.USEREVENT) + 1)

Back :: enum i32 {
	Hold,
	Keep,
	Library,
	Close, // the launcher's: close what is open
	Skip, // the phone check's: end this scene, go on with the next
	Check, // the launcher's: go on with a check that was stopped
	Fast, // keep playing, fast-forwarded or no longer (fast.odin)
}

// What back_hold did with an event: not Back's (None), held the console
// until the player kept playing (Resumed), or the console is to quit as on
// a desktop quit (Quit): the player chose the library, or the app is
// closing (SDL_QUIT) while held.
Back_Result :: enum {
	None,
	Resumed,
	Quit,
}

// The player chose the library: once the console has quit as on a desktop
// quit (its cards written), exit has back_relaunch_hook start the app again
// on its launcher, in a new process, as the consoles hold process-wide
// state.
back_relaunch: bool

// Set by play on Android (main_android.odin): starts the app again on its
// launcher once this process ends. Called by exit, code 0, after the
// player chose the library.
back_relaunch_hook: proc()

// The hint Java reads (SDLActivity.nativeGetHintBoolean) to tell a game,
// whose Back asks the player, from the launcher, whose Back closes the
// app as before.
BACK_HINT :: "PS_BACK_HOLDS"

// The hint Java reads for a scene of the phone check, whose Back may also
// skip the scene (play/check.odin).
BACK_CHECK_HINT :: "PS_BACK_CHECK"

// Called by play as a game starts: from now on Back asks the player.
back_ready :: proc() {
	when ODIN_PLATFORM_SUBTARGET == .Android {
		if !sdl.SetHint(BACK_HINT, "1") {
			fmt.eprintln("back: SDL_SetHint", BACK_HINT, "refused; Back closes the app")
		}
	}
}

// The hint Java reads, in the launcher, for whether Back closes what is open
// over the list (pushing Close) rather than the app.
BACK_CLOSE_HINT :: "PS_BACK_CLOSES"

// Called by the launcher as something opens over its list (open) or the
// bare list shows again.
back_launcher :: proc(open: bool) {
	when ODIN_PLATFORM_SUBTARGET == .Android {
		if !sdl.SetHint(BACK_CLOSE_HINT, "1" if open else "0") {
			fmt.eprintln("back: SDL_SetHint", BACK_CLOSE_HINT, "refused; Back closes the app")
		}
	}
}

// Push the player's Back (Hold) or answer to the console's event loop.
// Any thread.
back_push :: proc(b: Back) {
	when ODIN_PLATFORM_SUBTARGET == .Android {
		ev: sdl.Event
		ev.user = {type = BACK_EVENT, code = i32(b)}
		if !sdl.PushEvent(&ev) {
			fmt.eprintln("back: SDL_PushEvent:", sdl.GetError())
		}
	}
}

// For each event the console's loop reads: Back's Hold holds the calling
// console thread, and its sound, until the player answers, which may take
// any time (the wait has no bound: it is the player's). Events meanwhile
// go to input_event (a pad plugged in), except SDL_QUIT, which ends the
// hold as a quit. The caller restarts its pacing after Resumed.
back_hold :: proc(ev: sdl.Event) -> Back_Result {
	when ODIN_PLATFORM_SUBTARGET != .Android {
		return .None
	} else {
		if ev.type != BACK_EVENT || ev.user.code != i32(Back.Hold) {return .None}
		if audio.dev != 0 {sdl.PauseAudioDevice(audio.dev, true)}
		defer if audio.dev != 0 {sdl.PauseAudioDevice(audio.dev, false)}
		e: sdl.Event
		for {
			if !sdl.WaitEvent(&e) {
				fmt.eprintln("back: SDL_WaitEvent:", sdl.GetError(), "; the game goes on")
				return .Resumed
			}
			if e.type == .QUIT {
				back_closed()
				return .Quit
			}
			if e.type == BACK_EVENT && e.user.code == i32(Back.Keep) {return .Resumed}
			if e.type == BACK_EVENT && e.user.code == i32(Back.Fast) {
				fast_set(!fast_on)
				return .Resumed
			}
			if e.type == BACK_EVENT && (e.user.code == i32(Back.Library) || e.user.code == i32(Back.Skip)) {
				perf_why("skipped" if e.user.code == i32(Back.Skip) else "back")
				back_relaunch = true
				return .Quit
			}
			input_event(e)
		}
	}
}

// The app is being closed (SDL_QUIT), not left for its library: nothing
// starts it again.
back_closed :: proc() {
	perf_why("closed")
	back_relaunch = false
}

// Set by Java (play/main_android.odin nativeRelaunchStarted) once the
// activity that starts the app again is on its way.
back_relaunch_started: bool

// The longest back_relaunch_wait waits for Java, and its step.
BACK_RELAUNCH_WAIT :: 2 * time.Second
BACK_RELAUNCH_STEP :: 10 * time.Millisecond

// Wait, at most BACK_RELAUNCH_WAIT, for Java to say the relaunch is on its
// way, so the process does not end before Java has read the request.
// Whether it did.
back_relaunch_wait :: proc() -> bool {
	for _ in 0 ..< int(BACK_RELAUNCH_WAIT / BACK_RELAUNCH_STEP) {
		if sync.atomic_load(&back_relaunch_started) {return true}
		time.sleep(BACK_RELAUNCH_STEP)
	}
	return sync.atomic_load(&back_relaunch_started)
}
