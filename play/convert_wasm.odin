#+build wasm32
package play

import "ps:recomp/native"

// The entry of the function a conversion that trapped was compiling, 0 for
// none. The host calls it on the module that trapped, then converts again in
// a new one with the entry in PS_CONVERT_SKIP (web/play.js conversion).
@(export, link_name = "convert_failing")
convert_failing :: proc "c" () -> u32 {return native.compiling}
