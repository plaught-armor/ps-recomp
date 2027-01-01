// ASPECT=16:9: a widescreen TV. The console's settings tell the game its
// screen is 16:9 (the OSD config's screen type), and the window shows the
// picture at 16:9: a game with a 16:9 mode draws anamorphic for it. Any
// other value, or none, is the console's 4:3.
package core

aspect_wide :: proc() -> bool {
	return env("ASPECT") == "16:9"
}
