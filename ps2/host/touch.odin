package ps2_host

// The touch pad over the software GS's picture: the DualShock 2's layout
// from core (touch.odin, touch_draw.odin), drawn on the whole surface.

import "core:fmt"
import "ps:core"
import sdl "vendor:sdl2"

// Draw the pad, lit as the fingers hold it, after the picture.
@(private)
touch_draw :: proc() {
	w, h: i32
	sdl.GetRendererOutputSize(ren, &w, &h)
	if w <= 0 || h <= 0 {return}
	l := core.pad_layout(w, h)
	if built, failed := core.pad_art_ready(ren, l, picture_rect(ren)); built {
		// Once per size: a pad SDL cannot make is drawn without the parts it lacks.
		if failed > 0 {fmt.eprintfln("pad: texture: %s (%d)", sdl.GetError(), failed)}
		fmt.eprintfln("pad: laid out for %dx%d", w, h)
	}
	core.pad_draw(l, core.touch_held(), 1)
}
