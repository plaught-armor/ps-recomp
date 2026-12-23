#+build !wasi
// Icons from a game's own disc, for a game with no save icon and none from
// ps2iodb: a PS2 disc's loose .ICO file (Jak and Daxter's
// DRIVERS/SAVEGAME.ICO), or a PS1 save's title frame and icon frames, which
// a PS1 game keeps whole in a file on its disc to write to the card. Read
// once, by the cover thread, into the game's icon_dir; a disc with none
// leaves <id>DISC_MISS in covers/. Nothing leaves the machine, so no
// setting turns it off.
package play

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "ps:core/coldsort"
import "ps:core/disc"
import ui "ps:launcher"

// A game's record of no icon on its disc: <data>/covers/<id> then this.
DISC_MISS :: ".disc.miss"

// The largest .ico file read: a save icon is far smaller.
@(private = "file")
DISC_ICO_MAX :: 1 << 20

// The bytes of a PS1 disc's files read at a time when looking for a title
// frame, and the most read on one disc: more than a CD holds. Metal Gear
// Solid keeps its title frame 47 MB into MGS/VOX.DAT.
@(private = "file")
DISC_SCAN_CHUNK :: 256 << 10
@(private = "file")
DISC_SCAN_TOTAL :: 1 << 30

// The deepest directory the disc's files are looked for in, and the most
// files looked at.
@(private = "file")
DISC_DEPTH :: 3
@(private = "file")
DISC_FILES :: 4096

@(private = "file")
Disc_File :: struct {
	path: string,
	lba:  u32,
	size: u32,
}

// Keep the icon on the disc image at path for game id (a "ps1" or "ps2"
// system's) in its icon_dir. Missing when the disc has none; Failed when
// the image cannot be read or the icon kept.
disc_icon_get :: proc(data, path, id, system: string) -> Cover_Got {
	d, ok := disc.open(image_path(path))
	if !ok {
		return .Failed
	}
	defer disc.close(&d)
	files := disc_files(&d)
	switch system {
	case "ps2":
		return disc_ps2_icon(&d, files, data, id)
	case "ps1":
		return disc_ps1_icon(&d, files, data, id)
	}
	return .Missing
}

// The disc's files, in its directories' order, at most DISC_DEPTH deep and
// DISC_FILES many; temp memory.
@(private = "file")
disc_files :: proc(d: ^disc.Disc) -> []Disc_File {
	files := make([dynamic]Disc_File, 0, 64, context.temp_allocator)
	dirs := make([dynamic]string, 0, 16, context.temp_allocator)
	append(&dirs, "")
	for i := 0; i < len(dirs) && len(files) < DISC_FILES; i += 1 {
		entries, ok := disc.list(d, dirs[i], context.temp_allocator)
		if !ok {
			continue
		}
		depth := strings.count(dirs[i], "/") + (0 if dirs[i] == "" else 1)
		for e in entries {
			path := e.name if dirs[i] == "" else strings.concatenate({dirs[i], "/", e.name}, context.temp_allocator)
			if e.dir {
				if depth + 1 < DISC_DEPTH {
					append(&dirs, path)
				}
			} else if len(files) < DISC_FILES {
				append(&files, Disc_File{path, e.lba, e.size})
			}
		}
	}
	return files[:]
}

// A PS2 disc's first .ICO or .ICN that ps2_icon reads, one named for a
// save ("SAVE" or "LIST" in its name) before the rest; never SYS_NET.ICO,
// the network setup's icon many discs carry. Lit by ICON_LIGHT_OBJECT: the
// disc has no icon.sys.
@(private = "file")
disc_ps2_icon :: proc(d: ^disc.Disc, files: []Disc_File, data, id: string) -> Cover_Got {
	for named in ([?]bool{true, false}) {
		for f in files {
			base := strings.to_upper(filepath.base(f.path), context.temp_allocator)
			if f.size > DISC_ICO_MAX || base == "SYS_NET.ICO" || !(strings.has_suffix(base, ".ICO") || strings.has_suffix(base, ".ICN")) {
				continue
			}
			if (strings.contains(base, "SAVE") || strings.contains(base, "LIST")) != named {
				continue
			}
			ico, ok := disc.read_file(d, f.path, context.temp_allocator)
			if !ok {
				continue
			}
			if _, iok := ui.ps2_icon(ico, ui.ICON_LIGHT_OBJECT, context.temp_allocator); !iok {
				continue
			}
			if !icon_keep(data, id, ico, ui.ICON_LIGHT_OBJECT) {
				return .Failed
			}
			fmt.eprintfln("play: icon for %s from its disc's %s, %d vertices", id, f.path, ico_verts(ico))
			return .Got
		}
	}
	return .Missing
}

// The first PS1 title frame in the disc's files that ps1_title_icon reads,
// with icon frames after it: "SC", 1 to 3 icon frames, 1 to 15 blocks, a
// Shift-JIS title, and a palette of at least two colours. Each file is
// read DISC_SCAN_CHUNK at a time, the last bytes of a chunk kept for a
// frame that runs on into the next; a file with a sector that holds no
// data (an XA movie's) is read up to it; at most DISC_SCAN_TOTAL bytes in
// all.
@(private = "file")
disc_ps1_icon :: proc(d: ^disc.Disc, files: []Disc_File, data, id: string) -> Cover_Got {
	// Smallest first: the executable or a save's template before archives
	// whose bytes may look like a frame.
	coldsort.sort_by(files, proc(a, b: Disc_File) -> bool {return a.size < b.size})
	buf := make([]u8, DISC_SCAN_CHUNK + ui.PS1_TITLE_BYTES)
	defer delete(buf)
	total := 0
	for f in files {
		carry, at := 0, 0
		for at < int(f.size) && total < DISC_SCAN_TOTAL {
			want := min(DISC_SCAN_CHUNK, int(f.size) - at)
			n := disc.read_at(d, f.lba, i64(at), buf[carry:][:want])
			at, total = at + n, total + n
			valid := carry + n
			last := n < want || at >= int(f.size)
			// Starts looked at now: on the last chunk, every one a frame fits
			// after; else those a whole title fits after, the rest carried.
			limit := valid - 2 * ui.CARD_FRAME + 1 if last else valid - ui.PS1_TITLE_BYTES + 1
			for i in 0 ..< max(limit, 0) {
				b := buf[i:valid]
				size := ui.ps1_title_at(b)
				if size == 0 {
					continue
				}
				title := b[:size]
				if !icon_keep_ps1(data, id, title) {
					return .Failed
				}
				fmt.eprintfln("play: icon for %s from its disc's %s at %x", id, f.path, at - valid + i)
				return .Got
			}
			if last {
				break
			}
			carry = copy(buf, buf[max(limit, 0):valid])
		}
		if total >= DISC_SCAN_TOTAL {
			break
		}
	}
	return .Missing
}
