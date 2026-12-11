#+build linux
// The SDL2 image to look SDL_RenderSetVSync up in, on Linux and Android.
//
// The loader's search path has the library's name there, so opening it by name
// finds the image the process already has. Android's linker resolves
// "libSDL2.so" against the app's own jniLibs directory.
package psx_host

import sdl "vendor:sdl2"

render_set_vsync_handle :: proc() -> rawptr {
	return sdl.LoadObject(SDL_LIBRARY)
}
