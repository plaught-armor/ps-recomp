#+build linux:android
// The Android entry. The app is libmain.so, which SDL's Java activity
// loads and calls SDL_main in, on its own thread: Odin calls no main in a
// shared library. A child (convert, mid-load VU, learned) is libplay.so,
// the same code built as an executable (core.child_exe), which enters at
// main as on Linux.
package play

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:sys/android"
import "core:thread"
import "core:time"
import "ps:core"
import sdl "vendor:sdl2"

// The disc the launcher picked, played once its window is gone
// (launcher_window.odin); "" when it quit instead.
android_disc: string

// The message (SDL_AndroidSendMessage) that has the activity open the
// system picker: SDLActivity's first user command, PlayActivity.PICK.
ANDROID_PICK :: 0x8000

// The message that has the activity drop the documents library.tsv no
// longer names (PlayActivity.FORGET): param 1 after the player removed a
// disc, so a copy is deleted only once the player says so; 0 after an add
// replaced a row, its copy deleted at once.
ANDROID_FORGET :: 0x8001

// The message that has the activity start the app again on its launcher
// once this process ends (PlayActivity.RELAUNCH): Back's library, after
// the console quit (core/back.odin).
ANDROID_RELAUNCH :: 0x8002

// The message that has the activity do what Back does (PlayActivity.MENU):
// the touch pad's MENU button.
ANDROID_MENU :: 0x8010

// The message that has the activity show <data>/report/last.txt
// (PlayActivity.REPORT): param 1 for a game that stopped, whose process waits
// until the player closed it (native_report_closed).
ANDROID_REPORT :: 0x8005

@(private = "file")
report_closed: sync.Sema

@(export)
SDL_main :: proc "c" (argc: i32, argv: [^]cstring) -> i32 {
	context = runtime.default_context()
	core.perf_launched = time.tick_now()
	// An app's stdout and stderr are /dev/null; a child's inherit these.
	// A failure has nowhere to be printed.
	_ = android.redirect_stdio_to_logcat("ps-recomp")
	if !stderr_tail_init() {
		fmt.eprintln("android: stderr keeps no lines for a failed game's dialog")
	} else {
		report_log = stderr_log
	}
	// What the GPU offers a renderer, for the log of a phone's run.
	core.vk_facts()
	// The app's own storage. Set before anything runs, so a child gets it
	// from the environment and never asks SDL, which needs Java.
	files := sdl.AndroidGetInternalStoragePath()
	if files == nil {
		fmt.eprintln("android: no internal storage path:", sdl.GetError())
	}
	if core.env("DATA") == "" && files != nil {
		_ = os.set_env(core.env_name("DATA"), string(files))
	}
	// Android has no /tmp and gives an app no TMPDIR: temporary files (the
	// mid-run compile's) go in the app's cache directory, beside files/.
	// Set here, not by the activity: under a native bridge the translated
	// libc has an environment of its own, which Java's Os.setenv misses.
	if os.get_env("TMPDIR", context.temp_allocator) == "" && files != nil {
		_ = os.set_env("TMPDIR", fmt.tprintf("%s/cache", os.dir(string(files))))
	}
	// Netplay is off (ps2/host/net.odin): its rollback is untested here, and
	// tracks 4K pages, so a 16K-page kernel refuses it (core rb_start).
	fmt.eprintfln("android: netplay is off (untested on Android); rollback needs 4K pages, this kernel has %d", core.android_page_size())
	bundled_discs()
	args := make([]string, max(int(argc), 1))
	args[0] = "libmain.so"
	for i in 1 ..< int(argc) {
		args[i] = string(argv[i])
	}
	// The library, or the game the activity was started on (its disc
	// extra), then the game picked in the library. A console's quit and
	// fatal paths end the process (core.exit) rather than return here: the
	// dialog comes from there too.
	core.exit_hook = game_failed
	core.back_relaunch_hook = relaunch
	core.touch_menu = menu
	check_init()
	status := 0
	if len(args) > 1 || !check_resume() {status = run(args)}
	if check_playing {
		android_disc = check_disc
		check_scene()
		loading_ask({}, check_name)
	}
	if status == 0 && android_disc != "" {
		if !check_playing {core.playing_begin(android_disc)}
		status = run({args[0], android_disc})
	}
	core.exit_hook = nil
	if status != 0 {game_failed("")}
	return i32(status)
}

// Show why the game stopped (reason, else stderr's last lines) in a dialog, which waits
// for the player, before the process ends and the activity closes. Called
// from any thread and stack (core.exit's caller): the box goes up from a
// thread of its own, as SDL's call into Java aborts the app from a
// coroutine's stack. SDL attaches that thread to Java, and the activity
// shows the box on its UI thread.
@(private = "file")
game_failed :: proc(reason: string) {
	if check_playing {
		// The check goes on with its next scene.
		check_failed(reason if reason != "" else stderr_tail())
		relaunch()
		return
	}
	text := fmt.ctprintf("It ended with an error:\n\n%s", reason if reason != "" else stderr_tail())
	t := thread.create_and_start_with_poly_data(text, game_failed_box)
	if t == nil {
		fmt.eprintln("android: no thread for the failed game's dialog")
		return
	}
	thread.join(t)
	thread.destroy(t)
}

@(private = "file")
game_failed_box :: proc(text: cstring) {
	// The launcher's panel, as far as SDL's dialog can (docs/look.md; Look.java).
	colors := sdl.MessageBoxColorScheme {
		colors = {
			.BACKGROUND = {0x19, 0x19, 0x1b},
			.TEXT = {0xe8, 0xe8, 0xe8},
			.BUTTON_BORDER = {0x10, 0x10, 0x11},
			.BUTTON_BACKGROUND = {0x26, 0x27, 0x2a},
			.BUTTON_SELECTED = {0x3a, 0x3b, 0x3f},
		},
	}
	// The game's report is written by now (core.exit).
	_, reported := report_last()
	buttons := [2]sdl.MessageBoxButtonData{{{.RETURNKEY_DEFAULT, .ESCAPEKEY_DEFAULT}, 0, "Close"}, {{}, 1, "See the report"}}
	box := sdl.MessageBoxData {
		flags       = {.ERROR},
		title       = "The game stopped",
		message     = text,
		numbuttons  = 2 if reported && core.report_on else 1,
		buttons     = &buttons[0],
		colorScheme = &colors,
	}
	picked: i32
	if sdl.ShowMessageBox(&box, &picked) != 0 {
		fmt.eprintln("android: SDL_ShowMessageBox:", sdl.GetError())
		return
	}
	if picked == 1 && sdl.AndroidSendMessage(ANDROID_REPORT, 1) == 0 {sync.wait(&report_closed)}
}

// Ask the player whether to leave the game, as Back does. Called on the
// game's thread, from any stack.
@(private = "file")
menu :: proc() {
	core.on_host_stack(proc(_: rawptr) {
		if sdl.AndroidSendMessage(ANDROID_MENU, 0) != 0 {
			fmt.eprintln("android: no menu:", sdl.GetError())
		}
	})
}

// Ask the activity to start the app again once this process ends, and wait
// until it has the request (core.back_relaunch_wait): the message is read
// on Java's thread, which would end with this process. From a thread of its
// own, as the failed game's dialog: a console quits on a coroutine's stack.
@(private = "file")
relaunch :: proc() {
	t := thread.create_and_start(relaunch_ask)
	if t == nil {
		fmt.eprintln("android: no thread for the relaunch, the app closes")
		return
	}
	thread.join(t)
	thread.destroy(t)
}

@(private = "file")
relaunch_ask :: proc() {
	if sdl.AndroidSendMessage(ANDROID_RELAUNCH, 0) != 0 {
		fmt.eprintln("android: no relaunch message, the app closes:", sdl.GetError())
		return
	}
	if !core.back_relaunch_wait() {
		fmt.eprintln("android: the activity did not take the relaunch; the app may close")
	}
}

// PlayActivity.nativeBack: the player's Back in a game, or their answer
// (core.Back), for the console's event loop; in the launcher, Close for
// its own. Java's thread.
@(export, link_name = "Java_org_psrecomp_play_PlayActivity_nativeBack")
native_back :: proc "c" (env, class: rawptr, code: i32) {
	context = runtime.default_context()
	if code < 0 || code > i32(max(core.Back)) {
		fmt.eprintln("android: Back code", code, "unknown, ignored")
		return
	}
	core.back_push(core.Back(code))
}

// PlayActivity.nativeReport: write the report on the game under way, which Back
// holds. Whether there is one. Java's thread.
@(export, link_name = "Java_org_psrecomp_play_PlayActivity_nativeReport")
native_report :: proc "c" (env, class: rawptr) -> b8 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	return b8(report_write("the player asked for it"))
}

// PlayActivity.nativeReportClosed: the player has seen why the game stopped.
// Java's thread.
@(export, link_name = "Java_org_psrecomp_play_PlayActivity_nativeReportClosed")
native_report_closed :: proc "c" (env, class: rawptr) {
	context = runtime.default_context()
	sync.post(&report_closed)
}

// PlayActivity.nativeCutout: the screen's pixels under a cutout, which the touch
// pad and an upright picture keep clear of. Java's thread.
@(export, link_name = "Java_org_psrecomp_play_PlayActivity_nativeCutout")
native_cutout :: proc "c" (env, class: rawptr, top, right, bottom, left: i32) {
	core.touch_inset_set({top, right, bottom, left})
}

// PlayActivity.nativeRelaunchStarted: the activity that starts the app again
// is on its way (relaunch). Java's thread.
@(export, link_name = "Java_org_psrecomp_play_PlayActivity_nativeRelaunchStarted")
native_relaunch_started :: proc "c" (env, class: rawptr) {
	sync.atomic_store(&core.back_relaunch_started, true)
}

// The child's entry: libplay.so (android/child.c) is an executable that
// links this library and calls here with its argv, so a child runs the
// same code as the app without Java (it is given PS_DATA, and no window).
@(export)
ps_child_main :: proc "c" (argc: i32, argv: [^]cstring) -> i32 {
	context = runtime.default_context()
	args := make([]string, max(int(argc), 1))
	args[0] = core.ANDROID_CHILD_EXE
	for i in 1 ..< int(argc) {
		args[i] = string(argv[i])
	}
	return i32(run(args))
}
