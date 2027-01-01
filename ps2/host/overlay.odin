package ps2_host

// The picture a port draws over the game's (gs.overlay) for the software GS,
// which SDL shows; the GPU GS draws its own (gs/gpu_overlay.odin).

import gs "../gs"
import sdl "vendor:sdl2"

@(private)
overlay_draw :: proc() {
	@(static) pic: ^sdl.Texture
	@(static) size: [2]i32
	o := &gs.overlay
	if o.shade > 0 {
		sdl.SetRenderDrawBlendMode(ren, .BLEND)
		sdl.SetRenderDrawColor(ren, 0, 0, 0, u8(clamp(o.shade, 0, 1) * 255 + 0.5))
		sdl.RenderFillRect(ren, nil)
	}
	if pic == nil || size != {o.w, o.h} {
		if pic != nil {sdl.DestroyTexture(pic)}
		pic, size = sdl.CreateTexture(ren, .ARGB8888, .STREAMING, o.w, o.h), {o.w, o.h}
		if pic == nil {return}
		sdl.SetTextureBlendMode(pic, .BLEND)
	}
	sdl.UpdateTexture(pic, nil, raw_data(o.px), o.w * 4)
	whole := o.dw % o.w == 0 && o.dh % o.h == 0
	sdl.SetTextureScaleMode(pic, whole ? .Nearest : .Linear)
	dst := sdl.Rect{o.x, o.y, o.dw, o.dh}
	sdl.RenderCopy(ren, pic, nil, &dst)
}
