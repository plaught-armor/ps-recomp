#+build !wasi
// The launcher's list: one row per game, built in one pass over the library
// (library_games) and drawn as it stands. A game's title comes from its
// image's file name, cut at the first tag, so "Final Fantasy VII (Disc 1).cue"
// and "Final Fantasy VII (Disc 2).cue" are one game of two discs; only data
// on disk is read.
package play

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "ps:core/coldsort"
import "core:strings"

// One list row: the title shown, its system (ps1 or ps2), the first disc's
// serial, the discs of the set as library indices in disc order, and the one
// chosen to start (disc 1 until the player picks another).
Game :: struct {
	title:  string,
	system: string,
	serial: string,
	discs:  []int,
	disc:   int,
}

// The title and disc number an image's file name gives: the name without
// its extension, cut at its first tag ("(" or "[") and trimmed, and the N of
// a "(Disc N" tag, 0 without one. "Final Fantasy VII (Disc 2).cue" gives
// "Final Fantasy VII", 2. The title is "" when the name starts with a tag.
disc_name :: proc(path: string) -> (title: string, disc: int) {
	stem := filepath.stem(filepath.base(path))
	cut := strings.index_any(stem, "([")
	title = strings.trim_space(stem[:cut] if cut >= 0 else stem)
	lower := strings.to_lower(stem, context.temp_allocator)
	if i := strings.index(lower, "(disc "); i >= 0 {
		digits := stem[i + len("(disc "):]
		for k in 0 ..< min(len(digits), 3) {
			c := digits[k]
			if c < '0' || c > '9' {
				break
			}
			disc = disc * 10 + int(c - '0')
		}
	}
	return
}

// The library's games, sorted by system (PS2's first, then PS1's, then any
// other's by name), then by title (case ignored), region and serial. Images of one disc id (a .cue and its .bin) are one disc, the
// .cue kept. Discs whose file names carry a "(Disc N)" tag and give the same
// title, system and region are one game, its discs in disc order. A title
// the player gave in disc.tsv (one other than the volume label) wins over
// the file name; with neither, the serial, then the id. Two games of one
// system and title get their region added, or their serial when that is the
// same too. Slices and added titles live in `allocator`; other strings are
// the discs' own, so the games last as long as the discs.
library_games :: proc(discs: []Library_Disc, allocator := context.allocator) -> []Game {
	// One image per disc id: the .cue of a .cue and .bin pair.
	keep := make([]bool, len(discs), context.temp_allocator)
	first := make(map[string]int, len(discs), context.temp_allocator)
	for d, i in discs {
		j, seen := first[d.id]
		if !seen {
			first[d.id] = i
			keep[i] = true
		} else if is_cue(d.info[.Path]) && !is_cue(discs[j].info[.Path]) {
			first[d.id] = i
			keep[i], keep[j] = true, false
		}
	}
	// One pass: each kept disc joins its set's game or starts its own.
	Member :: struct {
		game, disc, index: int,
	}
	games := make([dynamic]Game, 0, len(discs), context.temp_allocator)
	members := make([dynamic]Member, 0, len(discs), context.temp_allocator)
	sets := make(map[string]int, len(discs), context.temp_allocator)
	for d, i in discs {
		if !keep[i] {
			continue
		}
		title, n := disc_name(d.info[.Path])
		if d.info[.Title] != "" && d.info[.Title] != d.info[.Label] {
			title = d.info[.Title]
		}
		if title == "" {
			title = d.info[.Serial] if d.info[.Serial] != "" else d.id
		}
		g := len(games)
		if n > 0 {
			key := fmt.tprintf("%s\x00%s\x00%s", d.info[.System], strings.to_lower(title, context.temp_allocator), serial_region(d.info[.Serial]))
			if at, found := sets[key]; found {
				g = at
			} else {
				sets[key] = g
			}
		}
		if g == len(games) {
			append(&games, Game{title = title, system = d.info[.System]})
		}
		append(&members, Member{g, n, i})
	}
	// Each game's discs in disc order; its serial the first disc's.
	coldsort.sort_by(members[:], proc(a, b: Member) -> bool {
		return a.game < b.game || (a.game == b.game && a.disc < b.disc)
	})
	at := 0
	for &g, gi in games {
		end := at
		for end < len(members) && members[end].game == gi {
			end += 1
		}
		list := make([]int, end - at, allocator)
		for m, k in members[at:end] {
			list[k] = m.index
		}
		g.discs = list
		g.serial = discs[list[0]].info[.Serial]
		at = end
	}
	coldsort.sort_by(games[:], game_less)
	// A release whose title is another game's title of its system with a
	// subtitle ("Breath of Fire IV - Utsurowazaru Mono", the Japanese
	// release of "Breath of Fire IV") is a regional name: it shows its
	// region too.
	regional := make([]bool, len(games), context.temp_allocator)
	for g, i in games {
		cut := strings.index(g.title, " - ")
		if cut <= 0 {
			continue
		}
		for o in games {
			if o.system == g.system && strings.equal_fold(o.title, g.title[:cut]) {
				regional[i] = true
				break
			}
		}
	}
	// Same title and system: add the region, or the serial.
	for i := 0; i < len(games); {
		end := i + 1
		for end < len(games) && same_row(games[i], games[end]) {
			end += 1
		}
		run := games[i:end]
		for &g, k in run {
			if len(run) == 1 && !regional[i] {
				break
			}
			tag := serial_region(g.serial) // export.odin
			for o, ok in run {
				if tag == "" || (ok != k && serial_region(o.serial) == tag) {
					tag = g.serial if g.serial != "" else discs[g.discs[0]].id
					break
				}
			}
			g.title = fmt.aprintf("%s (%s)", g.title, tag, allocator = allocator)
		}
		i = end
	}
	return slice.clone(games[:], allocator)
}

@(private = "file")
is_cue :: proc(path: string) -> bool {
	return strings.equal_fold(filepath.ext(path), ".cue")
}

// Titles compared with ASCII case ignored: <0, 0 or >0.
@(private = "file")
fold_compare :: proc(a, b: string) -> int {
	for i in 0 ..< min(len(a), len(b)) {
		x, y := a[i], b[i]
		x += 'a' - 'A' if x >= 'A' && x <= 'Z' else 0
		y += 'a' - 'A' if y >= 'A' && y <= 'Z' else 0
		if x != y {
			return int(x) - int(y)
		}
	}
	return len(a) - len(b)
}

// Where a system's games come in the library: PS2's first, then PS1's,
// then any other's.
@(private = "file")
system_rank :: proc(system: string) -> int {
	switch system {
	case "ps2":
		return 0
	case "ps1":
		return 1
	}
	return 2
}

@(private = "file")
same_row :: proc(a, b: Game) -> bool {
	return a.system == b.system && fold_compare(a.title, b.title) == 0
}

@(private = "file")
game_less :: proc(a, b: Game) -> bool {
	if ra, rb := system_rank(a.system), system_rank(b.system); ra != rb {
		return ra < rb
	}
	if a.system != b.system {
		return a.system < b.system
	}
	if c := fold_compare(a.title, b.title); c != 0 {
		return c < 0
	}
	if ra, rb := serial_region(a.serial), serial_region(b.serial); ra != rb {
		return ra < rb
	}
	return a.serial < b.serial
}
