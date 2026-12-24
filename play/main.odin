// play: run a game from its disc image.
//
// Usage: play
//        play <disc image>
//        play --compat <disc image | directory> [frames]
//        play --export <disc image> <directory>
//        play --ramdiff <dump directory> <frame> <[=]frame>...
//
// The disc image (a .cue sheet, or a single-track .bin or .iso) is all it
// needs. The first run of a disc compiles the executable SYSTEM.CNF names to
// a native blob for this host, in a child process (`play --convert <disc
// image> <out> <vu0> <vu1>`), and keeps it in the disc's directory under
// the user data directory (DATA) with the memory cards; later runs of the
// same build use it. A PS2 disc's VU capture files (VU_CAPTURE, on by
// default), once they hold microcode, go into the blob too, which is
// compiled again when they gain some. A run whose capture grows loads
// the new programs as it goes (midload.odin), converted in a child
// (`play --convert-vu`, the same arguments, then the run's pid). A dev build (no COMMIT)
// converts every time. When the conversion
// fails the game runs interpreted; a stored blob that will not load is
// converted again on the next run (on wasm, which converts nothing, the
// next run is interpreted).
//
// LEARN=1 records the code a game interprets in the disc's directory, a PS1
// game's in learn/psx.bin and a PS2 game's in learn/ps2.bin (core/learn.odin;
// a path records there instead). Without LEARN a PS1 game's code and a PS2
// game's IOP and EE code are recorded there all the same; LEARN=0 records
// nothing and runs no learned code. While that file has records of the PS1, or
// of the PS2's IOP, each run compacts it and runs native code for them:
// compiled in a child (`play --learned <psx | iop> <records> <out>`) when the
// stored learned blob is not for these records, this build and blob
// format (always, for a dev build), and loaded beside the native blob.
// Code that is not in RAM as it was recorded is interpreted, and learned.
// A PS1 game's run, and a PS2 game's EE in a native build, loads what it
// records as it goes (midload_learned.odin), compiled in a child (`play
// --learned-midload <psx | ee> <records> <out>`, then the run's pid).
//
// A game's mods (the disc directory's mods directory: psx/mods.odin for a
// PS1 game, ps2/mod.odin for a PS2 game's EE) run their functions as native
// code too, unless NATIVE=0 or MOD_NATIVE=0 (or a FLAT build, which runs
// them interpreted): compiled in a child
// (`play --mods <psx | ee> <mods directory> <out>`) when the
// stored mods blob is not for this mod set (core.mod_set_hash), this build
// and blob format (always, for a dev build).
//
// With no disc image it opens the launcher (launcher_window.odin), a window
// listing the library's discs to run.
//
// --compat runs each disc headless to a vblank count as a compatibility
// run and keeps a row per disc in compat.tsv under DATA (compat.odin).
//
// --export writes a new repository for the disc, to study and hand-tune the
// game in, into a directory that is missing or empty (export.odin).
//
// --ramdiff prints the main RAM bytes that changed between RAM dumps, to
// find what a PRESS condition should watch (ramdiff.odin).
package play

import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"
import "ps:core"
import "ps:core/disc"
import "ps:ps2"
import cpu "ps:ps2/cpu"
import "ps:psx"
import "ps:recomp/native"
import "ps:recomp/r5900"

// Android has no main here: main_android.odin's entries call run.
when ODIN_PLATFORM_SUBTARGET != .Android {
	main :: proc() {
		os.exit(run(os.args))
	}
}

// Run play with the command line args (args[0] the executable). The exit
// status: 0 when the game ends, 1 on a failure, 2 on a usage error.
run :: proc(args: []string) -> int {
	// Before any EE compile, here or in a child, which runs this too.
	r5900.trace_entries = ee_trace()
	r5900.fpu_exact = core.env("FPU_EXACT") == "1"
	cpu.fpu_exact = r5900.fpu_exact
	switch {
	case len(args) == 1:
		return launcher(args[0])
	case (len(args) == 6 || len(args) == 7) && args[1] == "--convert":
		if !child_tied() {return 1}
		return convert(args[2], args[3], args[4], args[5], args[6] if len(args) == 7 else "")
	case len(args) == 3 && args[1] == "--convert-store":
		return convert_store_mode(args[2])
	case len(args) == 7 && args[1] == "--convert-vu":
		if !midload_child(args[1], args[6]) {return 1}
		return convert(args[2], args[3], args[4], args[5], vu_only = true)
	case len(args) == 6 && args[1] == "--learned-midload" && (args[2] == "psx" || args[2] == "ee"):
		if !midload_child(args[1], args[5]) {return 1}
		return compile_learned(.Psx if args[2] == "psx" else .Ee, args[3], args[4])
	case (len(args) == 5 || len(args) == 6) && args[1] == "--learned" && (args[2] == "psx" || args[2] == "iop" || args[2] == "ee"):
		if !child_tied() {return 1}
		return compile_learned(.Psx if args[2] == "psx" else .Iop if args[2] == "iop" else .Ee, args[3], args[4], args[5] if len(args) == 6 else "")
	case len(args) == 5 && args[1] == "--mods" && (args[2] == "psx" || args[2] == "ee"):
		if !child_tied() {return 1}
		return compile_mods(args[2] == "ee", args[3], args[4])
	case (len(args) == 3 || len(args) == 4) && args[1] == "--compat":
		return compat_mode(args[2], args[3] if len(args) == 4 else "")
	case len(args) == 4 && args[1] == "--export":
		return export(args[2], args[3])
	case len(args) >= 5 && args[1] == "--ramdiff":
		return ramdiff(args[2], args[3:])
	case len(args) == 2 && !strings.has_prefix(args[1], "--"):
		if compat_child() {
			parent_watch()
		}
		// A document (document.odin) plays by the path it is read by.
		return play(image_path(args[1]))
	}
	fmt.eprintln("usage: play")
	fmt.eprintln("       play <disc image>")
	fmt.eprintln("       play --convert-store <disc image>")
	fmt.eprintln("       play --compat <disc image | directory> [frames]")
	fmt.eprintln("       play --export <disc image> <directory>")
	fmt.eprintln("       play --ramdiff <dump directory> <frame> <[=]frame>...")
	return 2
}

// The key of the blob the game runs, removed when the blob will not load so
// the next run converts again: a blob a crash or a bad disk truncated is
// not used twice.
@(private = "file")
native_key: string

// The disc directory whose known thread switches native_switched adds to.
@(private = "file")
switches_dir: string

// The known thread switches (core.known_switches): read once at boot, then
// added to by native_switched as the run finds rows.
@(private = "file")
switches_known: [dynamic]u32

// A wasm32 build's PS1 thread switch was fatal under native code, or a game
// task's switch held it
// (psx.Boot.native_switched): its native entries are kept, for the runs
// after to leave to the interpreter (core.known_switches).
// A row already known (switches_known) is passed over: a held run can
// repeat one thousands of times a run, and the file is not read again for it.
@(private = "file")
native_switched :: proc(entries: []u32) {
	// One row per crash: native code calling native code is not in entries,
	// so a deeper caller is found by a later crash, one level each.
	fresh := make([dynamic]u32, context.temp_allocator)
	outer: for e in entries {
		if e == 0 {continue}
		for k in switches_known {
			if k == e {continue outer}
		}
		for f in fresh {
			if f == e {continue outer}
		}
		append(&fresh, e)
	}
	if len(fresh) == 0 {return}
	append(&switches_known, ..fresh[:])
	if core.known_switches_add(switches_dir, fresh[:]) {
		fmt.eprintfln("play: known thread switch row %08x (%d known); this native code is left to the interpreter from the next run", fresh[:], len(switches_known))
	}
}

@(private = "file")
native_failed :: proc() {
	os.remove(native_key)
	when core.NATIVE_ARCH == core.NATIVE_ARCH_WASM32 {
		fmt.eprintln("play: the stored native code would not load; the game is interpreted")
	} else {
		fmt.eprintln("play: the stored native code would not load; it is converted again next run")
	}
}

// The same for the learned blob.
@(private = "file")
learned_key: string

@(private = "file")
learned_failed :: proc() {
	os.remove(learned_key)
	fmt.eprintln("play: the stored learned code would not load; it is compiled again next run")
	midlearn_uncover(.Psx)
}

// The same for a PS2 game's EE learned blob.
@(private = "file")
learned_ee_key: string

@(private = "file")
learned_ee_failed :: proc() {
	os.remove(learned_ee_key)
	fmt.eprintln("play: the stored learned EE code would not load; it is compiled again next run")
	midlearn_uncover(.Ee)
}

// The same for the mods blob.
@(private = "file")
mods_native_key: string

@(private = "file")
mods_native_failed :: proc() {
	os.remove(mods_native_key)
	fmt.eprintln("play: the stored native code of the mods would not load; it is compiled again next run")
}

// The same for a PS2 game's, with why it would not (ps2.load_mods): the key
// goes first, then one line.
@(private = "file")
mods_native_refused :: proc(why: string) {
	os.remove(mods_native_key)
	fmt.eprintfln("play: %s; the mods are interpreted, and compiled again next run", why)
}

// Where the learned code of cpu is kept: its blob, the blob's file and key,
// the file its LEARN records are in, and its name on the learned child's
// command line. A PS2 game's IOP and EE keep their records in one file.
@(private)
Learned_Files :: struct {
	kind:          core.Blob_Kind,
	blob, key:     core.Disc_File,
	records, name: string,
}

@(private)
learned_files :: proc(cpu: core.Learn_Cpu) -> Learned_Files {
	switch cpu {
	case .Psx: return {.Learned, .Learned, .Learned_Key, "psx.bin", "psx"}
	case .Iop: return {.Learned_Iop, .Learned_Iop, .Learned_Iop_Key, "ps2.bin", "iop"}
	case .Ee: return {.Learned_Ee, .Learned_Ee, .Learned_Ee_Key, "ps2.bin", "ee"}
	}
	unreachable()
}

// The key of a learned blob of cpu's records in recs, compiled leaving
// interp to the interpreter: each record by its code's hash, in recs' order
// (compacted, they are in one), then interp. False when recs has none of
// cpu's.
@(private)
learned_set :: proc(recs: []core.Learn_Record, cpu: core.Learn_Cpu, interp: []native.Blob_Interp) -> (string, bool) {
	Key :: struct #packed {
		flags:        core.Learn_Flags,
		entry, lo, n: u32,
		hash:         u64,
	}
	keys := make([dynamic]Key, context.temp_allocator)
	for r in recs {
		if r.cpu == cpu {append(&keys, Key{r.flags, r.entry, r.lo, u32(len(r.words)), r.hash})}
	}
	if len(keys) == 0 {
		return "", false
	}
	key := slice.clone_to_dynamic(([^]u8)(raw_data(keys))[:len(keys) * size_of(Key)], context.temp_allocator)
	append(&key, ..learned_interp_bytes(interp))
	set := fmt.tprintf("%016x", xxhash.XXH3_64_default(key[:]))
	return ee_key(set) if cpu == .Ee else set, true
}

// The rows of cpu's records in the disc directory dir's learn directory,
// as learned_blob left the file, in context.temp_allocator; nil when it
// does not read.
@(private)
learned_entries :: proc(dir: string, cpu: core.Learn_Cpu) -> []ps2.Learned_Row {
	data, err := os.read_entire_file(learn_records(dir, learned_files(cpu).records), context.temp_allocator)
	if err != nil {return nil}
	recs, _ := core.learn_read(data, context.temp_allocator)
	rows := make([dynamic]ps2.Learned_Row, context.temp_allocator)
	for r in recs {
		if r.cpu == cpu {append(&rows, ps2.learned_row(r))}
	}
	return rows[:]
}

// The learned blob for cpu's records in the disc directory dir's learn
// directory, after the file is compacted (core.learn_compact); compiled when
// the stored one is not for them. Its key names those records alone, so
// another processor's in the same file do not compile it again. Without
// compile a blob not stored is not compiled either; a compile still running
// after deadline (0: none) is stopped. "" when there are none, or no blob.
@(private)
learned_blob :: proc(dir: string, cpu: core.Learn_Cpu, compile: bool, deadline: time.Duration) -> string {
	l := learned_files(cpu)
	records := learn_records(dir, l.records)
	if !os.exists(records) {
		return ""
	}
	data, err := os.read_entire_file(records, context.temp_allocator)
	if err != nil {
		fmt.eprintln("play: cannot read", records, err)
		return ""
	}
	// A file of an earlier stream version compacts to nothing and is
	// emptied, so the runs after record anew rather than append behind
	// records no reader gets past.
	compact, n := core.learn_compact(data)
	defer delete(compact)
	if string(compact) != string(data) {
		if werr := core.write_file_atomic(records, compact); werr != nil {
			fmt.eprintln("play: cannot write", records, werr)
			return ""
		}
	}
	if n == 0 {
		return ""
	}
	recs, _ := core.learn_read(compact, context.temp_allocator)
	// A wasm32 build's PS1 runs leave out what interp holds, so the blob
	// is for it too: a convert with other patches or overlays, or a known
	// switch added, compiles again.
	interp, iok := learned_interp(dir, cpu)
	if !iok {return ""}
	set, any := learned_set(recs[:], cpu, interp)
	if !any {
		return ""
	}
	if !core.blob_cached(dir, core.COMMIT, l.kind, set) {
		if !compile {
			fmt.eprintln("play: no learned code (not compiled in the compat run)")
			return ""
		}
		if !learned_store(cpu, records, dir, set, deadline, interp) {
			return ""
		}
	}
	return core.disc_path(dir, l.blob)
}

// The native code of the mods in the disc directory dir's mods directory,
// for a PS1 game, or a PS2 game's EE when ee: compiled when the stored blob
// is not for this mod set
// (core.mod_set_hash). A mod whose mod.elf has no .symtab functions is
// interpreted, with a message. Without compile a blob not stored is not
// compiled either; a compile still running after deadline (0: none) is
// stopped. "" when there are no mod functions, or no blob. A mods directory
// that does not read is left to the boot, which reports why.
@(private)
// Whether a game's mods run native: unless NATIVE=0 or MOD_NATIVE=0, and
// under FLAT only a PS2 game's EE in a wasm32 build, whose FLAT runner
// takes wasm32 code as its steps (ps2/interp_flat.odin); FLAT runs no
// other native code.
mods_native_on :: proc(ee: bool) -> bool {
	if core.env("NATIVE") == "0" || core.env("MOD_NATIVE") == "0" {return false}
	return !core.FLAT || (ee && core.NATIVE_ARCH == core.NATIVE_ARCH_WASM32)
}

mods_blob :: proc(dir: string, ee, compile: bool, deadline: time.Duration) -> string {
	mods := core.disc_path(dir, .Mods, context.temp_allocator)
	set, err := mods_read(ee, mods)
	defer core.mod_set_delete(set)
	if err != "" || len(set.mods) == 0 {
		return ""
	}
	funcs := 0
	for img, k in set.images {
		if len(img.funcs) == 0 && compile {
			fmt.eprintfln("mod %s: its mod.elf has no .symtab functions; it runs interpreted", set.mods[k].id)
		}
		funcs += len(img.funcs)
	}
	if funcs == 0 {
		return ""
	}
	key := fmt.tprintf("%016x", core.mod_set_hash(set))
	if ee {key = ee_key(key)}
	if !core.blob_cached(dir, core.COMMIT, .Mods, key) {
		if !compile {
			fmt.eprintln("play: no native code for the mods (not compiled in the compat run)")
			return ""
		}
		if !mods_store(ee, mods, dir, key, deadline) {
			return ""
		}
	}
	return core.disc_path(dir, .Mods_Native)
}

// The path of the file name in the disc directory dir's learn directory,
// temp allocated.
@(private = "file")
learn_records :: proc(dir, name: string) -> string {
	path, _ := filepath.join({core.disc_path(dir, .Learn, context.temp_allocator), name}, context.temp_allocator)
	return path
}

// Whether the environment says how to capture the VUs: VU_CAPTURE,
// VU0_CAPTURE or VU1_CAPTURE set, even empty.
@(private = "file")
capture_asked :: proc() -> bool {
	for name in ([3]string{"VU_CAPTURE", "VU0_CAPTURE", "VU1_CAPTURE"}) {
		if _, set := core.env_lookup(name); set {return true}
	}
	return false
}

// The disc image's id and SYSTEM.CNF, and its PSX.EXE when it has no
// SYSTEM.CNF. False, after a message, when it is not a disc image or has no
// executable to run.
@(private)
identify :: proc(image: string) -> (id: string, cnf: disc.System_Cnf, exe: []u8, ok: bool) {
	d, opened := disc.open(image)
	if !opened {
		fmt.eprintln("play:", image, "is not a disc image")
		return
	}
	defer disc.close(&d)
	id, ok = disc.id(&d)
	has_cnf: bool
	cnf, has_cnf = disc.system_cnf(&d)
	// With no SYSTEM.CNF a PS1 disc boots PSX.EXE, which psx.run does not
	// look for.
	if ok && !has_cnf {
		exe, ok = disc.read_file(&d, "PSX.EXE")
	}
	if !ok {
		fmt.eprintln("play:", image, "has no executable to run")
	}
	return
}

// Run the game on the disc image.
@(private = "file")
play :: proc(image: string) -> int {
	id, cnf, exe, has_id := identify(image)
	if !has_id {
		return 1
	}
	if port != nil && !port_takes(port, image, cnf) {
		return PORT_REFUSED
	}
	dir, has_dir := core.disc_dir(id)
	if !has_dir {
		return 1
	}
	port_begin(dir)
	// The player's saved settings for this disc, then for every disc; not
	// for a COMPAT run, whose result comes from the environment alone.
	if core.env("COMPAT") != "1" && !core.settings_apply(dir) {
		return 1
	}
	// A PS2 game's VU microcode is recorded in its directory, where the next
	// conversion and an export's port are compiled from (docs/porting.md):
	// VU_CAPTURE=miss, the default, records only what no compiled program
	// runs (ps2/vu/capture.odin); VU_CAPTURE=1 records all of it, in the
	// interpreter; VU_CAPTURE=0 records nothing. Only from the environment:
	// settings.tsv goes into the export. VU0_CAPTURE or VU1_CAPTURE set
	// already names that VU's file, and with VU_CAPTURE unset it captures
	// that VU alone, in full, as without the player. A FLAT build, with no
	// compiled programs, records only when asked, as does a compat child,
	// whose result comes from the environment alone: what it recorded would
	// change the code its parent's next conversion runs. A wasm32 build is
	// FLAT but runs the stored blob's programs, so it records as a default
	// build does, unless NATIVE=0 runs none.
	capture := core.env("VU_CAPTURE")
	flat_none := core.FLAT && (core.NATIVE_ARCH != core.NATIVE_ARCH_WASM32 || core.env("NATIVE") == "0")
	if cnf.ps2 && !flat_none && !compat_child() && !capture_asked() {
		capture = "miss"
		if err := os.set_env(core.env_name("VU_CAPTURE"), capture); err != nil {
			fmt.eprintln("play: cannot set", core.env_name("VU_CAPTURE"), err)
			return 1
		}
	}
	if cnf.ps2 && (capture == "1" || capture == "miss") {
		for f, unit in ([2]core.Disc_File{.Vu0_Capture, .Vu1_Capture}) {
			name := fmt.tprintf("VU%d_CAPTURE", unit)
			if _, set := core.env_lookup(name); set {continue}
			if err := os.set_env(core.env_name(name), core.disc_path(dir, f, context.temp_allocator)); err != nil {
				fmt.eprintln("play: cannot set", core.env_name(name), err)
				return 1
			}
		}
	}
	// NATIVE=0 runs the game interpreted, as a native FLAT build always
	// does (core/flat.odin): it has neither recompiled nor learned code, and
	// LEARN records nothing. The exception is a wasm32 build, which runs a
	// stored blob under FLAT: a PS2 disc's, whose functions are steps of
	// the FLAT runner, or a PS1 disc's and its learned code, whose
	// functions it calls (psx/cpu/interp_flat.odin). The blob runs only
	// stored, as a wasm build cannot start the converter child. With the
	// PS1 blob it records LEARN as a default build does (below).
	native_off := core.FLAT || core.env("NATIVE") == "0"
	native := core.disc_path(dir, .Native)
	loading_begin()
	when core.NATIVE_ARCH == core.NATIVE_ARCH_WASM32 {
		if core.env("NATIVE") == "0" || !native_cached(dir, cnf.ps2) {native = ""}
	} else {
		if native_off || (!native_cached(dir, cnf.ps2) && !convert_store(image, dir, cnf.ps2, 0)) {
			native = ""
		}
	}
	native_key = core.disc_path(dir, .Native_Key)
	// Learned code runs on a PS1 game, and on a PS2 game's IOP and EE,
	// unless NATIVE=0 or LEARN=0; found before LEARN opens the records,
	// which compacting rewrites. A compat child's parent compiled it already
	// (compat_disc): one that failed there is not tried again here. A wasm32
	// build runs a PS1 game's, and a PS2 game's EE's, only with the stored
	// blob, from records another build made; a PS1 game's interp list the
	// compile leaves out as it does (learned_store). It runs none for a PS2
	// game's IOP, whose learned code keeps cycles less exactly than its
	// interpreter (learned_compile), which FLAT's results are held to.
	learn_cpu := core.Learn_Cpu.Iop if cnf.ps2 else .Psx
	learn_env := "0" if core.FLAT else core.env("LEARN")
	learned_on := !native_off && learn_env != "0"
	when core.NATIVE_ARCH == core.NATIVE_ARCH_WASM32 {
		learned_on = native != "" && core.env("LEARN") != "0"
		// It records a game's runs where it runs learned code: with no
		// blob every function is interpreted, and its records would be
		// the whole game's, not the code a default build interprets. Of a
		// PS2 game's it records the EE's only, for the same reason: the
		// IOP runs no learned code here.
		learn_env = core.env("LEARN") if learned_on else "0"
	}
	learned, learned_ee: string
	if learned_on {
		if core.NATIVE_ARCH != core.NATIVE_ARCH_WASM32 || !cnf.ps2 {
			learned = learned_blob(dir, learn_cpu, !compat_child(), 0)
		}
		if cnf.ps2 {learned_ee = learned_blob(dir, .Ee, !compat_child(), 0)}
	}
	// Game data (core/gamedata.odin), a PS2 game's: on the web always,
	// natively with PS_GAMEDATA=1; PS_GAMEDATA=0 turns it off.
	gd := core.env("GAMEDATA")
	gamedata := cnf.ps2 && (gd == "1" || gd == "" && core.NATIVE_ARCH == core.NATIVE_ARCH_WASM32)
	// A wasm32 build's FLAT runner opens no LEARN run at an entry the blob
	// was compiled from records of but has no function for (ps2
	// learned_refuse), and game data's refused rows name them.
	learned_ee_entries: []ps2.Learned_Row
	if learned_ee != "" && (core.NATIVE_ARCH == core.NATIVE_ARCH_WASM32 || gamedata) {learned_ee_entries = learned_entries(dir, .Ee)}
	learned_key = core.disc_path(dir, learned_files(learn_cpu).key)
	learned_ee_key = core.disc_path(dir, learned_files(.Ee).key)
	// A game's mods run native unless NATIVE=0 or MOD_NATIVE=0, which
	// interprets them (mods_native_on); a compat child's parent compiled
	// them (compat_disc).
	mods_native: string
	if mods_native_on(cnf.ps2) {
		mods_native = mods_blob(dir, cnf.ps2, !compat_child(), 0)
	}
	mods_native_key = core.disc_path(dir, .Mods_Native_Key)
	// The player gave up on the loading screen: back to the library.
	if loading_end() {core.exit(0)}
	// LEARN=1 records every processor's runs; unset, the code the
	// recompiler never saw: a PS1 game's (overlays, loaded at run time), a
	// PS2 game's IOP, whose modules no recompiled code covers, and its EE
	// (loaded at run time, or missed). A default that cannot open its
	// records runs without them.
	learning := false // the runs are recorded
	if learn_env == "1" || learn_env == "" {
		cpus := ~core.Learn_Cpus{} if learn_env == "1" else {.Iop, .Ee} if cnf.ps2 else {.Psx}
		when core.NATIVE_ARCH == core.NATIVE_ARCH_WASM32 {if cnf.ps2 && learn_env == "" {cpus = {.Ee}}}
		learn := core.disc_path(dir, .Learn)
		opened := false
		if err := core.make_dir_all(learn); err != nil && !(err == .Exist && os.is_dir(learn)) {
			fmt.eprintln("play: cannot make", learn, err)
		} else {
			opened = core.learn_open_path(learn_records(dir, learned_files(learn_cpu).records), cpus)
		}
		learning = opened
		if !opened && learn_env == "1" {
			return 1
		}
	}
	if gamedata {
		core.gamedata_init(core.disc_path(dir, .Gamedata, context.temp_allocator), learn_records(dir, learned_files(.Ee).records), id, cnf.serial)
	}
	// The picture a run ends on (a quit, a COMPAT run's last vblank), for
	// the launcher.
	core.thumb_path = core.disc_path(dir, .Thumb)
	// A compat child plays on the cards its parent emptied, unless
	// COMPAT_CARDS=keep (compat_disc).
	cards := core.disc_path(dir, .Compat_Cards if compat_child() && core.env("COMPAT_CARDS") != "keep" else .Cards)
	// CARD_TAG=t: the run plays on cards-t (compat-cards-t) instead, so a
	// warm test run (its converted and learned code kept) starts on cards
	// no earlier run saved to, as its cold run did.
	if tag := core.env("CARD_TAG"); tag != "" {
		cards = strings.concatenate({cards, "-", tag})
	}
	if err := core.make_dir_all(cards); err != nil && !(err == .Exist && os.is_dir(cards)) {
		fmt.eprintln("play: cannot make", cards, err)
		return 1
	}
	title := strings.clone_to_cstring(cnf.serial if cnf.serial != "" else id)
	core.back_ready()
	core.perf_init()
	when core.NATIVE_ARCH != core.NATIVE_ARCH_WASM32 {report_begin(image, "PS2" if cnf.ps2 else "PS1", cnf.serial)}
	if cnf.ps2 {
		b := ps2.Boot {
			disc              = image,
			title             = title,
			native            = native,
			native_failed     = native_failed,
			learned           = learned,
			learned_failed    = learned_failed,
			learned_ee        = learned_ee,
			learned_ee_failed = learned_ee_failed,
			learned_ee_entries = learned_ee_entries,
			cards             = cards,
			mods              = core.disc_path(dir, .Mods),
			disc_id           = id,
			mods_native        = mods_native,
			mods_native_failed = mods_native_refused,
		}
		// The VU programs it captures, and the EE code it records, are
		// loaded as they are made (midload_vu.odin, midload_learned.odin).
		vu := midload_init(image, native, capture)
		ee := learned_on && learning && midlearn_init(dir, learn_records(dir, learned_files(.Ee).records), .Ee, learned_ee != "")
		if harvest_on(id, true) || vu || ee {b.vblank = run_vblank}
		if vu || ee {b.quit = midload_quit}
		// ps2.boot returns only on a failure.
		ps2.boot(b)
		return 1
	}
	b := psx.Boot {
		disc           = image,
		exe            = exe,
		title          = title,
		native         = native,
		native_failed  = native_failed,
		learned        = learned,
		learned_failed = learned_failed,
		mods               = core.disc_path(dir, .Mods),
		disc_id            = id,
		mods_native        = mods_native,
		mods_native_failed = mods_native_failed,
	}
	if port != nil {
		b.title = strings.clone_to_cstring(port.name)
		b.setup, b.hooks = port.setup, port.hooks
	}
	when core.NATIVE_ARCH == core.NATIVE_ARCH_WASM32 {
		switches_dir = dir
		b.native_skip = slice.clone(core.known_switches(dir))
		append(&switches_known, ..b.native_skip)
		b.native_switched = native_switched
	}
	// The PS1 code it records is loaded as it is compiled
	// (midload_learned.odin).
	if learned_on && learning && midlearn_init(dir, learn_records(dir, learned_files(.Psx).records), .Psx, learned != "") {
		b.vblank = run_vblank
		b.quit = midload_quit
	}
	if harvest_on(id, false) {b.vblank = run_vblank}
	for &c, i in b.cards {
		c, _ = filepath.join({cards, fmt.tprintf("slot%d.mcd", i + 1)})
	}
	return 0 if psx.run(b) else 1
}

// Whether a run looks for its game's icon in RAM (harvest.odin), on every
// target: the web page shows no icons, but its runs find them all the same.
// The icon is kept under PS_SET, the id of its set's first disc, which the
// launcher gives the runs it starts; under id without it.
@(private = "file")
harvest_on :: proc(id: string, ps2: bool) -> bool {
	data := core.data_dir(context.temp_allocator) or_return
	set := core.env("SET")
	return harvest_init(data, id, set if set != "" else id, ps2)
}

// A run's vblank hook: midload's, then the icon harvest's.
@(private = "file")
run_vblank :: proc() {
	midload_vblank()
	harvest_vblank()
}
