#+build wasi
// The SDL2 image to look SDL_RenderSetVSync up in, in the web build: the
// same lookup by the Linux name that every host made before the hosts split.
package psx_host

import sdl "vendor:sdl2"

render_set_vsync_handle :: proc() -> rawptr {
	return sdl.LoadObject(SDL_LIBRARY)
}
