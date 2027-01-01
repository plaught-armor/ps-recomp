// A picture a port draws over the game's: its menu, a message. Both renderers
// show it, the GPU GS from gpu_overlay.odin and the software GS through SDL
// (ps2/host/overlay.odin).
package ps2_gs

// px is w x h pixels, 0xAARRGGBB as core.font_glyph draws them, rows from the
// top, the colours not multiplied by the alpha; empty (the default) shows
// nothing and costs nothing. x, y, dw and dh are where it goes, in the
// window's own pixels, so a port that draws at whole multiples of its size
// stays sharp. shade, 0..1, darkens the whole window under it, the bars beside
// the picture too.
Overlay :: struct {
	px:            []u32,
	w, h:          i32,
	x, y, dw, dh:  i32,
	shade:         f32,
}

// Drawn over every frame shown while px is not empty. Set it on the thread
// that owns the window (Boot.vblank's); px is read until it is set again.
overlay: Overlay

overlay_on :: proc() -> bool {
	return len(overlay.px) > 0 && len(overlay.px) >= int(overlay.w) * int(overlay.h) && overlay.w > 0 && overlay.h > 0 &&
	       overlay.dw > 0 && overlay.dh > 0
}
