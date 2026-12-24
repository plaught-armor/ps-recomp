package core

import "core:os"

// Called once by exit before a failed run (code != 0) ends the process,
// from whichever thread exits and on whatever stack, a coroutine's
// included, with exit's reason: Android's shows the player why the game
// stopped (play/main_android.odin), as the app has no console. nil, as on
// every other host, does nothing.
exit_hook: proc(reason: string)
// Called first, whatever the code: a game's report is finished (play/report.odin).
report_hook: proc(code: int, reason: string)

// End the process with code: every console's quit and fatal paths end here,
// so a failure that never returns to play still reaches exit_hook. reason
// is the error, already printed, for a failure whose path prints more
// after it (registers, counters); "" leaves the hook stderr's last lines.
exit :: proc(code: int, reason := "") -> ! {
	perf_end()
	if report_hook != nil {
		hook := report_hook
		report_hook = nil
		hook(code, reason)
	}
	when ODIN_PLATFORM_SUBTARGET == .Android {playing_end()}
	if code != 0 && exit_hook != nil {
		hook := exit_hook
		exit_hook = nil // once, should the hook itself fail and exit
		hook(reason)
	}
	// A quit to the library (Back, back.odin) starts the app again.
	if code == 0 && back_relaunch && back_relaunch_hook != nil {back_relaunch_hook()}
	os.exit(code)
}
