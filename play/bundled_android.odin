#+build linux:android
// The free games the APK brings (android/build.sh DISCS): each disc image
// under its assets/discs, named in assets/discs/index.txt, is copied to
// <data>/free, where a disc must be to be read as a file, and added to the
// library. Once there it is the player's: taken out of the library it stays
// out until a new version of the app brings another image of that name.
package play

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "ps:core"
import sdl "vendor:sdl2"

BUNDLED_DIR :: "free"

// Bring the bundled discs up to date. Every failure is only reported: the
// library opens without the game.
bundled_discs :: proc() {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	index, ok := asset_read("discs/index.txt")
	if !ok {
		return
	}
	data, has_data := core.data_dir()
	if !has_data {
		return
	}
	dir, _ := filepath.join({data, BUNDLED_DIR})
	// Not os.make_directory_all, which an app may not use here (core/mkdir.odin).
	if err := core.make_dir_all(dir); err != nil && !os.is_dir(dir) {
		fmt.eprintln("android: cannot make", dir, err)
		return
	}
	add := make([dynamic]string)
	rest := string(index)
	for line in strings.split_lines_iterator(&rest) {
		name := strings.trim_space(line)
		if name == "" || strings.contains_any(name, "/\\\t") {
			continue
		}
		path, _ := filepath.join({dir, name})
		if _, fresh := asset_copy(fmt.tprintf("discs/%s", name), path); fresh {
			append(&add, path)
		}
	}
	// After every file is there: a sheet names its .bin.
	for path in add {
		if strings.has_suffix(path, ".bin") && os.exists(strings.concatenate({path[:len(path) - 4], ".cue"})) {
			continue
		}
		if added, _, wrote := library_add(path); !wrote || added == 0 {
			fmt.eprintln("android: the library did not take", path)
			// Copied and tried again at the next start.
			_ = os.remove(path)
		}
	}
}

// The asset name as the file at path, written only when it differs: whether
// the file is there now, and whether this call wrote it.
asset_copy :: proc(name, path: string) -> (ok, fresh: bool) #optional_ok {
	context.allocator = context.temp_allocator
	image := asset_read(name) or_return
	if have, err := os.read_entire_file(path, context.allocator); err == nil && mem.compare(have, image) == 0 {
		return true, false
	}
	if err := core.write_file_atomic(path, image); err != nil {
		fmt.eprintln("android: cannot write", path, err)
		return
	}
	fmt.eprintfln("android: %s, %d bytes", name, len(image))
	return true, true
}

// An asset whole, in context.allocator. SDL reads a relative path from the
// APK's assets.
@(private = "file")
asset_read :: proc(name: string) -> (data: []u8, ok: bool) {
	f := sdl.RWFromFile(strings.clone_to_cstring(name), "rb")
	if f == nil {
		fmt.eprintln("android: no asset", name, sdl.GetError())
		return
	}
	defer sdl.RWclose(f)
	n := int(sdl.RWsize(f))
	if n < 0 {
		return
	}
	data = make([]u8, n)
	got := 0
	for got < n {
		k := int(sdl.RWread(f, raw_data(data[got:]), 1, uint(n - got)))
		if k <= 0 {
			fmt.eprintln("android: asset", name, "ends early:", sdl.GetError())
			return nil, false
		}
		got += k
	}
	return data, true
}
