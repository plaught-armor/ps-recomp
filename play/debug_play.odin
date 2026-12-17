// Debug play: a PS2 run recorded as a debug session, or played back from
// one (ps2/host/record.odin). DEBUG_PLAY=1, the launcher's "Debug play"
// setting, records each run in <disc dir>/rec/<UTC time>/; DEBUG_DIR=<dir>
// records in <dir>; REPLAY=<dir>/input.rec plays <dir>'s session back.
//
// A session holds what the run started from besides the disc and the
// build: the settings it ran with (settings.tsv), the disc's disc.tsv and
// its memory cards as they were (cards/). A replay applies that
// settings.tsv alone, not the player's current ones, and plays on that
// cards/ with host writes off, so it can be replayed again.
//
// A recorded or replayed run keeps its code fixed, so that the same session
// runs the same code each time: it loads no code mid-run (MIDLOAD=0),
// captures no VU microcode (VU_CAPTURE=0) and, with LEARN unset, records
// no LEARN runs (each would change the learned blob the next launch
// compiles). The blobs it runs are named in input.rec by hash, and a replay
// says when its own differ.
package play

import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:time"
import "ps:core"

// The deepest directory a session's copy of the cards goes into, from
// cards/ itself: memcard<n>/<save>/<file> is 3.
@(private = "file")
DEBUG_CARDS_DEPTH :: 4

// The session directory a replay plays from ("" when none), with whether
// the run records one.
@(private = "file")
debug_play: struct {
	replay: string,
	record: string,
}

// The session directory REPLAY names, "" when it is unset; only for a PS2
// disc, whose host has the record (ps2/host/record.odin).
debug_replay_dir :: proc(ps2: bool) -> string {
	path := core.env("REPLAY")
	if !ps2 || path == "" {
		return ""
	}
	return filepath.dir(path)
}

// Start the run's debug session, if it has one: name its directory when
// DEBUG_PLAY=1 asks for one and fix the run's code (above). replay is
// debug_replay_dir's. False, after a message, on a failure.
debug_begin :: proc(dir, replay: string) -> bool {
	debug_play.replay = replay
	record := core.env("DEBUG_DIR")
	if replay == "" && record == "" && core.env("DEBUG_PLAY") == "1" {
		now := time.now()
		y, mo, d := time.date(now)
		h, mi, s := time.clock(now)
		stamp := fmt.tprintf("%04d%02d%02d-%02d%02d%02d", y, int(mo), d, h, mi, s)
		record, _ = filepath.join({dir, "rec", stamp})
		if !debug_set_env("DEBUG_DIR", record) {return false}
	}
	if replay != "" {record = ""}
	debug_play.record = record
	if replay == "" && record == "" {
		return true
	}
	if _, set := core.env_lookup("MIDLOAD"); !set && !debug_set_env("MIDLOAD", "0") {return false}
	if !capture_asked() && !debug_set_env("VU_CAPTURE", "0") {return false}
	// frames.log's lines carry the GPU's time too.
	if _, set := core.env_lookup("GPU_TS"); record != "" && !set && !debug_set_env("GPU_TS", "-1") {return false}
	return true
}

// Whether the run records or replays a debug session.
debug_on :: proc() -> bool {
	return debug_play.replay != "" || debug_play.record != ""
}

// The cards a replay plays on, the session's copy; cards itself otherwise.
// False, after a message, when the session has none.
debug_cards :: proc(cards: string) -> (string, bool) {
	if debug_play.replay == "" {
		return cards, true
	}
	path, _ := filepath.join({debug_play.replay, "cards"})
	if !os.is_dir(path) {
		fmt.eprintln("play: the session has no cards:", path)
		return "", false
	}
	return path, true
}

// Copy into a recorded session what its run starts from: cards (the run's
// card directory), the settings in effect and the disc's disc.tsv, and
// name its code (the blob files used, "" for one unused). False, after a
// message, on a failure.
debug_save_start :: proc(dir, cards: string, blobs: []string) -> bool {
	if debug_play.replay != "" || debug_play.record != "" {
		for path in blobs {
			if path == "" {continue}
			data, err := os.read_entire_file(path, context.temp_allocator)
			if err != nil {
				fmt.eprintln("play: cannot read", path, err)
				return false
			}
			append(&core.record_code, core.Record_Code{filepath.base(path), xxhash.XXH3_64_default(data)})
		}
	}
	rec := debug_play.record
	if rec == "" {
		return true
	}
	to, _ := filepath.join({rec, "cards"})
	if err := core.make_dir_all(to); err != nil && !(err == .Exist && os.is_dir(to)) {
		fmt.eprintln("play: cannot make", to, err)
		return false
	}
	if !debug_copy_tree(cards, to, DEBUG_CARDS_DEPTH) {
		return false
	}
	// The settings the run has, from wherever they came (the environment,
	// the disc's file, the global one), as the session's own; not the
	// setting that records it.
	saved: core.Settings
	value, from := core.settings_resolve({}, {})
	for k in core.Setting {
		if from[k] == .Default || k == .Debug_Play || k == .Covers {continue}
		saved.value[k] = value[k]
		saved.set += {k}
	}
	if !core.settings_save(core.disc_path(rec, .Settings, context.temp_allocator), saved) {
		return false
	}
	info := core.disc_path(dir, .Info, context.temp_allocator)
	if os.exists(info) && !debug_copy_file(info, core.disc_path(rec, .Info, context.temp_allocator)) {
		return false
	}
	return true
}

@(private = "file")
debug_set_env :: proc(name, value: string) -> bool {
	if err := os.set_env(core.env_name(name), value); err != nil {
		fmt.eprintln("play: cannot set", core.env_name(name), err)
		return false
	}
	return true
}

// Copy the files under from into to, down depth directories; a missing
// from copies nothing.
@(private = "file")
debug_copy_tree :: proc(from, to: string, depth: int) -> bool {
	if !os.is_dir(from) {
		return true
	}
	if depth <= 0 {
		fmt.eprintln("play: cards nested too deep to copy:", from)
		return false
	}
	list, err := os.read_directory_by_path(from, -1, context.temp_allocator)
	if err != nil {
		fmt.eprintln("play: cannot read", from, err)
		return false
	}
	for fi in list {
		dst, _ := filepath.join({to, fi.name}, context.temp_allocator)
		#partial switch fi.type {
		case .Directory:
			if err := core.make_dir_all(dst); err != nil && !(err == .Exist && os.is_dir(dst)) {
				fmt.eprintln("play: cannot make", dst, err)
				return false
			}
			if !debug_copy_tree(fi.fullpath, dst, depth - 1) {return false}
		case .Regular:
			if !debug_copy_file(fi.fullpath, dst) {return false}
		}
	}
	return true
}

@(private = "file")
debug_copy_file :: proc(from, to: string) -> bool {
	data, err := os.read_entire_file(from, context.temp_allocator)
	if err != nil {
		fmt.eprintln("play: cannot read", from, err)
		return false
	}
	if err := os.write_entire_file(to, data); err != nil {
		fmt.eprintln("play: cannot write", to, err)
		return false
	}
	return true
}
