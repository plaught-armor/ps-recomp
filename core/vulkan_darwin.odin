// Vulkan loader library on macOS: the Vulkan loader, which finds MoltenVK
// through its ICD manifest and puts it in front of Metal.
//
// Not libMoltenVK.dylib itself: a bare library name has no search path on
// macOS, and the loader is what implements vkCreateInstance's ICD discovery,
// so pointing this at MoltenVK directly would skip it. Absolute paths for
// that reason, tried in order:
//
//   1. the application bundle, beside the binary (VK_LOADER_VENDORED), which is
//      how a single-package .app carries its own Vulkan;
//   2. Homebrew's loader on arm64.
//
// The first that loads wins, and vk_instance names the one it used.
package core

import "core:dynlib"

// Where a bundled build keeps the loader: Contents/Frameworks/, one level up
// from Contents/MacOS/bof4. tools/bundle-darwin.sh fills it in.
VK_LOADER_VENDORED :: "@executable_path/../Frameworks/libvulkan.1.dylib"

VK_LOADER_FALLBACKS := [?]string {
	VK_LOADER_VENDORED,
	"/opt/homebrew/lib/libvulkan.1.dylib",
}

// The loader vk_instance loads. vk_loader_pick sets it to the bundle's own
// copy when there is one, else Homebrew's.
VK_LOADER := VK_LOADER_FALLBACKS[1]

// Choose the loader before vk_instance: the bundle's own copy when present,
// else the system one. Loading and releasing it here proves the path works,
// so vk_instance does not retry a dylib that is not there.
vk_loader_pick :: proc() {
	for path in VK_LOADER_FALLBACKS {
		lib, ok := dynlib.load_library(path)
		if !ok {
			continue
		}
		dynlib.unload_library(lib)
		VK_LOADER = path
		return
	}
}
