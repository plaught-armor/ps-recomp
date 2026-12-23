#+build linux:android
// What the phone check (check.odin) needs of the app: its scenes, from the
// APK, and the activity to show the result.
package play

import "core:fmt"
import "ps:core"
import sdl "vendor:sdl2"

// The message that has the activity show <data>/check/result.txt
// (PlayActivity.RESULT): param 1 offers to go on with a stopped check.
ANDROID_RESULT :: 0x8004

check_init :: proc() {
	check_asset = proc(name, path: string) -> bool {
		ok, _ := asset_copy(name, path)
		return ok
	}
	check_show = proc(stopped: bool) {
		if sdl.AndroidSendMessage(ANDROID_RESULT, 1 if stopped else 0) != 0 {
			fmt.eprintln("check: the activity did not take the result:", sdl.GetError())
		}
	}
}

// A scene is about to play: Back may skip it as well, and the screen stays on
// from its conversion on (PlayActivity.WINDOW, bit 2).
check_scene :: proc() {
	if sdl.AndroidSendMessage(core.ANDROID_WINDOW, 4) != 0 {fmt.eprintln("check: the screen may go off:", sdl.GetError())}
	if !sdl.SetHint(core.BACK_CHECK_HINT, "1") {fmt.eprintln("check: SDL_SetHint", core.BACK_CHECK_HINT, "refused")}
}
