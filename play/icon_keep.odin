// Keeping a game's icon in its icon_dir, as the cover thread does with
// ps2iodb's and the disc's (native only) and a run does with one it finds
// in RAM (harvest.odin, every target).
package play

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// The name a kept icon's .ico has in its icon_dir.
ICON_KEPT :: "list.ico"

// Where a kept icon.sys has ICON_SYS_KEPT: a byte a card's icon.sys leaves
// 0 (ps2savetools: unknown), which marks one kept with its background.
ICON_SYS_MARK :: 4
ICON_SYS_KEPT :: 1

// An icon.sys naming ICON_KEPT as its icons, with light's lights and back
// as its background, marked ICON_SYS_KEPT. Only what the launcher reads is
// written: no title.
icon_sys_make :: proc(light: Icon_Light, back: Icon_Back) -> (sys: [ICON_SYS_BYTES]u8) {
	copy(sys[:], "PS2D")
	sys[ICON_SYS_MARK] = ICON_SYS_KEPT
	put32(sys[:], SYS_BG_ALPHA, u32(back.alpha))
	for k in 0 ..< 4 {
		for c in 0 ..< 3 {
			put32(sys[:], SYS_BG_COL + k * 16 + c * 4, back.col[k] >> u32(16 - 8 * c) & 255)
		}
	}
	for i in 0 ..< 3 {
		for k in 0 ..< 3 {
			put32(sys[:], SYS_LIGHT_DIR + i * 16 + 4 * k, transmute(u32)light.dir[i][k])
			put32(sys[:], SYS_LIGHT_COL + i * 16 + 4 * k, transmute(u32)light.col[i][k])
		}
	}
	for k in 0 ..< 3 {
		put32(sys[:], SYS_AMBIENT + 4 * k, transmute(u32)light.ambient[k])
	}
	// The list, copy and delete icons, one after another.
	for k in 0 ..< 3 {
		copy(sys[ICON_SYS_LIST + k * ICON_NAME:], ICON_KEPT)
	}
	return sys
}

// The mark an icon_dir has when its icon is the one a run found in the
// game's RAM (harvest.odin): the game's own, which ps2iodb's or the disc's
// never replaces.
ICON_RAM_KEPT :: "ram"

// Whether id's icon_dir holds an icon a run found in RAM.
icon_ram_kept :: proc(data, id: string) -> bool {
	p, _ := filepath.join({icon_dir(data, id), ICON_RAM_KEPT}, context.temp_allocator)
	return os.exists(p)
}

// Keep ico, lit by light, on back, as game id's icon in icon_dir: ICON_KEPT, then
// the icon.sys (last: an icon_dir with one has its icon), each through a
// .tmp. An icon found in RAM is left in place, true; ram keeps this one as
// that, then its mark.
@(private)
icon_keep :: proc(data, id: string, ico: []u8, light: Icon_Light, back := Icon_Back{}, ram := false) -> bool {
	if !ram && icon_ram_kept(data, id) {
		return true
	}
	dir := icon_dir_make(data, id) or_return
	sys := icon_sys_make(light, back)
	return keep_file(dir, ICON_KEPT, ico) && keep_file(dir, "icon.sys", sys[:]) && (!ram || keep_file(dir, ICON_RAM_KEPT, nil))
}

// Keep a PS1 save's title and icon frames as game id's icon in icon_dir
// (ICON_PS1_KEPT), as icon_keep keeps a PS2 one.
@(private)
icon_keep_ps1 :: proc(data, id: string, title: []u8, ram := false) -> bool {
	if !ram && icon_ram_kept(data, id) {
		return true
	}
	dir := icon_dir_make(data, id) or_return
	return keep_file(dir, ICON_PS1_KEPT, title) && (!ram || keep_file(dir, ICON_RAM_KEPT, nil))
}

// Game id's icon_dir, made if it is not there.
@(private)
icon_dir_make :: proc(data, id: string) -> (dir: string, ok: bool) {
	dir = icon_dir(data, id)
	if err := os.make_directory_all(dir); err != nil && !(err == .Exist && os.is_dir(dir)) {
		fmt.eprintln("play: cannot make", dir)
		return dir, false
	}
	return dir, true
}

// Write body as dir's file name, through name.tmp.
@(private)
keep_file :: proc(dir, name: string, body: []u8) -> bool {
	out, _ := filepath.join({dir, name}, context.temp_allocator)
	tmp := strings.concatenate({out, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, body) != nil || os.rename(tmp, out) != nil {
		_ = os.remove(tmp)
		fmt.eprintln("play: cannot keep", out)
		return false
	}
	return true
}

@(private)
put16 :: proc(b: []u8, o: int, v: u16) {
	b[o], b[o + 1] = u8(v), u8(v >> 8)
}

@(private)
put32 :: proc(b: []u8, o: int, v: u32) {
	put16(b, o, u16(v))
	put16(b, o + 2, u16(v >> 16))
}
