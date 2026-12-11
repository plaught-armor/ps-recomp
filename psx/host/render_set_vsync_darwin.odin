#+build darwin
// The SDL2 image to look SDL_RenderSetVSync up in, on macOS.
//
// The port links SDL2, so the symbol is in the main program's own symbol
// table. macOS has no search path for a bare dylib name: dlopen("libSDL2-2.0.0
// .dylib") fails there, while a NULL handle asks for the main program.
package psx_host

import "core:sys/posix"

render_set_vsync_handle :: proc() -> rawptr {
	return posix.dlopen(nil, posix.RTLD_Flags{.LAZY})
}
