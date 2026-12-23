// play test: play runs small synthetic PS1 discs (a PS-X EXE that loops on
// one branch), and in compat mode PS2 ones (an ELF), headless to FRAMES,
// under a DATA setting in the OS temp directory. The test runs itself as
// play, the converter child included.
// - native, psx_exe: a disc with SYSTEM.CNF, and one with only PSX.EXE,
//   convert; the blob and its key land in the disc's directory, the
//   temporary file a crash left there is overwritten and gone, the memory
//   cards directory is made, and the game runs to FRAMES with status 0. A
//   second run uses the stored blob with no conversion; a third, with
//   CARD_TAG=t, makes and plays on cards-t;
// - bad_blob: a stored blob with a whole header but cut short will not
//   load; play says so, removes its key and exits with status 1;
// - interpreted: a converter that cannot write its output (a directory in
//   the way) fails; play says it has no native code, stores nothing, and
//   runs the game to FRAMES interpreted;
// - compat: play --compat on a directory of discs, PS1 and PS2 (one of each
//   that loops, one that makes a BIOS call or an EE syscall the HLE lacks,
//   one that starts on an invalid instruction), and a file that is not a disc
//   gives one compat.tsv row per disc (stalled with no picture, stalled with
//   the call stubbed, fatal) and skips the file, keeping the row of a
//   compat.tsv from before the shown column; a PS1 disc that turns the
//   display on and counts in RAM, and a PS2 one that draws, turns it on and
//   counts, are ok (lit counted on PS2 rows only, 0 on none that is ok); a
//   PS1 one that turns it on and loops is stalled with main RAM unchanged;
//   PS2 ones that turn it on and count with nothing drawn, or sleep their
//   only thread, are stalled with nothing drawn (the idle_share of every PS2
//   row past 0.95 only for the one that sleeps). Each disc whose display
//   was on, and no fatal one, leaves a thumb.ppm (lit for the PS2 one that
//   draws). The looping PS1 disc run
//   again to FRAMES is stalled, in place, and leaves vblank 1 in
//   compat.progress. Its child replaced by a fake one (PLAY_TEST_CHILD,
//   fake_child) under a 1 s COMPAT_WAIT: one whose count stops is a hang, as
//   is one that writes none within the 5 s boot window; one that starts
//   after 2 s and keeps counting for 4.8 s is not. Three PS1 discs load a
//   second executable no native code covers: LoadExec of it, over the boot
//   executable, checks its argc, stack and BSS; LoadExec of a missing file
//   runs the boot executable again; Load and Exec of it return to the boot
//   executable with its registers. The second executable's entry is in the
//   row's entries. Three PS2 discs switch programs: LoadExecPS2 of an ELF
//   over the boot text, which runs interpreted and checks its argc and the
//   memory and scratchpad cleared; LoadExecPS2 of a missing file, fatal; and
//   a program that changes a word of its recompiled text and ExecPS2s into
//   itself, which turns the function table off.
// - compat_folders: play --compat on a library of one folder per game: a
//   .cue and its .bin once, each disc of a multi-disc set with an .m3u once, a
//   .bin of the same name as another folder's track, a disc three folders
//   down once though a copy lies beside it, and nothing from a dot folder.
// - compat_learned: play --compat on a PS1 disc with LEARN records (one of
//   them twice) compiles its learned code before the child starts: a fake
//   child finds the blob and key stored. Then, the blob removed, the real
//   child's compat.log has no compile but loads the blob the parent
//   compiled, and neither rewrites the records the first run compacted. A
//   compile that fails in the parent (a directory in the way of its output)
//   is not tried again in the child, which runs without learned code. A
//   compile that hangs (a fake one) is stopped after its window, 5 s under
//   a 1 s COMPAT_WAIT, and the child runs without learned code.
// - compat_cards: play --compat on a PS1 disc whose cards hold a card of the
//   wrong size, and whose compat-cards hold a stale file, runs on blank
//   cards by default: the row says fresh, the child finds no card in
//   compat-cards, the stale file is gone and the disc's card is untouched.
//   COMPAT_CARDS=keep runs on the disc's cards (kept, the bad card read);
//   any other value is an error with no run.
// - quit: a PS2 disc that draws and a PS1 one that fills VRAM run in a
//   window (SDL's dummy video driver, software drawing) until a picture is
//   written (SHOT, DUMP), then get SIGTERM, which SDL turns into the quit
//   event a closed window sends: play exits with status 0 and the thumb.ppm
//   it writes is the last picture shrunk, the one last shown (test_quit;
//   not on Windows, which has no SIGTERM).
// - orphan: play --compat whose parent is stopped (SIGTERM, then SIGKILL;
//   on Windows terminated) while its child, a fake one that watches its
//   parent as a compat child does, runs: the child ends within
//   ORPHAN_WITHIN (test_orphan).
// - library: play.library_add, library_load and library_remove
//   (test_library).
// - documents: discs by URI through a documents.tsv written as Android's
//   activity writes it (test_documents).
// - export: play --export of a PS1 disc with saved settings, a PRESS script,
//   a thumb.ppm and a compat.tsv row, and of a PS2 disc with none, under a
//   DATA of their own (test_export).
// - press: PRESS scripts as input_poll plays them (test_press): one of
//   buttons only holds them for exactly their frames with both sticks
//   centred; a held LRight is full deflection right on the left stick for
//   exactly its frames and centred outside them; LUp&LRight, and LUp and
//   RDown in entries that overlap, push both axes at once; a name that is
//   neither a button nor a direction is a bad entry.
// - launcher: the launcher's steps, settings, picture, dropped files and
//   runs (test_launcher), a value cut to its width on a rune boundary
//   (test_launcher_fit), and play.log's plain lines (test_log_strip). The
//   block grid's moves, disc switch, hit test, PS1 icon frames, badge and
//   wrapped titles (test_launcher_grid); save icons decoded from a PS1 card
//   and PS2 icons the test builds, broken ones passed over, and never a
//   save state's thumbnail (test_save_icon). Cover art (test_covers): names
//   and URLs, a fake fetcher's kept covers, symlinks, misses and failures,
//   the setting off, and a save icon before the cover.
// - vu_captures: a PS2 disc's VU capture files name the native blob's key
//   (play.native_captures): none, or one with no entry, keeps the key of a
//   blob without captures; a capture with an entry needs a new blob, which
//   records repeated, or a last record cut short, keep, and a new entry or a
//   bad record in the middle (that file counts as none) do not. A run with a
//   VU1 capture converts with it, runs its microprogram natively, and the
//   next run uses the stored blob (test_vu_captures). VU_CAPTURE=0, or a
//   compat child with it unset, opens no capture file; unset, a miss
//   capture opens it, and a run that adds nothing appends nothing.
// It is all removed at the end whether the test passes or fails. Build it
// with -define:COMMIT=test: a dev build never uses a stored blob.
package main

import "core:encoding/endian"
import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import "ps:core"
import "ps:core/disc"
import "ps:play"
import "ps:ps2/kernel"
import "ps:tests/capture"
import "ps:tests/discimg"

@(private = "file")
FRAMES :: 5

failed: int

check :: proc(name: string, ok: bool, what: string, loc := #caller_location) {
	if !ok {
		fmt.eprintfln("FAIL play %s: %s (line %d)", name, what, loc.line)
		failed += 1
	}
}

tmp: string

// Set, a disc run (play <image>) is fake_child in that mode instead.
@(private = "file")
PLAY_TEST_CHILD :: "PS_PLAY_TEST_CHILD"

// A compat child that writes vblank counts to COMPAT_PROGRESS as a game
// would, then ends with no compat line. "stuck": vblank 1, then nothing for
// 60 s; "boot": nothing for 60 s; "slow": vblanks 1 to 12, 0.4 s apart,
// after 2 s; "learned": none, its last line whether the disc's learned blob
// and key were stored before it started; "hang": as "learned", and a learned
// compile (play --learned) is fake_compile; "orphan": watches its parent as
// a compat child does (play.parent_watch), writes its pid to ORPHAN_PID in
// the disc directory and vblank 1, then sleeps 60 s.
@(private = "file")
fake_child :: proc(mode: string) -> ! {
	f, err := os.open(core.env("COMPAT_PROGRESS"), {.Write})
	if err != nil {
		fmt.eprintln("fake child: no COMPAT_PROGRESS:", err)
		os.exit(1)
	}
	put :: proc(f: ^os.File, n: u64) {
		b: [8]u8
		endian.unchecked_put_u64le(b[:], n)
		_, _ = os.write_at(f, b[:], 0)
	}
	switch mode {
	case "stuck":
		put(f, 1)
		time.sleep(60 * time.Second)
	case "boot":
		time.sleep(60 * time.Second)
	case "slow":
		time.sleep(2 * time.Second)
		for n in u64(1) ..= 12 {
			put(f, n)
			time.sleep(400 * time.Millisecond)
		}
		fmt.eprintln("fake child: done")
	case "orphan":
		play.parent_watch()
		pid_path, _ := filepath.join({filepath.dir(core.env("COMPAT_PROGRESS")), ORPHAN_PID}, context.temp_allocator)
		_ = os.write_entire_file(pid_path, fmt.tprint(os.get_pid()))
		put(f, 1)
		time.sleep(60 * time.Second)
	case "learned", "hang":
		dir := filepath.dir(core.env("COMPAT_PROGRESS"))
		blob, _ := os.read_entire_file(core.disc_path(dir, .Learned, context.temp_allocator), context.temp_allocator)
		stored := core.blob_valid(blob) && os.exists(core.disc_path(dir, .Learned_Key, context.temp_allocator))
		fmt.eprintln("fake child: learned blob", "stored" if stored else "missing")
	}
	os.exit(0)
}

// A learned compile that hangs: it writes its pid to HANG_PID in the
// directory of its output, then sleeps 60 s and writes nothing.
@(private = "file")
fake_compile :: proc(out: string) -> ! {
	pid_path, _ := filepath.join({filepath.dir(out), HANG_PID}, context.temp_allocator)
	_ = os.write_entire_file(pid_path, fmt.tprint(os.get_pid()))
	time.sleep(60 * time.Second)
	os.exit(0)
}

// fake_compile's pid file, in the disc directory.
@(private = "file")
HANG_PID :: "hang.pid"

main :: proc() {
	if mode := os.get_env(PLAY_TEST_CHILD, context.temp_allocator); mode != "" && len(os.args) == 2 {
		fake_child(mode)
	}
	if os.get_env(PLAY_TEST_CHILD, context.temp_allocator) == "hang" && len(os.args) == 5 && os.args[1] == "--learned" {
		fake_compile(os.args[4])
	}
	if len(os.args) > 1 {
		os.exit(play.run(os.args))
	}
	if core.COMMIT != "test" {
		fmt.eprintln("FAIL play: build with -define:COMMIT=test")
		os.exit(1)
	}
	// No network: covers come from the test's own files.
	play.cover_fetch = fake_fetch
	err: os.Error
	tmp, err = os.make_directory_temp("", "ps_play_test_*", context.allocator)
	if err != nil {
		fmt.eprintln("FAIL play: no temp directory:", err)
		os.exit(1)
	}
	data, _ := filepath.join({tmp, "data"}, context.allocator)
	play.cover_base = strings.concatenate({"file://", tmp, "/covers_repo"})
	play.cover_dat_base = strings.concatenate({"file://", tmp, "/covers_dat"})
	play.cover_list_base = strings.concatenate({"file://", tmp, "/covers_list"})
	play.icon_db_base = strings.concatenate({"file://", tmp, "/iodb"})
	play.icon_db_list = strings.concatenate({"file://", tmp, "/iodb_tree.json"})
	os.set_env(core.env_name("DATA"), data)
	os.set_env(core.env_name("HEADLESS"), "1")
	os.set_env(core.env_name("FRAMES"), fmt.tprint(FRAMES))
	os.set_env(core.env_name("SW"), "1") // no Vulkan device needed
	os.set_env(core.env_name("GPU"), "sw")
	test_native("native", cnf_disc())
	test_bad_blob(test_native("psx_exe", exe_disc()))
	test_interpreted()
	test_settings()
	test_compat()
	test_compat_folders()
	test_compat_learned()
	test_compat_cards()
	test_quit()
	// Without threads (core.THREADS) a compat child cannot watch its parent.
	if core.THREADS {test_orphan()}
	test_line_row()
	test_library()
	test_documents()
	test_export()
	test_vu_captures()
	test_midload()
	test_midload_status()
	test_midload_child()
	test_midlearn()
	test_press()
	test_press_watch()
	test_ramdiff()
	test_log_strip()
	test_icon_db()
	test_covers()
	test_launcher_fit()
	test_launcher_games()
	test_launcher()
	test_save_icon()
	test_launcher_grid()
	if os.remove_all(tmp) != nil {
		check("", false, fmt.tprintf("cannot remove %s", tmp))
	}
	if failed != 0 {
		os.exit(1)
	}
	fmt.println("ok play")
}

// A PS-X EXE: header, then at 0x80010000 `b .` and its delay slot, or
// the code given.
@(private = "file")
exe :: proc(code: ..u32) -> []u8 {
	return exe_at({code = code})
}

// A PS-X EXE's layout: the header fields, the code at pc and a string at
// text + EXE_DATA.
@(private = "file")
Exe :: struct {
	pc, text, size: u32,
	bss:            [2]u32, // address, size
	code:           []u32,
	data:           string,
}

@(private = "file")
EXE_DATA :: 0x400

@(private = "file")
exe_at :: proc(x: Exe) -> []u8 {
	x := x
	if x.text == 0 {
		x.text, x.pc, x.size = 0x80010000, 0x80010000, 0x800
	}
	e := make([]u8, 0x800 + x.size, context.temp_allocator)
	copy(e, "PS-X EXE")
	endian.put_u32(e[0x10:], .Little, x.pc)
	endian.put_u32(e[0x18:], .Little, x.text)
	endian.put_u32(e[0x1c:], .Little, x.size)
	endian.put_u32(e[0x28:], .Little, x.bss[0])
	endian.put_u32(e[0x2c:], .Little, x.bss[1])
	endian.put_u32(e[0x30:], .Little, 0x801ffff0) // sp
	at := int(0x800 + x.pc - x.text)
	endian.put_u32(e[at:], .Little, 0x1000ffff)
	for w, k in x.code {
		endian.put_u32(e[at + 4 * k:], .Little, w)
	}
	if x.data != "" {
		copy(e[0x800 + EXE_DATA:], x.data)
	}
	return e
}

// lui t0, 0x1f80; lui t1, 0x0300; sw t1, 0x1814(t0): GP1(03000000), the
// display on; then lui t2, 0x8002; 1: lw t3, 0(t2); nop; addiu t3, 1;
// sw t3, 0(t2); b 1b; nop: the word at 0x80020000 counts up.
@(private = "file")
PS1_SHOW := [?]u32{0x3c081f80, 0x3c090300, 0xad091814, 0x3c0a8002, 0x8d4b0000, 0, 0x256b0001, 0xad4b0000, 0x1000fffb, 0}
// The display on as PS1_SHOW turns it on, then b .; nop.
@(private = "file")
PS1_STILL := [?]u32{0x3c081f80, 0x3c090300, 0xad091814, 0x1000ffff, 0}

// A disc with SYSTEM.CNF naming DATA/PSX.EXE; extra goes in SYSTEM.CNF.
@(private = "file")
cnf_disc :: proc(extra := "", code: ..u32) -> []u8 {
	cnf := strings.concatenate({"BOOT = cdrom:\\DATA\\PSX.EXE;1\n", extra}, context.temp_allocator)
	return discimg.make_iso(cnf, sub_name = "PSX.EXE;1", sub = string(exe(..code)))
}

// A disc whose boot executable is boot and, with code, DATA/SECOND.EXE second.
@(private = "file")
exec_disc :: proc(boot: Exe, second: Exe = {}) -> []u8 {
	sub2 := len(second.code) > 0 ? string(exe_at(second)) : ""
	cnf :: "BOOT = cdrom:\\DATA\\PSX.EXE;1\n"
	return discimg.make_iso(cnf, sub_name = "PSX.EXE;1", sub = string(exe_at(boot)), sub2_name = sub2 != "" ? "SECOND.EXE;1" : "", sub2 = sub2)
}

@(private = "file")
SECOND :: "cdrom:\\DATA\\SECOND.EXE;1"
@(private = "file")
BOOT_DATA :: 0x80010000 + EXE_DATA

// LoadExec(SECOND, 0x801ff000, 0x100) after a pattern in the words at 0x704
// and 0x708 past the text. SECOND loads over the boot text and starts at
// 0x80010100, which no native code covers; its BSS of 0x106 bytes at 0x600
// clears whole words, 0x108 bytes. It checks argc, the stack and the BSS's
// last word cleared and the next one not, then loops; any check failing runs
// a reserved instruction.
@(private = "file")
loadexec_disc :: proc() -> []u8 {
	pat := la(T0, 0x80010704)
	path := la(A0, BOOT_DATA)
	stack := la(A1, 0x801ff000)
	fill := la(S0, 0x5a5a5a5a)
	boot := [?]u32 {
		pat[0], pat[1], fill[0], fill[1], sw(S0, 0, T0), sw(S0, 4, T0),
		path[0], path[1], stack[0], stack[1], li(A2, 0x100),
		li(T1, 0x51), JAL_A0, NOP,
		LOOP, NOP,
	}
	sp := la(T0, 0x801ff100)
	second := [?]u32 {
		li(T0, 1), bne(A0, T0, 17), NOP, // 0
		sp[0], sp[1], bne(SP, T0, 13), NOP, // 3
		pat[0], pat[1], lw(T1, 0, T0), NOP, bne(T1, 0, 7), NOP, // 7
		lw(T1, 4, T0), NOP, beq(T1, 0, 3), NOP, // 13
		LOOP, NOP, // 17
		RESERVED, // 19
	}
	return exec_disc(
		{code = boot[:], data = SECOND},
		{pc = 0x80010100, text = 0x80010000, size = 0x600, bss = {0x80010600, 0x106}, code = second[:]},
	)
}

// The word at 0x80100000 0: it is set to 1 and LoadExec of a missing file
// runs the boot executable again, which finds it 1 and loops. The word is
// outside the boot executable's text and BSS, which the run again copies and
// clears.
@(private = "file")
loadexec_missing_disc :: proc() -> []u8 {
	path := la(A0, BOOT_DATA)
	boot := [?]u32 {
		lui(T0, 0x8010), lw(T1, 0, T0), NOP, bne(T1, 0, 10), NOP, // 0
		li(S0, 1), sw(S0, 0, T0), path[0], path[1], li(A1, 0), li(A2, 0), // 5
		li(T1, 0x51), JAL_A0, NOP, // 11
		LOOP, NOP, // 14
	}
	return exec_disc({code = boot[:], data = "cdrom:\\DATA\\NONE.EXE"})
}

// Load(SECOND, hdr) and Exec(hdr, 1, 0) each return 1, and s0, sp and gp are
// what they were before; SECOND, at 0x80020000 clear of the boot text, checks
// argc and returns 7. Any check failing runs a reserved instruction.
@(private = "file")
load_exec_disc :: proc() -> []u8 {
	s0 := la(S0, 0x12345678)
	path := la(A0, BOOT_DATA)
	hdr := la(A1, BOOT_DATA + 0x100)
	hdr0 := la(A0, BOOT_DATA + 0x100)
	t0 := la(T0, 0x12345678)
	boot := [?]u32 {
		s0[0], s0[1], move(S1, SP), move(S2, GP), // 0
		path[0], path[1], hdr[0], hdr[1], li(T1, 0x42), JAL_A0, NOP, // 4
		li(T0, 1), bne(V0, T0, 21), NOP, // 11
		hdr0[0], hdr0[1], li(A1, 1), li(A2, 0), li(T1, 0x43), JAL_A0, NOP, // 14
		li(T0, 1), bne(V0, T0, 11), NOP, // 21
		t0[0], t0[1], bne(S0, T0, 7), NOP, bne(SP, S1, 5), NOP, bne(GP, S2, 3), NOP, // 24
		LOOP, NOP, // 32
		RESERVED, // 34
	}
	second := [?]u32{li(T0, 1), bne(A0, T0, 3), NOP, JR_RA, li(V0, 7), RESERVED}
	return exec_disc({code = boot[:], data = SECOND}, {pc = 0x80020000, text = 0x80020000, size = 0x100, code = second[:]})
}

// A PS2 ELF: code at text (32 words at most, `b .` and its delay slot when
// none), the recompiler's .text section, and data at text + ELF_DATA, all in
// one segment; it starts at entry, or text when that is 0.
@(private = "file")
Elf :: struct {
	text:  u32,
	entry: u32,
	code:  []u32,
	data:  string,
}
@(private = "file")
ELF_DATA :: 0x80

@(private = "file")
elf :: proc(code: ..u32) -> []u8 {
	return elf_at({text = 0x00100000, code = code})
}

@(private = "file")
elf_at :: proc(x: Elf) -> []u8 {
	CODE :: 0x100 // file offset of the code
	SEGMENT_SIZE :: 0x100
	SHSTRTAB :: "\x00.text\x00.shstrtab\x00"
	SH :: CODE + SEGMENT_SIZE // file offset of the section headers
	assert(len(x.code) * 4 <= ELF_DATA && len(x.data) <= SEGMENT_SIZE - ELF_DATA)
	e := make([]u8, SH + 3 * 40, context.temp_allocator)
	copy(e, "\x7fELF\x01\x01\x01")
	endian.put_u16(e[16:], .Little, 2) // executable
	endian.put_u16(e[18:], .Little, 8) // MIPS
	endian.put_u32(e[20:], .Little, 1)
	endian.put_u32(e[24:], .Little, x.entry != 0 ? x.entry : x.text)
	endian.put_u32(e[28:], .Little, 52) // program headers
	endian.put_u32(e[32:], .Little, SH)
	endian.put_u16(e[40:], .Little, 52)
	endian.put_u16(e[42:], .Little, 32)
	endian.put_u16(e[44:], .Little, 1)
	endian.put_u16(e[46:], .Little, 40)
	endian.put_u16(e[48:], .Little, 3)
	endian.put_u16(e[50:], .Little, 2) // .shstrtab
	ph := e[52:]
	endian.put_u32(ph[0:], .Little, 1) // PT_LOAD
	endian.put_u32(ph[4:], .Little, CODE)
	endian.put_u32(ph[8:], .Little, x.text)
	endian.put_u32(ph[12:], .Little, x.text)
	endian.put_u32(ph[16:], .Little, SEGMENT_SIZE)
	endian.put_u32(ph[20:], .Little, SEGMENT_SIZE)
	endian.put_u32(ph[24:], .Little, 5) // read, execute
	endian.put_u32(ph[28:], .Little, 16)
	copy(e[0x80:], SHSTRTAB)
	text := e[SH + 40:]
	endian.put_u32(text[0:], .Little, 1) // ".text"
	endian.put_u32(text[4:], .Little, 1) // PROGBITS
	endian.put_u32(text[8:], .Little, 6) // alloc, execute
	endian.put_u32(text[12:], .Little, x.text)
	endian.put_u32(text[16:], .Little, CODE)
	endian.put_u32(text[20:], .Little, ELF_DATA)
	endian.put_u32(text[32:], .Little, 4)
	strtab := e[SH + 80:]
	endian.put_u32(strtab[0:], .Little, 7) // ".shstrtab"
	endian.put_u32(strtab[4:], .Little, 3) // STRTAB
	endian.put_u32(strtab[16:], .Little, 0x80)
	endian.put_u32(strtab[20:], .Little, len(SHSTRTAB))
	endian.put_u32(e[CODE:], .Little, LOOP)
	for w, k in x.code {
		endian.put_u32(e[CODE + 4 * k:], .Little, w)
	}
	copy(e[CODE + ELF_DATA:], x.data)
	return e
}

@(private = "file")
PS2_CNF :: "BOOT2 = cdrom0:\\DATA\\SLUS_123.45;1\r\nVER = 1.00\r\nVMODE = NTSC\r\n"

// lui t0, 0x1200; li t1, 1; sd t1, 0(t0): PMODE 1, read circuit 1 on (its
// DISPLAY 0 is 1x1 at frame buffer 0); then the word at 0x00300000 counts up
// as PS1_COUNT's.
@(private = "file")
PS2_DARK := [?]u32{0x3c081200, 0x24090001, 0xfd090000, 0x3c0a0030, 0x8d4b0000, 0, 0x256b0001, 0xad4b0000, 0x1000fffb, 0}
// The display on as PS2_DARK turns it on, then the 7 quadwords of
// PS2_PACKET at text + ELF_DATA stored to the GIF FIFO at 0x10006000 (lq,
// sq in a loop), then the count as PS2_DARK's.
@(private = "file")
PS2_SHOW := [?]u32 {
	0x3c081200, 0x24090001, 0xfd090000, 0x3c0a1000, 0x354a6000, 0x3c0b0010, 0x356b0080, 0x240c0007,
	0x796d0000, 0x256b0010, 0x258cffff, 0x7d4d0000, 0x1580fffb, 0,
	0x3c0a0030, 0x8d4b0000, 0, 0x256b0001, 0xad4b0000, 0x1000fffb, 0,
}
// A GIF packet that writes 4 white pixels at the start of frame buffer 0
// (width 64, 32-bit): an A+D tag of BITBLTBUF, TRXPOS, TRXREG (4x1) and
// TRXDIR (host to local), then an IMAGE tag and the pixels.
@(private = "file")
PS2_PACKET := [7][2]u64 {
	{0x1000000000000004, 0xe},
	{0x0001000000000000, 0x50},
	{0, 0x51},
	{0x0000000100000004, 0x52},
	{0, 0x53},
	{0x0800000000008001, 0},
	{0xffffffffffffffff, 0xffffffffffffffff},
}
// The display on as PS2_DARK turns it on, then li v1, 0x32; syscall; b .;
// nop: SleepThread, and with no thread left to run the kernel idles.
@(private = "file")
PS2_SLEEP := [?]u32{0x3c081200, 0x24090001, 0xfd090000, 0x24030032, 0x0000000c, 0x1000ffff, 0}

// A PS2 disc with SYSTEM.CNF naming DATA/SLUS_123.45, the ELF of code.
@(private = "file")
ps2_disc :: proc(code: ..u32) -> []u8 {
	return discimg.make_iso(PS2_CNF, sub_name = "SLUS_123.45;1", sub = string(elf(..code)))
}

// A PS2 disc that draws PS2_PACKET, turns the display on and counts
// (PS2_SHOW).
@(private = "file")
ps2_show_disc :: proc() -> []u8 {
	return discimg.make_iso(PS2_CNF, sub_name = "SLUS_123.45;1", sub = string(elf_at({text = 0x00100000, code = PS2_SHOW[:], data = string(slice.to_bytes(PS2_PACKET[:]))})))
}

// A PS2 disc booting boot, with DATA/SECOND.ELF second when it has code.
@(private = "file")
ps2_exec_disc :: proc(boot: Elf, second: Elf = {}) -> []u8 {
	sub2 := len(second.code) > 0 ? string(elf_at(second)) : ""
	return discimg.make_iso(
		PS2_CNF,
		sub_name = "SLUS_123.45;1",
		sub = string(elf_at(boot)),
		sub2_name = sub2 != "" ? "SECOND.ELF;1" : "",
		sub2 = sub2,
	)
}

// LoadExecPS2(name, 0, 0) after a 1 in the word at 0x00300000, in the
// scratchpad's last word and in the word at 0x00081ffc. SECOND.ELF loads over
// the boot text and starts at 0x00100040, which differs from the recompiled
// code; through SetupThread it checks argc 1 (the file), the first two words
// cleared and the last kept (below the clear), then loops. Any check
// failing, or LoadExecPS2 returning, runs an instruction the EE lacks.
@(private = "file")
ps2_loadexec_disc :: proc(name := "cdrom0:\\DATA\\SECOND.ELF;1") -> []u8 {
	path := la(A0, 0x00100000 + ELF_DATA)
	boot := [?]u32 {
		lui(T0, 0x0030), li(T1, 1), sw(T1, 0, T0), // 0
		lui(T0, 0x7000), sw(T1, 0x3ffc, T0), // 3
		lui(T0, 0x0008), sw(T1, 0x1ffc, T0), // 5
		path[0], path[1], li(A1, 0), li(A2, 0), li(V1, 6), SYSCALL, // 7
		EE_BAD, // 13
	}
	second := [?]u32 {
		lui(A3, 0x0020), li(A1, 0xffff), li(A2, 0), li(A0, 0), li(V1, 0x3c), SYSCALL, // 0: SetupThread(0, -1, 0, args)
		lw(T0, 0, A3), li(T1, 1), bne(T0, T1, 15), NOP, // 6
		lui(T2, 0x0030), lw(T2, 0, T2), bne(T2, 0, 11), NOP, // 10
		lui(T2, 0x7000), lw(T2, 0x3ffc, T2), bne(T2, 0, 7), NOP, // 14
		lui(T2, 0x0008), lw(T2, 0x1ffc, T2), bne(T2, T1, 3), NOP, // 18
		LOOP, NOP, // 22
		EE_BAD, // 24
	}
	return ps2_exec_disc(
		{text = 0x00100000, code = boot[:], data = strings.concatenate({name, "\x00"}, context.temp_allocator)},
		{text = 0x00100040, code = second[:]},
	)
}

// The first run sets the word at 0x00200000, changes a word of its own text
// inside the recompiled range and ExecPS2s into itself; the second, now
// interpreted, finds the word set, calls the function at the range's end and
// loops.
@(private = "file")
ps2_execps2_disc :: proc() -> []u8 {
	code := [?]u32 {
		lui(T0, 0x0020), lw(T1, 0, T0), bne(T1, 0, 9), li(T1, 1), // 0
		sw(T1, 0, T0), lui(T2, 0x0010), sw(T1, 0x40, T2), // 4: the word at 16
		lui(A0, 0x0010), li(A2, 0), li(V1, 7), SYSCALL, // 7: ExecPS2(0x00100000, gp, 0)
		EE_BAD, // 11
		jal(0x00100048), NOP, LOOP, NOP, // 12
		NOP, NOP, JR_RA, NOP, // 16
	}
	return ps2_exec_disc({text = 0x00100000, code = code[:]})
}

// A disc with PSX.EXE in the root, where make_iso puts SYSTEM.CNF, and no
// SYSTEM.CNF; the file runs on over the sectors after.
@(private = "file")
exe_disc :: proc() -> []u8 {
	e := exe()
	img := discimg.make_iso(string(e), cnf_name = "PSX.EXE;1")
	copy(img[22 * disc.DATA:], e)
	return img
}

@(private = "file")
test_native :: proc(name: string, img: []u8) -> (path, dir: string) {
	path = write(name, img)
	dir = disc_dir(name, path)
	if dir == "" {
		return
	}
	blob := core.disc_path(dir, .Native, context.temp_allocator)
	stale := strings.concatenate({blob, ".convert"}, context.temp_allocator)
	if os.write_entire_file(stale, "not a blob") != nil {
		check(name, false, "cannot write the stale temporary file")
	}
	errs := run(name, path) or_else ""
	check(name, strings.contains(errs, "converting"), "no progress from the converter")
	check(name, !strings.contains(errs, "no native code"), "no native code")
	b, _ := os.read_entire_file(blob, context.temp_allocator)
	check(name, core.blob_valid(b), "no blob")
	check(name, os.exists(core.disc_path(dir, .Native_Key, context.temp_allocator)), "no key")
	check(name, !os.exists(stale), "temporary file left")
	check(name, os.is_dir(core.disc_path(dir, .Cards, context.temp_allocator)), "no cards directory")
	errs = run(name, path) or_else ""
	check(name, !strings.contains(errs, "converting") && !strings.contains(errs, "no native code"), "stored blob not used")
	// CARD_TAG=t: the run's cards are cards-t.
	tagged := strings.concatenate({core.disc_path(dir, .Cards, context.temp_allocator), "-t"}, context.temp_allocator)
	os.set_env(core.env_name("CARD_TAG"), "t")
	errs = run(name, path) or_else ""
	os.unset_env(core.env_name("CARD_TAG"))
	check(name, os.is_dir(tagged), fmt.tprintf("no %s: %s", tagged, errs))
	return
}

// A blob header of this format and host arch whose code (64 bytes) is
// missing, stored for this build.
@(private = "file")
test_bad_blob :: proc(path, dir: string) {
	if dir == "" {
		return
	}
	b: [core.NATIVE_HEADER]u8
	endian.put_u32(b[0:], .Little, core.NATIVE_MAGIC)
	endian.put_u32(b[4:], .Little, core.NATIVE_VERSION)
	endian.put_u32(b[8:], .Little, core.NATIVE_BLOB_ARCH)
	endian.put_u32(b[core.NATIVE_ISA_AT:], .Little, core.native_isa())
	// The code's size and where its import slots start, the header's
	// eleventh and twelfth words.
	endian.put_u32(b[40:], .Little, 64)
	endian.put_u32(b[44:], .Little, 64)
	if !core.blob_valid(b[:]) || !core.blob_store(dir, b[:]) || !core.blob_cached(dir) {
		check("bad_blob", false, "cannot store the blob")
		return
	}
	errs := run("bad_blob", path, 1) or_else ""
	check("bad_blob", strings.contains(errs, "play: the stored native code would not load; it is converted again next run"), "no load failure")
	check("bad_blob", !strings.contains(errs, "converting"), "converted")
	check("bad_blob", !os.exists(core.disc_path(dir, .Native_Key, context.temp_allocator)), "key left")
}

@(private = "file")
test_interpreted :: proc() {
	path := write("interpreted", cnf_disc("TCB = 4\n"))
	dir := disc_dir("interpreted", path)
	if dir == "" {
		return
	}
	// The converter writes its output to the temporary file's path.
	stale := strings.concatenate({core.disc_path(dir, .Native, context.temp_allocator), ".convert"}, context.temp_allocator)
	in_way, _ := filepath.join({stale, "in the way"}, context.temp_allocator)
	if os.make_directory(stale) != nil || os.write_entire_file(in_way, "") != nil {
		check("interpreted", false, "cannot block the converter")
		return
	}
	errs := run("interpreted", path) or_else ""
	check("interpreted", strings.contains(errs, "play: no native code (the conversion failed"), "no conversion failure")
	check("interpreted", strings.contains(errs, "psx: no native code, interpreting everything"), "not interpreted")
	check("interpreted", !os.exists(core.disc_path(dir, .Native, context.temp_allocator)), "a blob")
	check("interpreted", !os.exists(core.disc_path(dir, .Native_Key, context.temp_allocator)), "a key")
}

// Saved settings: none leaves a run as before; the disc's file applies, only
// for names it may set; the environment beats it, it beats the global file.
@(private = "file")
test_settings :: proc() {
	name := "settings"
	// Parse, save and load: unknown, malformed and over-long rows dropped, the
	// first of two rows with one name kept.
	long := strings.repeat("x", core.SETTING_MAX + 1, context.temp_allocator)
	text := strings.concatenate({"NATIVE\t0\r\nDATA\t/nowhere\nSCALE\nGPU\t", long, "\nSW\t1\nSW\t2\n"}, context.temp_allocator)
	s := core.settings_parse(text, context.temp_allocator)
	check(name, s.set == {.Native, .Sw} && s.value[.Native] == "0" && s.value[.Sw] == "1", fmt.tprint("parsed", s))
	file, _ := filepath.join({tmp, "settings_unit.tsv"}, context.temp_allocator)
	ok_save := core.settings_save(file, s)
	saved, _ := os.read_entire_file(file, context.temp_allocator)
	check(name, ok_save && string(saved) == "SW\t1\nNATIVE\t0\n", fmt.tprintf("saved %q", saved))
	back := core.settings_load(file, context.temp_allocator)
	check(name, back.set == s.set && back.value == s.value, "load after save differs")
	check(name, core.settings_save(file, {}) && !os.exists(file), "saving nothing leaves the file")
	check(name, core.settings_load(file, context.temp_allocator).set == {}, "a missing file has settings")

	path := write(name, cnf_disc("TCB = 6\n"))
	dir := disc_dir(name, path)
	global, has_global := core.settings_global_path(context.temp_allocator)
	check(name, has_global, "no global settings path")
	if dir == "" || !has_global {
		return
	}
	interpreted :: "psx: no native code, interpreting everything"
	// No files: converted, then the stored blob runs.
	errs := run(name, path) or_else ""
	check(name, strings.contains(errs, "converting") && !strings.contains(errs, interpreted), "no settings changed the run")
	errs = run(name, path) or_else ""
	check(name, !strings.contains(errs, interpreted), "no settings: not native")
	disc_file := core.disc_path(dir, .Settings, context.temp_allocator)
	put :: proc(name, file, text: string) {
		if os.write_entire_file(file, text) != nil {
			check(name, false, fmt.tprintf("cannot write %s", file))
		}
	}
	// DATA is not a setting the file may set: the run still finds its blob.
	put(name, disc_file, "NATIVE\t0\nDATA\t/nowhere\n")
	errs = run(name, path) or_else ""
	check(name, strings.contains(errs, interpreted), "the disc's NATIVE=0 not applied")
	check(name, !strings.contains(errs, "converting"), "DATA taken from the file")
	os.set_env(core.env_name("NATIVE"), "1")
	errs = run(name, path) or_else ""
	os.unset_env(core.env_name("NATIVE"))
	check(name, !strings.contains(errs, interpreted), "the file beat the environment")
	_ = os.remove(disc_file)
	put(name, global, "NATIVE\t0\n")
	errs = run(name, path) or_else ""
	check(name, strings.contains(errs, interpreted), "the global NATIVE=0 not applied")
	put(name, disc_file, "NATIVE\t1\n")
	errs = run(name, path) or_else ""
	check(name, !strings.contains(errs, interpreted), "the global file beat the disc's")
	// --compat reads neither file: its row is the one the environment alone
	// gives, whatever the player saved.
	_ = os.remove(disc_file)
	_ = os.remove(global)
	id := disc_id(name, path)
	run_compat(name, {path, fmt.tprint(FRAMES)})
	bare, has_bare := compat_row(compat_rows(name), id)
	put(name, disc_file, "NATIVE\t0\n")
	put(name, global, "NATIVE\t0\n")
	run_compat(name, {path, fmt.tprint(FRAMES)})
	saved_row, has_saved := compat_row(compat_rows(name), id)
	check(name, has_bare && has_saved, "no compat row for the disc")
	for c in play.Column {
		if c != .Wall_S && c != .User_S && c != .When {
			check(name, bare[c] == saved_row[c], fmt.tprintf("compat %v: %q with no settings, %q with them", c, bare[c], saved_row[c]))
		}
	}
	log, _ := os.read_entire_file(core.disc_path(dir, .Compat_Log, context.temp_allocator), context.temp_allocator)
	check(name, len(log) > 0 && !strings.contains(string(log), interpreted), "--compat applied the saved NATIVE=0")
	_ = os.remove(disc_file)
	_ = os.remove(global)
	data, _ := core.data_dir(context.temp_allocator)
	tsv, _ := filepath.join({data, "compat.tsv"}, context.temp_allocator)
	_ = os.remove(tsv)
}

@(private = "file")
write :: proc(name: string, data: []u8) -> string {
	path, _ := filepath.join({tmp, strings.concatenate({name, ".iso"}, context.temp_allocator)}, context.temp_allocator)
	if os.write_entire_file(path, data) != nil {
		check(name, false, fmt.tprintf("cannot write %s", path))
	}
	return path
}

// The disc's directory under DATA, created; "" on a failure.
@(private = "file")
disc_dir :: proc(name, path: string) -> string {
	d, ok := disc.open(path, context.temp_allocator)
	if !ok {
		check(name, false, "the image does not open")
		return ""
	}
	defer disc.close(&d)
	id, has_id := disc.id(&d, context.temp_allocator)
	dir, has_dir := core.disc_dir(id, context.temp_allocator)
	check(name, has_id && has_dir, "no disc directory")
	return dir if has_id && has_dir else ""
}

// Run play on the image and check it ends with status, at frames for 0; its
// stderr.
@(private = "file")
run :: proc(name, path: string, status := 0, frames := FRAMES) -> (errs: string, ok: bool) {
	os.set_env(core.env_name("FRAMES"), fmt.tprint(frames))
	defer os.set_env(core.env_name("FRAMES"), fmt.tprint(FRAMES))
	self, err := os.get_executable_path(context.temp_allocator)
	state: os.Process_State
	out, e: []u8
	if err == nil {
		state, out, e, err = capture.exec({command = {self, path}}, context.temp_allocator)
	}
	if err != nil {
		check(name, false, fmt.tprintf("cannot run play: %v", err))
		return
	}
	errs = string(e)
	reached := strings.contains(errs, fmt.tprintf("frames: %d reached", frames))
	if !state.exited || state.exit_code != status || reached != (status == 0) {
		check(name, false, fmt.tprintf("status %d, stdout:\n%s\nstderr:\n%s", state.exit_code, out, errs))
		return errs, false
	}
	return errs, true
}

// A VU1 capture (ps2/vu/capture.odin): an image whose pair at 0 ends the
// program (E bit, then a NOP delay pair), with an entry at 0 and one at
// pc, each record whole.
@(private = "file")
vu1_capture :: proc(pc: u32 = 0) -> []u8 {
	micro := make([]u8, 16 * 1024, context.temp_allocator)
	endian.put_u32(micro[0:], .Little, 0x8000033c) // NOP lower
	endian.put_u32(micro[4:], .Little, 0x400002ff) // NOP upper, E bit
	endian.put_u32(micro[8:], .Little, 0x8000033c)
	endian.put_u32(micro[12:], .Little, 0x000002ff)
	hash := xxhash.XXH3_64_default(micro)
	b := make([dynamic]u8, context.temp_allocator)
	head: [9]u8
	head[0] = 'I'
	endian.put_u64(head[1:], .Little, u64(hash))
	append(&b, ..head[:])
	append(&b, ..micro)
	for at in ([2]u32{0, pc}) {
		e: [13]u8
		e[0] = 'E'
		endian.put_u64(e[1:], .Little, u64(hash))
		endian.put_u32(e[9:], .Little, at)
		append(&b, ..e[:])
	}
	return b[:]
}

@(private = "file")
test_vu_captures :: proc() {
	name :: "vu_captures"
	path := write(name, ps2_disc())
	dir := disc_dir(name, path)
	if dir == "" {
		return
	}
	cap := core.disc_path(dir, .Vu1_Capture, context.temp_allocator)
	b: [core.NATIVE_HEADER]u8
	endian.put_u32(b[0:], .Little, core.NATIVE_MAGIC)
	endian.put_u32(b[4:], .Little, core.NATIVE_VERSION)
	endian.put_u32(b[8:], .Little, core.NATIVE_BLOB_ARCH)
	endian.put_u32(b[core.NATIVE_ISA_AT:], .Little, core.native_isa())
	store :: proc(dir: string, b: []u8) -> bool {
		set, _, _ := play.native_captures(dir, true)
		return core.blob_store(dir, b, core.COMMIT, .Native, set)
	}
	// cached: with the capture file holding data, whether the blob is still
	// the one to run, and the set naming it.
	cached :: proc(cap: string, dir: string, data: []u8) -> (bool, string) {
		_ = os.write_entire_file(cap, data)
		set, _, _ := play.native_captures(dir, true)
		return play.native_cached(dir, true), set
	}
	if !store(dir, b[:]) || !play.native_cached(dir, true) {
		check(name, false, "cannot store the blob")
		return
	}
	set, caps, _ := play.native_captures(dir, true)
	check(name, set == "" && caps == [2]string{}, fmt.tprintf("captures with no files: %q %v", set, caps))
	ok, _ := cached(cap, dir, nil)
	check(name, ok, "an empty capture changed the key")
	ok, _ = cached(cap, dir, vu1_capture()[:16 * 1024 + 9])
	check(name, ok, "a capture with no entry changed the key")
	one := vu1_capture()
	ok, set = cached(cap, dir, one)
	check(name, !ok, "a capture with an entry kept a blob without it")
	_, caps, _ = play.native_captures(dir, true)
	check(name, strings.has_prefix(set, "vu0 - vu1 ") && len(set) == 26 && caps == [2]string{"", cap}, fmt.tprintf("captures: %q %v", set, caps))
	store(dir, b[:])
	twice := slice.concatenate([][]u8{one, one}, context.temp_allocator)
	ok, _ = cached(cap, dir, twice)
	check(name, ok, "repeated records changed the key")
	// An image cut in its head and in its micro memory, and an entry.
	for cut, k in ([3][]u8{one[:5], one[:9 + 100], one[len(one) - 13:][:7]}) {
		ok, _ = cached(cap, dir, slice.concatenate([][]u8{one, cut}, context.temp_allocator))
		check(name, ok, fmt.tprintf("last record %d cut short changed the key", k))
	}
	ok, _ = cached(cap, dir, slice.concatenate([][]u8{one, vu1_capture(8)}, context.temp_allocator))
	check(name, !ok, "a new entry kept the key")
	bad := slice.concatenate([][]u8{one, {'X'}, one}, context.temp_allocator)
	ok, set = cached(cap, dir, bad)
	check(name, !ok && set == "", fmt.tprintf("a bad record in the middle: cached %v, set %q", ok, set))
	// A run converts with the capture and runs its program natively.
	_ = os.write_entire_file(cap, one)
	_ = os.remove(core.disc_path(dir, .Native_Key, context.temp_allocator))
	errs := run(name, path) or_else ""
	check(name, strings.contains(errs, "converting") && strings.contains(errs, "native: 1 VU microprograms"), fmt.tprintf("first run:\n%s", errs))
	key, _ := os.read_entire_file(core.disc_path(dir, .Native_Key, context.temp_allocator), context.temp_allocator)
	set, _, _ = play.native_captures(dir, true)
	check(name, strings.has_suffix(string(key), fmt.tprintf(" %s\n", set)), fmt.tprintf("key %q for set %q", key, set))
	errs = run(name, path) or_else ""
	check(name, !strings.contains(errs, "converting") && strings.contains(errs, "native: 1 VU microprograms"), fmt.tprintf("second run:\n%s", errs))
	// VU_CAPTURE=0 opens no capture file: a last record cut short stays.
	cut := slice.concatenate([][]u8{one, one[:5]}, context.temp_allocator)
	_ = os.write_entire_file(cap, cut)
	_ = os.set_env(core.env_name("VU_CAPTURE"), "0")
	errs = run(name, path) or_else ""
	os.unset_env(core.env_name("VU_CAPTURE"))
	after, _ := os.read_entire_file(cap, context.temp_allocator)
	vu0 := os.exists(core.disc_path(dir, .Vu0_Capture, context.temp_allocator))
	check(name, !strings.contains(errs, "converting") && slice.equal(after, cut) && !vu0, fmt.tprintf("VU_CAPTURE=0: vu0 file %v, vu1 %d bytes of %d:\n%s", vu0, len(after), len(cut), errs))
	// Nor does a compat child (COMPAT_PROGRESS set) with VU_CAPTURE unset.
	_ = os.set_env(core.env_name("COMPAT_PROGRESS"), strings.concatenate({cap, ".progress"}, context.temp_allocator))
	errs = run(name, path) or_else ""
	os.unset_env(core.env_name("COMPAT_PROGRESS"))
	after, _ = os.read_entire_file(cap, context.temp_allocator)
	vu0 = os.exists(core.disc_path(dir, .Vu0_Capture, context.temp_allocator))
	check(name, slice.equal(after, cut) && !vu0, fmt.tprintf("compat child: vu0 file %v, vu1 %d bytes of %d:\n%s", vu0, len(after), len(cut), errs))
	// Unset, a miss capture: it opens the file, which cuts the cut record
	// off; a run that adds nothing appends nothing, creates no file and
	// keeps the blob.
	errs = run(name, path) or_else ""
	after, _ = os.read_entire_file(cap, context.temp_allocator)
	vu0 = os.exists(core.disc_path(dir, .Vu0_Capture, context.temp_allocator))
	check(name, !strings.contains(errs, "converting") && slice.equal(after, one) && !vu0, fmt.tprintf("default capture: vu0 file %v, vu1 %d bytes of %d:\n%s", vu0, len(after), len(one), errs))
}

// The display on as PS2_DARK turns it on, then the 2 quadwords at text +
// ELF_DATA stored to the VIF1 FIFO at 0x10005000 (PS2_SHOW's loop), then the
// count as PS2_DARK's.
@(private = "file")
PS2_VIF := [?]u32 {
	0x3c081200, 0x24090001, 0xfd090000, 0x3c0a1000, 0x354a5000, 0x3c0b0010, 0x356b0080, 0x240c0002,
	0x796d0000, 0x256b0010, 0x258cffff, 0x7d4d0000, 0x1580fffb, 0,
	0x3c0a0030, 0x8d4b0000, 0, 0x256b0001, 0xad4b0000, 0x1000fffb, 0,
}

// A PS2 disc that loads a VU1 microprogram of two pairs at 0, lower0 its
// first pair's lower word (the second pair's is a NOP), and starts it
// (VIF1 NOP, MPG, whose data is 64-bit aligned, then MSCAL; PS2_VIF): the
// first pair's upper word ends it.
@(private = "file")
ps2_vif_disc :: proc(lower0: u32) -> []u8 {
	packet := [8]u32{0, 0x4a020000, lower0, 0x400002ff, 0x8000033c, 0x000002ff, 0x14000000, 0}
	return discimg.make_iso(PS2_CNF, sub_name = "SLUS_123.45;1", sub = string(elf_at({text = 0x00100000, code = PS2_VIF[:], data = string(slice.to_bytes(packet[:]))})))
}

// The frames a mid-run load test runs to: past play.MIDLOAD_FRAMES quiet
// after the microprogram's capture at boot.
@(private = "file")
MIDLOAD_RUN :: play.MIDLOAD_FRAMES + 20

// The frames the background load test runs to: room for the child to end
// after it starts at MIDLOAD_FRAMES. Where play stops on SIGTERM it is
// stopped once the load's line is out (run_to_line), long before.
@(private = "file")
MIDLOAD_ASYNC_RUN :: play.MIDLOAD_FRAMES + 20000

// Run play on the image to frames, waiting for the mid-run conversion
// unless !wait (MIDLOAD_WAIT=1), its child failing with fail
// (MIDLOAD_FAIL=1), with TMPDIR an empty directory; stopped once its stderr
// holds until, if given (run_to_line): its stderr, and whether that
// directory is empty after.
@(private = "file")
run_midload :: proc(name, path: string, wait := true, fail := false, frames := MIDLOAD_RUN, until := "") -> (errs: string, clean: bool) {
	tmpdir, _ := filepath.join({tmp, "midload_tmp"}, context.temp_allocator)
	_ = os.make_directory(tmpdir)
	old := os.get_env("TMPDIR", context.temp_allocator)
	os.set_env("TMPDIR", tmpdir)
	if wait {os.set_env(core.env_name("MIDLOAD_WAIT"), "1")}
	if fail {os.set_env(core.env_name("MIDLOAD_FAIL"), "1")}
	if until != "" {
		errs = run_to_line(name, path, until, frames) or_else ""
	} else {
		errs = run(name, path, frames = frames) or_else ""
	}
	os.unset_env(core.env_name("MIDLOAD_WAIT"))
	os.unset_env(core.env_name("MIDLOAD_FAIL"))
	os.set_env("TMPDIR", old)
	left, _ := os.read_all_directory_by_path(tmpdir, context.temp_allocator)
	return errs, len(left) == 0
}

// Run play on the image like run, but stop it with SIGTERM once its stderr
// holds line, within 60 s: what a quit there prints (its exit lines) is in
// the stderr returned, and the run must exit 0 from the signal before
// frames. Windows has no SIGTERM (test_quit): there it runs to frames.
@(private = "file")
run_to_line :: proc(name, path, line: string, frames: int) -> (errs: string, ok: bool) {
	when ODIN_OS == .Windows {
		return run(name, path, frames = frames)
	}
	os.set_env(core.env_name("FRAMES"), fmt.tprint(frames))
	defer os.set_env(core.env_name("FRAMES"), fmt.tprint(FRAMES))
	self, err := os.get_executable_path(context.temp_allocator)
	if err != nil {
		check(name, false, fmt.tprintf("cannot run play: %v", err))
		return
	}
	log, _ := filepath.join({tmp, strings.concatenate({name, ".log"}, context.temp_allocator)}, context.temp_allocator)
	out, ferr := os.create(log)
	if ferr != nil {
		check(name, false, fmt.tprintf("cannot make %s: %v", log, ferr))
		return
	}
	p, perr := os.process_start({command = {self, path}, stdout = out, stderr = out})
	os.close(out)
	if perr != nil {
		check(name, false, fmt.tprintf("cannot run play: %v", perr))
		return
	}
	// Polls every 20 ms; stops at once if play exits first.
	start := time.tick_now()
	state, werr := os.process_wait(p, 0)
	for werr == os.General_Error.Timeout && time.tick_since(start) < 60 * time.Second {
		text, _ := os.read_entire_file(log, context.temp_allocator)
		if strings.contains(string(text), line) {break}
		time.sleep(20 * time.Millisecond)
		state, werr = os.process_wait(p, 0)
	}
	if werr != os.General_Error.Timeout {
		text, _ := os.read_entire_file(log, context.temp_allocator)
		check(name, false, fmt.tprintf("play quit by itself before %q: %v %v, its output:\n%s", line, werr, state, text))
		return string(text), false
	}
	check(name, sigterm(p.pid), "cannot send SIGTERM")
	state, werr = os.process_wait(p, 30 * time.Second)
	if werr != nil {
		_ = os.process_kill(p)
		_, _ = os.process_wait(p)
	}
	text, _ := os.read_entire_file(log, context.temp_allocator)
	errs = string(text)
	if werr != nil || !state.exited || state.exit_code != 0 || !strings.contains(errs, line) {
		check(name, false, fmt.tprintf("no %q within 60 s, or no clean quit after: %v %v, its output:\n%s", line, werr, state, errs))
		return errs, false
	}
	return errs, true
}

// The names in the directory at path, sorted.
@(private = "file")
names :: proc(path: string) -> []string {
	fis, _ := os.read_all_directory_by_path(path, context.temp_allocator)
	out := make([]string, len(fis), context.temp_allocator)
	for fi, k in fis {out[k] = fi.name}
	slice.sort(out)
	return out
}

// A run with no capture at its start converts the microprogram it captures
// mid-run and loads it, leaving the disc directory as a run without the
// load does and no temporary file.
@(private = "file")
test_midload :: proc() {
	name :: "midload"
	path := write(name, ps2_vif_disc(0x8000033c))
	dir := disc_dir(name, path)
	if dir == "" {
		return
	}
	cap := core.disc_path(dir, .Vu1_Capture, context.temp_allocator)
	key := core.disc_path(dir, .Native_Key, context.temp_allocator)
	// The blob without captures, then the capture alone taken away.
	os.set_env(core.env_name("MIDLOAD"), "0")
	errs := run(name, path) or_else ""
	os.unset_env(core.env_name("MIDLOAD"))
	check(name, os.exists(cap) && !strings.contains(errs, "mid-run"), fmt.tprintf("MIDLOAD=0: capture %v:\n%s", os.exists(cap), errs))
	before := names(dir)
	_ = os.remove(cap)
	key_before, _ := os.read_entire_file(key, context.temp_allocator)
	errs2, clean := run_midload(name, path)
	key_after, _ := os.read_entire_file(key, context.temp_allocator)
	check(name, !strings.contains(errs2, fmt.tprintf("converting %s", path)), fmt.tprintf("startup converted again:\n%s", errs2))
	check(name, strings.contains(errs2, "play: mid-run VU load: 1 microprograms (0 already loaded)"), fmt.tprintf("no load:\n%s", errs2))
	check(name, strings.contains(errs2, "play: mid-run VU loads: 1 (1 microprograms), 0 skipped for status, 0 failed"), fmt.tprintf("quit line:\n%s", errs2))
	check(name, clean, "the temporary blob is left")
	check(name, slice.equal(names(dir), before) && slice.equal(key_after, key_before), fmt.tprintf("disc directory %v, was %v; key %q, was %q", names(dir), before, key_after, key_before))
}

// Without MIDLOAD_WAIT the child converts in the background and a later
// vblank loads its programs; a child that fails leaves the run interpreted,
// counted, and no temporary file.
@(private = "file")
test_midload_child :: proc() {
	Case :: struct {
		name: string,
		wait: bool,
		fail: bool,
		mode: string,
		line: string,
		quit: string,
	}
	cases := [?]Case {
		{"midload_async", false, false, "play: mid-run VU loading on, conversions in the background", "play: mid-run VU load: 1 microprograms (0 already loaded)", "play: mid-run VU loads: 1 (1 microprograms), 0 skipped for status, 0 failed"},
		{"midload_fail", true, true, "play: mid-run VU loading on, each conversion waited for", "play: mid-run VU conversion failed (exit 1)", "play: mid-run VU loads: 0 (0 microprograms), 0 skipped for status, 1 failed"},
	}
	for c in cases {
		path := write(c.name, ps2_vif_disc(0x8000033c))
		dir := disc_dir(c.name, path)
		if dir == "" {
			continue
		}
		// The blob without captures, then the capture taken away.
		os.set_env(core.env_name("MIDLOAD"), "0")
		_, _ = run(c.name, path)
		os.unset_env(core.env_name("MIDLOAD"))
		_ = os.remove(core.disc_path(dir, .Vu1_Capture, context.temp_allocator))
		errs, clean := run_midload(c.name, path, c.wait, c.fail, MIDLOAD_ASYNC_RUN if !c.wait else MIDLOAD_RUN, c.line if !c.wait else "")
		check(c.name, strings.contains(errs, c.mode), fmt.tprintf("mode line:\n%s", errs))
		check(c.name, strings.contains(errs, c.line), fmt.tprintf("no %q:\n%s", c.line, errs))
		check(c.name, strings.contains(errs, c.quit), fmt.tprintf("quit line:\n%s", errs))
		check(c.name, clean, "the temporary blob is left")
	}
}

// A PS1 run with no learn records at its start records the function SECOND
// (load_exec_disc) it interprets, compiles it mid-run in a child and loads
// it, leaving no temporary file; a child that fails leaves the run
// interpreted, counted, and no temporary file. A PS2 run does the same with
// the EE function its second, interpreted, run calls (ps2_execps2_disc).
@(private = "file")
test_midlearn :: proc() {
	Case :: struct {
		name:  string,
		label: string, // a disc directory of its own, with no records
		disc:  proc() -> []u8,
		what:  string, // the job's name in its lines
		fail:  bool,
		line:  string,
		quit:  string,
	}
	cases := [?]Case {
		{"midlearn", "MIDLEARN", load_exec_disc, "learned", false, "play: mid-run learned load: 1 records", "play: mid-run learned loads: 1 (1 records), 0 stale, 0 failed"},
		{"midlearn_fail", "MIDLEARN FAIL", load_exec_disc, "learned", true, "play: mid-run learned compile failed (exit 1)", "play: mid-run learned loads: 0 (0 records), 0 stale, 1 failed"},
		{"midlearn_ee", "MIDLEARN EE", ps2_execps2_disc, "learned EE", false, "play: mid-run learned load: 1 records", "play: mid-run learned EE loads: 1 (1 records), 0 stale, 0 failed"},
	}
	for c in cases {
		path := write(c.name, labeled(c.disc(), c.label))
		errs, clean := run_midload(c.name, path, fail = c.fail)
		mode := fmt.tprintf("play: mid-run %s loading on, each compile waited for", c.what)
		check(c.name, strings.contains(errs, mode), fmt.tprintf("mode line:\n%s", errs))
		check(c.name, strings.contains(errs, c.line), fmt.tprintf("no %q:\n%s", c.line, errs))
		check(c.name, strings.contains(errs, c.quit), fmt.tprintf("quit line:\n%s", errs))
		check(c.name, clean, "a temporary file is left")
	}
	test_midlearn_age()
	test_midlearn_late()
}

// The vblanks MIDLEARN_LATE holds test_midlearn_late's compile back.
@(private = "file")
MIDLEARN_LATE :: 30

// The ms test_midlearn_late's background child waits once it dies with the
// run: past the end of the thread that made its compile ready, which
// MIDLEARN_LATE keeps 200 ms (MIDLEARN_HOLD).
@(private = "file")
MIDLEARN_CHILD_SLEEP :: 600

// A native build's compile is made ready on a thread of its own and taken
// at a later vblank's poll: one taken in the background MIDLEARN_LATE
// vblanks after it started (MIDLEARN_LATE) loads the same records as one
// waited for at the vblank that started it, its blob the one this process
// compiles from them (MIDLEARN_CHECK), and leaves no temporary file. Its
// child outlives that thread (MIDLOAD_CHILD_SLEEP) and is not killed when
// it ends: the play thread started it, and the child's death signal comes
// only with the thread that started it.
@(private = "file")
test_midlearn_late :: proc() {
	when core.NATIVE_ARCH == core.NATIVE_ARCH_WASM32 {return}
	Case :: struct {
		name:  string,
		label: string,
		disc:  proc() -> []u8,
		what:  string,
		load:  string,
		quit:  string,
	}
	cases := [?]Case {
		{"midlearn_late", "MIDLEARN LATE", load_exec_disc, "learned", "play: mid-run learned load: 1 records", "play: mid-run learned loads: 1 (1 records), 0 stale, 0 failed"},
		{"midlearn_late_ee", "MIDLEARN LATE EE", ps2_execps2_disc, "learned EE", "play: mid-run learned load: 1 records", "play: mid-run learned EE loads: 1 (1 records), 0 stale, 0 failed"},
	}
	// The vblank of the "done" line in errs, -1 none.
	done_at :: proc(errs, what: string) -> int {
		mark := fmt.tprintf("play: mid-run %s compile done at vblank ", what)
		at := strings.index(errs, mark)
		if at < 0 {return -1}
		rest := errs[at + len(mark):]
		end := strings.index_byte(rest, '\n')
		return strconv.parse_int(rest[:end] if end >= 0 else rest) or_else -1
	}
	for c in cases {
		os.set_env(core.env_name("MIDLEARN_CHECK"), "1")
		path := write(c.name, labeled(c.disc(), c.label))
		once, clean_once := run_midload(c.name, path)
		// The same code on a disc of its own, with no records the first
		// run left.
		late_name := fmt.tprintf("%s_bg", c.name)
		late_path := write(late_name, labeled(c.disc(), fmt.tprintf("%s BG", c.label)))
		os.set_env(core.env_name("MIDLEARN_LATE"), fmt.tprint(MIDLEARN_LATE))
		os.set_env(core.env_name("MIDLOAD_CHILD_SLEEP"), fmt.tprint(MIDLEARN_CHILD_SLEEP))
		late, clean_late := run_midload(late_name, late_path, false, false, MIDLOAD_ASYNC_RUN, c.load)
		os.unset_env(core.env_name("MIDLOAD_CHILD_SLEEP"))
		os.unset_env(core.env_name("MIDLEARN_LATE"))
		os.unset_env(core.env_name("MIDLEARN_CHECK"))
		same :: "play: mid-run learned check: worker blob same"
		for errs, k in ([2]string{once, late}) {
			how := "waited for" if k == 0 else "in the background"
			check(c.name, strings.contains(errs, c.load) && strings.contains(errs, c.quit) && strings.contains(errs, same), fmt.tprintf("%s: no %q, %q or %q:\n%s", how, c.load, c.quit, same, errs))
		}
		v_once, v_late := done_at(once, c.what), done_at(late, c.what)
		check(c.name, v_once > 0 && v_late >= v_once + MIDLEARN_LATE, fmt.tprintf("done at vblank %d waited for, %d in the background (%d later at the least)", v_once, v_late, MIDLEARN_LATE))
		check(c.name, clean_once && clean_late, "a temporary file is left")
	}
}

// With records that grow every vblank (MIDLOAD_GROW=1), never quiet for
// MIDLOAD_FRAMES: the EE's job starts at MIDLOAD_AGE vblanks after the
// first growth (vblank 1) and loads; the PS1's, quiet only, never starts.
@(private = "file")
test_midlearn_age :: proc() {
	Case :: struct {
		name:  string,
		label: string,
		disc:  proc() -> []u8,
		line:  string,
		quit:  string,
	}
	cases := [?]Case {
		{"midlearn_age_ee", "MIDLEARN AGE EE", ps2_execps2_disc, fmt.tprintf("play: mid-run learned EE compile done at vblank %d", 1 + play.MIDLOAD_AGE), "play: mid-run learned EE loads: 1 (1 records), 0 stale, 0 failed"},
		{"midlearn_age", "MIDLEARN AGE", load_exec_disc, "", "play: mid-run learned loads: 0 (0 records), 0 stale, 0 failed"},
	}
	for c in cases {
		path := write(c.name, labeled(c.disc(), c.label))
		os.set_env(core.env_name("MIDLOAD_GROW"), "1")
		errs, clean := run_midload(c.name, path, frames = play.MIDLOAD_AGE + 20)
		os.unset_env(core.env_name("MIDLOAD_GROW"))
		check(c.name, strings.contains(errs, c.line), fmt.tprintf("no %q:\n%s", c.line, errs))
		check(c.name, strings.contains(errs, c.quit), fmt.tprintf("quit line:\n%s", errs))
		check(c.name, clean, "a temporary file is left")
	}
}

// Beside a startup blob holding vu1_capture's program, which reads no
// status, a mid-run load brings the new program of the capture and leaves
// that one; one that brings a program reading status is skipped.
@(private = "file")
test_midload_status :: proc() {
	Case :: struct {
		name:   string,
		lower0: u32, // the disc's program's first lower word
		load:   string, // the load line, "" none
		quit:   string,
	}
	cases := [?]Case {
		// FSSET (lower 0x15) writes status, reading none.
		{"midload_known", 0x2a000000, "play: mid-run VU load: 1 microprograms (1 already loaded)", "play: mid-run VU loads: 1 (1 microprograms), 0 skipped for status, 0 failed"},
		// FSAND (lower 0x16) with every immediate bit set reads all of it.
		{"midload_status", 0x2c2007ff, "", "play: mid-run VU loads: 0 (0 microprograms), 1 skipped for status, 0 failed"},
	}
	for c in cases {
		path := write(c.name, ps2_vif_disc(c.lower0))
		dir := disc_dir(c.name, path)
		if dir == "" {
			continue
		}
		_ = os.make_directory_all(dir)
		_ = os.write_entire_file(core.disc_path(dir, .Vu1_Capture, context.temp_allocator), vu1_capture())
		errs, clean := run_midload(c.name, path)
		check(c.name, strings.contains(errs, "native: 1 VU microprograms"), fmt.tprintf("startup blob:\n%s", errs))
		skips := strings.count(errs, "play: mid-run VU load skipped")
		if c.load != "" {
			check(c.name, strings.contains(errs, c.load) && skips == 0, fmt.tprintf("no load:\n%s", errs))
		} else {
			check(c.name, skips == 1 && !strings.contains(errs, "play: mid-run VU load:"), fmt.tprintf("no skip:\n%s", errs))
		}
		check(c.name, strings.contains(errs, c.quit), fmt.tprintf("quit line:\n%s", errs))
		check(c.name, clean, "the temporary blob is left")
	}
}

// img with label as its volume identifier, space padded.
@(private = "file")
labeled :: proc(img: []u8, label: string) -> []u8 {
	field := img[16 * disc.DATA + 40:][:32]
	slice.fill(field, ' ')
	copy(field, label)
	return img
}

// The disc id of the image at path; "" when it has none.
@(private = "file")
id_of :: proc(path: string) -> string {
	d, ok := disc.open(path, context.temp_allocator)
	if !ok {
		return ""
	}
	defer disc.close(&d)
	return disc.id(&d, context.temp_allocator) or_else ""
}

// play --export under a DATA of its own. A PS1 disc whose directory has
// settings.tsv, press.txt, thumb.ppm, a compat.tsv row (a fatal message with
// a '|' in it) and a native blob, learn records and a memory card exports to
// exactly README.md (ps-recomp pinned to the player's commit and committed,
// settings.tsv named, the LEARN step), .gitignore
// (port/src/rec left out), local.tsv, settings.tsv and press.txt (the same
// bytes), docs/notes.md (the row, the '|' escaped), shots/thumb.png (the
// picture's size) and the port: setup.sh (whose rec mode stops before
// port/build.sh), tools/recomp.tsv (r3000, no
// disc), port/build.sh, port/src/local.odin, port/src/main.odin (psx.run,
// the learned functions registered)
// and tests/run.sh; a PS2 disc with none of them to the same but
// settings.tsv, press.txt and the thumb, docs/notes.md saying no run yet,
// recomp.tsv r5900 and main.odin ps2.boot (with the IOP and EE learned
// blobs). No file holds a
// 16-byte run of the executable, nor of the blob, records or card. The
// .gitignore lists every file but local.tsv. An export into the directory
// again, or into one holding another file, is refused and changes nothing;
// one into an empty directory is written there, its local.tsv naming the
// VU1 capture the PS2 disc's directory holds by then (and no VU0 one).
// Off Windows, setup.sh writes build/recomp.tsv (below).
@(private = "file")
test_export :: proc() {
	name := "export"
	data, _ := filepath.join({tmp, "export_data"}, context.temp_allocator)
	old_data := core.env("DATA")
	os.set_env(core.env_name("DATA"), data)
	defer os.set_env(core.env_name("DATA"), old_data)
	self, _ := os.get_executable_path(context.temp_allocator)
	export :: proc(self, image, out: string) -> int {
		return play.run({self, "--export", image, out})
	}
	// What no exported file may hold: each 16-byte run of these, but for
	// runs of one byte value.
	Run :: [16]u8
	forbidden := make(map[Run]bool, context.temp_allocator)
	forbid :: proc(forbidden: ^map[Run]bool, b: []u8) {
		for i in 0 ..< max(len(b) - 15, 0) {
			r: Run
			copy(r[:], b[i:])
			if slice.all_of(r[:], r[0]) {continue}
			forbidden[r] = true
		}
	}
	// The relative paths of the files under dir, sorted.
	walk :: proc(dir, rel: string, files: ^[dynamic]string) {
		entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
		for e in entries {
			sub := e.name if rel == "" else strings.concatenate({rel, "/", e.name}, context.temp_allocator)
			if e.type == .Directory {
				walk(e.fullpath, sub, files)
			} else {
				append(files, strings.clone(sub, context.temp_allocator))
			}
		}
	}
	listed :: proc(out: string) -> []string {
		files := make([dynamic]string, context.temp_allocator)
		walk(out, "", &files)
		slice.sort(files[:])
		return files[:]
	}
	read :: proc(out, file: string) -> string {
		path, _ := filepath.join({out, file}, context.temp_allocator)
		b, _ := os.read_entire_file(path, context.temp_allocator)
		return string(b)
	}
	clean :: proc(name, out: string, files: []string, forbidden: map[Run]bool) {
		ignore := read(out, ".gitignore")
		for f in files {
			b := transmute([]u8)read(out, f)
			for i in 0 ..< max(len(b) - 15, 0) {
				r: Run
				copy(r[:], b[i:])
				if r in forbidden {
					check(name, false, fmt.tprintf("%s holds disc or player bytes at %d", f, i))
					break
				}
			}
			top, _, _ := strings.partition(f, "/")
			line := fmt.tprintf("!/%s%s\n", top, "/" if top != f else "")
			check(name, strings.contains(ignore, line) == (f != "local.tsv"), fmt.tprintf("%s tracked wrong in .gitignore", f))
		}
	}
	put :: proc(name, dir, file: string, b: []u8) {
		path, _ := filepath.join({dir, file}, context.temp_allocator)
		_ = os.make_directory_all(filepath.dir(path))
		if os.write_entire_file(path, b) != nil {
			check(name, false, fmt.tprintf("cannot write %s", path))
		}
	}

	ps1 := write("export_ps1", cnf_disc())
	ps1_dir := disc_dir(name, ps1)
	ps2 := write("export_ps2", ps2_disc())
	ps2_dir := disc_dir(name, ps2)
	if ps1_dir == "" || ps2_dir == "" {
		return
	}
	id := id_of(ps1)
	forbid(&forbidden, exe())
	forbid(&forbidden, elf())
	settings :: "GPU\tsw\n"
	press :: "Start@100\n"
	put(name, ps1_dir, "settings.tsv", transmute([]u8)string(settings))
	put(name, ps1_dir, "press.txt", transmute([]u8)string(press))
	rgb := [?]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18}
	put(name, ps1_dir, "thumb.ppm", core.ppm_encode(3, 2, rgb[:]))
	tsv, _ := filepath.join({data, "compat.tsv"}, context.temp_allocator)
	put(name, data, "compat.tsv", transmute([]u8)fmt.tprintf("id\tresult\tfatal\n%s\tfatal\tbad|call\n", id))
	player := [?]string{core.DISC_FILES[.Native], "learn/psx.bin", "cards/slot1.mcd"}
	for f, i in player {
		b := transmute([]u8)fmt.tprintf("player file %d not exported", i)
		put(name, ps1_dir, f, b)
		forbid(&forbidden, b)
	}

	out1, _ := filepath.join({tmp, "export_ps1_repo"}, context.temp_allocator)
	check(name, export(self, ps1, out1) == 0, "the PS1 export failed")
	files := listed(out1)
	port := []string{"port/build.sh", "port/src/local.odin", "port/src/main.odin"}
	tools := []string{"tests/run.sh", "tools/recomp.tsv"}
	want := slice.concatenate([][]string{{".gitignore", ".recomp.json", "README.md", "docs/notes.md", "local.tsv"}, port, {"press.txt", "settings.tsv", "setup.sh", "shots/thumb.png"}, tools}, context.temp_allocator)
	ps2_want := slice.concatenate([][]string{{".gitignore", ".recomp.json", "README.md", "docs/notes.md", "local.tsv"}, port, {"setup.sh"}, tools}, context.temp_allocator)
	check(name, slice.equal(files, want), fmt.tprint("PS1 files:", files))
	check(name, read(out1, "settings.tsv") == settings && read(out1, "press.txt") == press, "settings or press not copied")
	png := read(out1, "shots/thumb.png")
	check(name, len(png) > 24 && endian.unchecked_get_u32be(transmute([]u8)png[16:]) == 3 && endian.unchecked_get_u32be(transmute([]u8)png[20:]) == 2, "thumb.png not 3x2")
	notes := read(out1, "docs/notes.md")
	check(name, strings.contains(notes, "| result | fatal |") && strings.contains(notes, "| fatal | bad\\|call |"), fmt.tprintf("notes:\n%s", notes))
	local := read(out1, "local.tsv")
	check(name, strings.contains(local, fmt.tprintf("\nid\t%s\n", id)) && strings.contains(local, "\ncommit\ttest\n") && strings.contains(local, "\nsystem\tps1\n"), fmt.tprintf("local.tsv:\n%s", local))
	recomp := read(out1, "tools/recomp.tsv")
	check(name, strings.contains(recomp, "\nbackend\tr3000\n") && strings.contains(recomp, "\nout\tport/src/rec\n") && !strings.contains(recomp, "\ndisc\t"), fmt.tprintf("PS1 recomp.tsv:\n%s", recomp))
	ps1_main := read(out1, "port/src/main.odin")
	check(name, strings.contains(ps1_main, "psx.run(b)"), "PS1 main.odin does not run psx")
	check(name, strings.contains(ps1_main, "\t\tlearned_funcs = rec.register_learned,\n"), "PS1 main.odin does not register the learned functions")
	setup := read(out1, "setup.sh")
	check(name, strings.contains(setup, "if [ \"$1\" = rec ]; then\n\tdu -sh port/src/rec\n\texit 0\nfi\nsh port/build.sh\n"), fmt.tprintf("setup.sh has no rec mode before the build:\n%s", setup))
	check(name, strings.contains(setup, "\t\tif [ -n \"$cap\" ] && [ -f \"$cap\" ]; then\n\t\t\tprintf '%s_capture\t%s\n' \"$vu\" \"$cap\"\n\t\tfi\n\tdone\n"), fmt.tprintf("setup.sh does not add the VU captures:\n%s", setup))
	check(name, !strings.contains(local, "_capture\t"), fmt.tprintf("PS1 local.tsv names a VU capture:\n%s", local))
	check(name, strings.contains(read(out1, ".gitignore"), "\n/port/src/rec/\n"), ".gitignore tracks port/src/rec")
	ps1_readme := read(out1, "README.md")
	check(name, strings.contains(ps1_readme, "git -C ps-recomp checkout test\ngit add .\ngit commit -m "), "README does not pin ps-recomp to the player's commit and commit")
	check(name, strings.contains(ps1_readme, "it needs the network"), "README does not say the submodule add needs the network")
	check(name, strings.contains(ps1_readme, "as the player does: with `settings.tsv`, the player's"), "PS1 README does not name its settings.tsv")
	check(name, strings.contains(ps1_readme, "```sh\nplay <your disc image>\nsh setup.sh\n"), "PS1 README has no LEARN step")
	manifest := read(out1, ".recomp.json")
	check(name, strings.contains(manifest, "\"$schema\": \"https://recomp.fyi/schema/v1.json\"") && strings.contains(manifest, "\"system\": \"PS1\"") && strings.contains(manifest, "\"status\": \"exploring\"") && strings.contains(manifest, "\"targets\": [\n    \"Linux\"\n  ]"), fmt.tprintf("PS1 .recomp.json:\n%s", manifest))
	check(name, !strings.contains(manifest, ps1) && !strings.contains(manifest, filepath.base(ps1)), fmt.tprintf("PS1 .recomp.json names the disc image:\n%s", manifest))
	clean(name, out1, files, forbidden)

	out2, _ := filepath.join({tmp, "export_ps2_repo"}, context.temp_allocator)
	check(name, export(self, ps2, out2) == 0, "the PS2 export failed")
	files = listed(out2)
	check(name, slice.equal(files, ps2_want), fmt.tprint("PS2 files:", files))
	check(name, strings.contains(read(out2, "tools/recomp.tsv"), "\nbackend\tr5900\n"), "PS2 recomp.tsv not r5900")
	check(name, !strings.contains(read(out2, "local.tsv"), "_capture\t"), "PS2 local.tsv names a VU capture the player has not written")
	ps2_main := read(out2, "port/src/main.odin")
	check(name, strings.contains(ps2_main, "ps2.boot("), "PS2 main.odin does not boot ps2")
	check(name, strings.contains(ps2_main, ".Learned_Iop_Key)") && strings.contains(ps2_main, ".Learned_Ee_Key)"), "PS2 main.odin does not pass both learned blobs")
	check(name, strings.contains(read(out2, "docs/notes.md"), "No compatibility run yet"), "PS2 notes name a run")
	readme := read(out2, "README.md")
	check(name, strings.contains(readme, "PS2 disc") && !strings.contains(readme, "- `settings.tsv`"), fmt.tprintf("PS2 README:\n%s", readme))
	check(name, strings.contains(readme, "as the player does: with the player's") && !strings.contains(readme, "PS_LEARN=1"), fmt.tprintf("PS2 README names a settings.tsv or the LEARN step:\n%s", readme))
	ps2_manifest := read(out2, ".recomp.json")
	check(name, strings.contains(ps2_manifest, "\"system\": \"PS2\"") && strings.contains(ps2_manifest, "\"region\": \"USA\""), fmt.tprintf("PS2 .recomp.json (an SLUS serial is USA):\n%s", ps2_manifest))
	check(name, !strings.contains(manifest, "\"region\""), "PS1 .recomp.json: a disc without a serial names no region")
	clean(name, out2, files, forbidden)

	// Refused: the directory again, and one holding another file.
	before := read(out1, "README.md")
	check(name, export(self, ps1, out1) == 1, "an export over an export")
	check(name, read(out1, "README.md") == before && slice.equal(listed(out1), want), "a refused export changed the directory")
	other, _ := filepath.join({tmp, "export_other"}, context.temp_allocator)
	put(name, other, "mine.txt", transmute([]u8)string("mine"))
	check(name, export(self, ps1, other) == 1, "an export into a directory with a file")
	check(name, slice.equal(listed(other), []string{"mine.txt"}) && read(other, "mine.txt") == "mine", "a refused export changed the other directory")
	check(name, !os.exists(strings.concatenate({other, ".ps-recomp-export"}, context.temp_allocator)), "a refused export left its directory")
	// An empty directory is exported into; the VU1 capture the PS2 disc's
	// directory holds now is named in local.tsv, never copied.
	vu1 := core.disc_path(ps2_dir, .Vu1_Capture, context.temp_allocator)
	put(name, ps2_dir, core.DISC_FILES[.Vu1_Capture], transmute([]u8)string("vu1 capture not exported"))
	forbid(&forbidden, transmute([]u8)string("vu1 capture not exported"))
	empty, _ := filepath.join({tmp, "export_empty"}, context.temp_allocator)
	_ = os.make_directory_all(empty)
	check(name, export(self, ps2, empty) == 0, "an export into an empty directory failed")
	got := listed(empty)
	check(name, slice.equal(got, ps2_want), fmt.tprint("files in the empty directory:", got))
	ps2_local := read(empty, "local.tsv")
	check(name, strings.contains(ps2_local, fmt.tprintf("\nvu1_capture\t%s\n", vu1)) && !strings.contains(ps2_local, "vu0_capture"), fmt.tprintf("PS2 local.tsv with a VU1 capture:\n%s", ps2_local))
	clean(name, empty, got, forbidden)
	_ = os.remove(tsv)

	// setup.sh's build/recomp.tsv, with odin failing so it stops there:
	// tools/recomp.tsv and the disc image, then for the PS1 disc the learned
	// row while its player directory has learn/psx.bin, and the same as
	// without the row once the file is gone; never for the PS2 disc, even
	// with the file.
	when ODIN_OS != .Windows {
		setup_tsv :: proc(name, out: string) -> string {
			state, _, e, err := capture.exec({command = {"sh", "-c", "PS_RECOMP=.; odin() { return 1; }; . ./setup.sh"}, working_dir = out}, context.temp_allocator)
			check(name, err == nil && state.exit_code != 0, fmt.tprintf("setup.sh in %s did not stop at the odin build: %v %s", out, err, e))
			return read(out, "build/recomp.tsv")
		}
		local_value :: proc(out, key: string) -> string {
			rest := read(out, "local.tsv")
			for line in strings.split_lines_iterator(&rest) {
				k, _, v := strings.partition(line, "\t")
				if k == key {return v}
			}
			return ""
		}
		base := fmt.tprintf("%sdisc\t%s\n", read(out1, "tools/recomp.tsv"), local_value(out1, "image"))
		learn, _ := filepath.join({local_value(out1, "data"), "learn", "psx.bin"}, context.temp_allocator)
		check(name, os.is_file(learn), fmt.tprintf("local.tsv data does not hold %s", learn))
		with := setup_tsv(name, out1)
		check(name, with == fmt.tprintf("%slearned\t%s\n", base, learn), fmt.tprintf("PS1 build/recomp.tsv with learn/psx.bin:\n%s", with))
		_ = os.remove(learn)
		without := setup_tsv(name, out1)
		check(name, without == base, fmt.tprintf("PS1 build/recomp.tsv without learn/psx.bin:\n%s", without))
		put(name, ps2_dir, "learn/psx.bin", transmute([]u8)string("not a PS1 disc's"))
		ps2_tsv := setup_tsv(name, out2)
		check(name, ps2_tsv == fmt.tprintf("%sdisc\t%s\n", read(out2, "tools/recomp.tsv"), local_value(out2, "image")), fmt.tprintf("PS2 build/recomp.tsv:\n%s", ps2_tsv))
	}
}

// The library under a DATA of its own: a directory of a PS1 disc, a PS2 one
// and a file that is not a disc adds the two, each with its id, serial,
// system and volume label (the title too), and its compat.tsv row found by
// header name; adding again adds no row. A disc.tsv whose path, size and
// mtime match is used as it is, the title kept; an image grown by a sector
// is scanned again, its title kept; one replaced by another disc is that
// disc's now in library.tsv; one gone is missing with what was known of it,
// until it is removed. All of it goes through a symlink to the discs'
// directory (where one can be made), and library.tsv holds the resolved
// paths.
@(private = "file")
test_library :: proc() {
	name := "library"
	data, _ := filepath.join({tmp, "library_data"}, context.temp_allocator)
	old_data := core.env("DATA")
	os.set_env(core.env_name("DATA"), data)
	defer os.set_env(core.env_name("DATA"), old_data)
	// The discs are added, changed and removed through a symlink to their
	// directory; the library keeps the resolved path. Windows makes a
	// symlink only in Developer Mode or as an administrator: without one
	// the discs are used where they are.
	real_dir, _ := filepath.join({tmp, "library_real"}, context.temp_allocator)
	dir, _ := filepath.join({tmp, "library"}, context.temp_allocator)
	if os.make_directory(real_dir) != nil {
		check(name, false, "cannot make the library directory")
		return
	}
	linked := os.symlink(real_dir, dir) == nil
	if !linked {
		when ODIN_OS == .Windows {
			fmt.println("skip play library: no symlink on this system, the discs used where they are")
			dir = real_dir
		} else {
			check(name, false, "cannot make the library directory's symlink")
			return
		}
	}
	resolved, rerr := filepath.abs(real_dir, context.temp_allocator)
	check(name, rerr == nil, "cannot resolve the library directory")
	in_real :: proc(dir, file: string) -> string {
		path, _ := filepath.join({dir, file}, context.temp_allocator)
		return path
	}
	a_real, b_real := in_real(resolved, "a.iso"), in_real(resolved, "b.iso")
	check(name, !linked || a_real != in_real(dir, "a.iso"), "the symlink spelling is the resolved one")
	put :: proc(dir, file: string, img: []u8) -> string {
		path, _ := filepath.join({dir, file}, context.temp_allocator)
		if os.write_entire_file(path, img) != nil {
			check("library", false, fmt.tprintf("cannot write %s", path))
		}
		return path
	}
	a := put(dir, "a.iso", labeled(cnf_disc(), "DISC A"))
	b := put(dir, "b.iso", labeled(ps2_disc(), " DISC\tB "))
	_ = put(dir, "c.iso", transmute([]u8)string("not a disc"))
	a_id, b_id := id_of(a), id_of(b)
	check(name, a_id != "" && b_id != "" && a_id != b_id, "no disc ids")

	// Each column by its name, in another order and one missing.
	compat, _ := filepath.join({data, "compat.tsv"}, context.temp_allocator)
	_ = os.make_directory_all(data)
	tsv := fmt.tprintf("result\tid\tfatal\nok\t%s\t\nfatal\tother\tx\n", a_id)
	if os.write_entire_file(compat, transmute([]u8)tsv) != nil {
		check(name, false, "cannot write compat.tsv")
	}

	added, _, ok := play.library_add(dir)
	check(name, ok && added == 2, fmt.tprintf("added %d, %v", added, ok))
	added, _, ok = play.library_add(a)
	check(name, ok && added == 1, "adding a again")
	discs, loaded := play.library_load(context.temp_allocator)
	check(name, loaded && len(discs) == 2, fmt.tprintf("%d discs", len(discs)))
	if len(discs) != 2 {
		return
	}
	da, db := discs[0], discs[1]
	check(name, da.id == a_id && da.info[.Path] == a_real && da.info[.System] == "ps1" && da.info[.Serial] == "", fmt.tprint("a:", da))
	check(name, da.info[.Label] == "DISC A" && da.info[.Title] == "DISC A" && !da.missing, fmt.tprint("a label:", da.info))
	check(name, da.compat[.Result] == "ok" && da.compat[.Id] == a_id && da.compat[.Lit] == "", fmt.tprint("a compat:", da.compat))
	check(name, db.id == b_id && db.info[.System] == "ps2" && db.info[.Serial] == "SLUS-12345", fmt.tprint("b:", db))
	check(name, db.info[.Label] == "DISC B" && db.compat[.Result] == "", fmt.tprint("b label:", db.info, db.compat))

	// The cached info is used while the file is unchanged.
	b_dir, _ := core.disc_dir(b_id, context.temp_allocator)
	b_info := core.disc_path(b_dir, .Info, context.temp_allocator)
	text, _ := os.read_entire_file(b_info, context.temp_allocator)
	edited, _ := strings.replace_all(string(text), "label\tDISC B\n", "label\tCACHED\n", context.temp_allocator)
	edited, _ = strings.replace_all(edited, "title\tDISC B\n", "title\tMine\n", context.temp_allocator)
	check(name, edited != string(text), fmt.tprintf("disc.tsv %q", text))
	_ = os.write_entire_file(b_info, transmute([]u8)edited)
	discs, _ = play.library_load(context.temp_allocator)
	check(name, len(discs) == 2 && discs[1].info[.Label] == "CACHED" && discs[1].info[.Title] == "Mine", "cached info not used")

	// A sector more: scanned again, the same disc, its title kept.
	grown := make([]u8, len(ps2_disc()) + disc.DATA, context.temp_allocator)
	copy(grown, labeled(ps2_disc(), " DISC\tB "))
	_ = put(dir, "b.iso", grown)
	discs, _ = play.library_load(context.temp_allocator)
	check(name, len(discs) == 2 && discs[1].id == b_id && discs[1].info[.Label] == "DISC B" && discs[1].info[.Title] == "Mine", fmt.tprint("grown b:", discs[1]))

	// Another disc in a's place, larger so its size differs.
	other := make([]u8, len(cnf_disc()) + disc.DATA, context.temp_allocator)
	copy(other, labeled(cnf_disc("", 0, 0, 0x1000ffff, 0), "DISC C"))
	_ = put(dir, "a.iso", other)
	c_id := id_of(a)
	discs, _ = play.library_load(context.temp_allocator)
	check(name, c_id != "" && c_id != a_id && len(discs) == 2 && discs[0].id == c_id && discs[0].info[.Title] == "DISC C", fmt.tprint("replaced a:", discs[0]))
	index, _ := filepath.join({data, "library.tsv"}, context.temp_allocator)
	rows, _ := os.read_entire_file(index, context.temp_allocator)
	check(name, string(rows) == fmt.tprintf("%s\t%s\n%s\t%s\n", a_real, c_id, b_real, b_id), fmt.tprintf("library.tsv %q", rows))

	// Gone: missing with what was known, until removed.
	_ = os.remove(a)
	discs, _ = play.library_load(context.temp_allocator)
	check(name, len(discs) == 2 && discs[0].missing && discs[0].info[.Label] == "DISC C" && !discs[1].missing, "a not missing")
	check(name, play.library_remove(a), "remove failed")
	discs, _ = play.library_load(context.temp_allocator)
	check(name, len(discs) == 1 && discs[0].id == b_id, fmt.tprint("after remove:", discs))
}

// Documents (play/document.odin) by a documents.tsv written here as
// Android's activity writes it: a URI is read by its row's path and titled
// by its display name, a URI without a row is not added, and a second URI
// of the same disc (the picker names one file more than one way) takes the
// first one's place in library.tsv.
@(private = "file")
test_documents :: proc() {
	name := "documents"
	data, _ := filepath.join({tmp, "documents_data"}, context.temp_allocator)
	old_data := core.env("DATA")
	os.set_env(core.env_name("DATA"), data)
	defer os.set_env(core.env_name("DATA"), old_data)
	if os.make_directory_all(data) != nil {
		check(name, false, "cannot make DATA")
		return
	}
	path := write(name, labeled(cnf_disc(), "DOC DISC"))
	first, second, none := "content://test/document/1", "content://test/document/2", "content://test/document/none"
	tsv := fmt.tprintf("%s\t%s\tMy Game (USA).iso\n%s\t%s\tMy Game (USA).iso\tmore\n", first, path, second, path)
	index, _ := filepath.join({data, "documents.tsv"}, context.temp_allocator)
	if os.write_entire_file(index, transmute([]u8)tsv) != nil {
		check(name, false, "cannot write documents.tsv")
		return
	}
	check(name, play.image_path(first) == path && play.image_path(none) == "" && play.image_path(path) == path, "image_path")
	check(name, play.image_name(second) == "My Game (USA).iso" && play.image_name(none) == "" && play.image_name(path) == path, "image_name")

	added, _, ok := play.library_add(first)
	check(name, ok && added == 1, fmt.tprintf("first: added %d, %v", added, ok))
	added, _, ok = play.library_add(none)
	check(name, !ok && added == 0, fmt.tprintf("no row: added %d, %v", added, ok))
	added, _, ok = play.library_add(second)
	check(name, ok && added == 1, fmt.tprintf("second: added %d, %v", added, ok))
	discs, loaded := play.library_load(context.temp_allocator)
	check(name, loaded && len(discs) == 1 && discs[0].info[.Path] == second && !discs[0].missing, fmt.tprint("discs:", discs))
	games := play.library_games(discs[:], context.temp_allocator)
	check(name, len(games) == 1 && games[0].title == "My Game", fmt.tprint("games:", games))

	// Through the launcher: a document's add asks the activity to forget the
	// row it replaced, silently; first takes second's place back.
	l: play.Launcher
	defer play.launcher_destroy(&l)
	if !play.launcher_init(&l) {
		check(name, false, "launcher_init")
		return
	}
	play.launcher_resize(&l, 480, 360)
	play.launcher_add(&l, first)
	check(name, l.forget == .Superseded && len(l.discs) == 1 && l.discs[0].info[.Path] == first, fmt.tprint("supersede:", l.forget, l.discs))
	// A document is removed though its file is there, and the activity is
	// asked to forget it, asking about its copy; library.tsv keeps no row.
	// Through the action list: Remove, then Remove where it asks.
	l.forget = .None
	_ = play.launcher_step(&l, .Actions)
	for a in ([]play.Action{.Up, .Ok, .Down, .Ok}) {
		_ = play.launcher_step(&l, a)
	}
	discs, loaded = play.library_load(context.temp_allocator)
	check(name, l.forget == .Removed && len(l.discs) == 0 && loaded && len(discs) == 0, fmt.tprint("remove:", l.forget, l.toast, discs))
	// A file that is there is not: its toast says so, and nothing is forgotten.
	l.forget = .None
	play.launcher_add(&l, path)
	_ = play.launcher_step(&l, .Remove)
	check(name, l.forget == .None && len(l.discs) == 1 && strings.contains(l.toast, "Only a missing disc"), fmt.tprint("file remove:", l.forget, l.toast))
	// The action list's Remove asks nothing then: the same toast at once.
	_ = play.launcher_step(&l, .Actions)
	_ = play.launcher_step(&l, .Up)
	_ = play.launcher_step(&l, .Ok)
	check(name, l.popup == .None && len(l.discs) == 1 && strings.contains(l.toast, "Only a missing disc"), fmt.tprint("action list file remove:", l.popup, l.toast))
	// On Android only a tap on the add button, or on an empty library, adds.
	when ODIN_PLATFORM_SUBTARGET == .Android {
		lo := l.layout
		check(name, play.launcher_add_at(&l, lo.margin + 1, lo.margin + 2 * lo.line + 3) && !play.launcher_add_at(&l, lo.margin + 1, lo.margin + 1), "add button")
	} else {
		check(name, !play.launcher_add_at(&l, l.layout.margin + 1, l.layout.margin + 2 * l.layout.line + 3), "add button off Android")
	}
}

// The result of a run that reached FRAMES with progress and a fallen-back
// IOP module: fallback, unless it stalled, which comes first.
@(private = "file")
test_line_row :: proc() {
	name := "line_row"
	row: play.Row
	l := core.Compat_Line{result = "frames", frames = FRAMES, shown = 1, lit = 1, fallback = true}
	play.line_row(&row, l)
	check(name, row[.Result] == "fallback" && row[.Status] == "" && row[.Fatal] == "", fmt.tprintf("fallback: %v", row))
	row = {}
	l.lit = 0
	play.line_row(&row, l)
	check(name, row[.Result] == "stalled" && row[.Status] == "1" && row[.Fatal] == "stalled: nothing drawn", fmt.tprintf("stalled: %v", row))
	row = {}
	l.lit, l.fallback = 1, false
	play.line_row(&row, l)
	check(name, row[.Result] == "ok", fmt.tprintf("ok: %v", row))
	// A PRESS timeout: the child exits 1, which the row's status takes.
	row = {}
	msg := "PRESS: Cross@5?u8[80000010]==1~5 timed out at frame 10 (u8[00000010]=0)"
	play.line_row(&row, core.Compat_Line{result = "watch", fatal = msg, frames = 10, shown = 1, lit = 1})
	check(name, row[.Result] == "watch" && row[.Fatal] == msg, fmt.tprintf("watch: %v", row))
}

// play --compat with COMPAT_CARDS unset, keep, and a bad value.
@(private = "file")
test_compat_cards :: proc() {
	name := "compat_cards"
	path := write(name, labeled(cnf_disc(), "COMPAT CARDS"))
	dir := disc_dir(name, path)
	if dir == "" {
		return
	}
	cards := core.disc_path(dir, .Cards, context.temp_allocator)
	fresh := core.disc_path(dir, .Compat_Cards, context.temp_allocator)
	card, _ := filepath.join({cards, "slot1.mcd"}, context.temp_allocator)
	stale, _ := filepath.join({fresh, "stale"}, context.temp_allocator)
	// 10 bytes: a card this short does not load.
	bad :: "not a card"
	if os.make_directory_all(cards) != nil || os.make_directory_all(fresh) != nil || os.write_entire_file(card, bad) != nil || os.write_entire_file(stale, "") != nil {
		check(name, false, "cannot write the cards")
		return
	}
	log_path := core.disc_path(dir, .Compat_Log, context.temp_allocator)
	id := disc_id(name, path)

	out, errs, ok := run_compat(name, {path, fmt.tprint(FRAMES)})
	row, found := compat_row(compat_rows(name), id)
	log, _ := os.read_entire_file(log_path, context.temp_allocator)
	what := fmt.tprintf("fresh: %v\nstdout:\n%s\nstderr:\n%s\ncompat.log:\n%s", row, out, errs, log)
	check(name, ok && found && row[.Cards] == "fresh" && row[.Result] == "stalled", what)
	blank, _ := filepath.join({fresh, "slot1.mcd"}, context.temp_allocator)
	check(name, strings.contains(string(log), fmt.tprintf("memcard: %s not found, using a blank card", blank)), what)
	check(name, !os.exists(stale), "the stale compat card kept")
	kept, _ := os.read_entire_file(card, context.temp_allocator)
	check(name, string(kept) == bad, fmt.tprintf("the disc's card changed: %q", kept))

	os.set_env(core.env_name("COMPAT_CARDS"), "keep")
	out, errs, ok = run_compat(name, {path, fmt.tprint(FRAMES)})
	row, found = compat_row(compat_rows(name), id)
	log, _ = os.read_entire_file(log_path, context.temp_allocator)
	what = fmt.tprintf("keep: %v\nstdout:\n%s\nstderr:\n%s\ncompat.log:\n%s", row, out, errs, log)
	check(name, ok && found && row[.Cards] == "kept", what)
	check(name, strings.contains(string(log), fmt.tprintf("memcard: %s is 10 bytes, expected", card)), what)

	os.set_env(core.env_name("COMPAT_CARDS"), "old")
	before := row
	out, errs, ok = run_compat(name, {path, fmt.tprint(FRAMES)})
	os.unset_env(core.env_name("COMPAT_CARDS"))
	row, found = compat_row(compat_rows(name), id)
	check(name, !ok && strings.contains(errs, "is not fresh or keep: old"), fmt.tprintf("bad value: stdout:\n%s\nstderr:\n%s", out, errs))
	check(name, found && row == before, fmt.tprintf("bad value ran: %v", row))
}

@(private = "file")
test_compat_folders :: proc() {
	name := "compat_folders"
	dir, _ := filepath.join({tmp, "compat_folders"}, context.temp_allocator)
	file :: proc(name, dir, path: string, data: []u8) -> string {
		full, _ := filepath.join({dir, path}, context.temp_allocator)
		_ = os.make_directory_all(filepath.dir(full))
		if os.write_entire_file(full, data) != nil {check(name, false, fmt.tprintf("cannot write %s", full))}
		return full
	}
	cue :: proc(bin: string) -> []u8 {
		return transmute([]u8)fmt.tprintf("FILE \"%s\" BINARY\n  TRACK 01 MODE1/2048\n    INDEX 01 00:00:00\n", bin)
	}
	// Each a disc of its own: a loop after one more nop than the last.
	want := [?]string {
		file(name, dir, "One/one.cue", cue("one.bin")),
		file(name, dir, "Two/Two (Disc 1).cue", cue("Two (Disc 1).bin")),
		file(name, dir, "Two/Two (Disc 2).cue", cue("Two (Disc 2).bin")),
		file(name, dir, "Loose/one.bin", cnf_disc("", 0, 0, 0, 0x1000ffff, 0)),
		file(name, dir, "PS2/a/b/deep.iso", ps2_disc(0, 0x1000ffff, 0)),
	}
	file(name, dir, "One/one.bin", cnf_disc("", 0x1000ffff, 0))
	file(name, dir, "Two/Two (Disc 1).bin", cnf_disc("", 0, 0x1000ffff, 0))
	file(name, dir, "Two/Two (Disc 2).bin", cnf_disc("", 0, 0, 0x1000ffff, 0))
	file(name, dir, "Two/Two.m3u", transmute([]u8)string("Two (Disc 1).cue\nTwo (Disc 2).cue\n"))
	file(name, dir, "PS2/a/b/deep copy.iso", ps2_disc(0, 0x1000ffff, 0))
	file(name, dir, ".trash/gone.iso", cnf_disc("", 0, 0, 0, 0, 0x1000ffff, 0))
	loop, _ := filepath.join({dir, "PS2", "up"}, context.temp_allocator)
	_ = os.symlink(dir, loop) // where the system allows one: a way back up

	out, errs, ok := run_compat(name, {dir, "4"})
	check(name, ok && strings.count(out, "\n") == len(want), fmt.tprintf("stdout:\n%s\nstderr:\n%s", out, errs))
	for path in want {
		id := id_of(path)
		check(name, id != "" && strings.count(out, id) == 1, fmt.tprintf("%s, %q, ran %d times", path, id, strings.count(out, id)))
	}
	check(name, strings.count(errs, "is the same disc as") == 1, fmt.tprintf("stderr:\n%s", errs))
}

// play --compat on a disc with LEARN records: the parent compiles, never
// the child.
@(private = "file")
test_compat_learned :: proc() {
	name := "compat_learned"
	path := write(name, labeled(cnf_disc(), "COMPAT LEARNED"))
	dir := disc_dir(name, path)
	if dir == "" {
		return
	}
	learn := core.disc_path(dir, .Learn, context.temp_allocator)
	records, _ := filepath.join({learn, "psx.bin"}, context.temp_allocator)
	// jr ra; nop at 0x80010000, written twice: compacting keeps one.
	words := [?]u32{0x03e00008, 0}
	rec: [core.LEARN_HEADER + size_of(words)]u8
	rec[0], rec[1] = core.LEARN_TAG, u8(core.Learn_Cpu.Psx)
	endian.put_u32(rec[4:], .Little, 0x80010000)
	endian.put_u32(rec[8:], .Little, 0x80010000)
	endian.put_u32(rec[12:], .Little, len(words))
	copy(rec[core.LEARN_HEADER:], slice.to_bytes(words[:]))
	endian.put_u64(rec[16:], .Little, u64(xxhash.XXH3_64_default(rec[core.LEARN_HEADER:])))
	twice := slice.concatenate([][]u8{rec[:], rec[:]}, context.temp_allocator)
	if os.make_directory_all(learn) != nil || os.write_entire_file(records, twice) != nil {
		check(name, false, "cannot write the records")
		return
	}
	blob := core.disc_path(dir, .Learned, context.temp_allocator)
	key := core.disc_path(dir, .Learned_Key, context.temp_allocator)
	log_path := core.disc_path(dir, .Compat_Log, context.temp_allocator)
	id := disc_id(name, path)
	// The compile's own line; a child loading the blob prints
	// "learned: <n> functions from <path>".
	compiled :: "records (not compiled:"

	os.set_env(PLAY_TEST_CHILD, "learned")
	out, errs, ok := run_compat(name, {path, fmt.tprint(FRAMES)})
	os.unset_env(PLAY_TEST_CHILD)
	row, found := compat_row(compat_rows(name), id)
	what := fmt.tprintf("fake child: %v\nstdout:\n%s\nstderr:\n%s", row, out, errs)
	check(name, ok && found && row[.Fatal] == "fake child: learned blob stored", what)
	check(name, strings.contains(errs, compiled), what)
	compact, _ := os.read_entire_file(records, context.temp_allocator)
	check(name, string(compact) == string(rec[:]), "the records not compacted")
	before, serr := os.stat(records, context.temp_allocator)
	check(name, serr == nil, fmt.tprintf("cannot stat %s: %v", records, serr))

	// The real child.
	_ = os.remove(blob)
	_ = os.remove(key)
	out, errs, ok = run_compat(name, {path, fmt.tprint(FRAMES)})
	row, found = compat_row(compat_rows(name), id)
	log, _ := os.read_entire_file(log_path, context.temp_allocator)
	what = fmt.tprintf("real child: %v\nstderr:\n%s\ncompat.log:\n%s", row, errs, log)
	check(name, ok && found && row[.Result] == "stalled" && row[.Native] == "yes" && row[.Learned] == "yes", what)
	check(name, strings.contains(errs, compiled) && !strings.contains(string(log), compiled), what)
	check(name, strings.contains(string(log), "learned: 1 functions from"), what)
	check(name, !strings.contains(string(log), "play: no learned code"), what)
	b, _ := os.read_entire_file(blob, context.temp_allocator)
	check(name, core.blob_valid(b) && os.exists(key), "no blob after the real child")
	after, aerr := os.stat(records, context.temp_allocator)
	check(name, aerr == nil && serr == nil && after.modification_time == before.modification_time, "the compacted records rewritten")

	// A compile that fails: its output's path is a directory.
	_ = os.remove(blob)
	_ = os.remove(key)
	in_way := strings.concatenate({blob, ".compile"}, context.temp_allocator)
	in_way_file, _ := filepath.join({in_way, "in the way"}, context.temp_allocator)
	if os.make_directory(in_way) != nil || os.write_entire_file(in_way_file, "") != nil {
		check(name, false, "cannot block the compile")
		return
	}
	out, errs, ok = run_compat(name, {path, fmt.tprint(FRAMES)})
	_ = os.remove_all(in_way)
	row, found = compat_row(compat_rows(name), id)
	log, _ = os.read_entire_file(log_path, context.temp_allocator)
	what = fmt.tprintf("failed compile: %v\nstderr:\n%s\ncompat.log:\n%s", row, errs, log)
	check(name, ok && found && row[.Result] == "stalled" && row[.Learned] == "no", what)
	check(name, strings.contains(errs, "play: no learned code (the compile failed"), what)
	check(name, strings.contains(string(log), "play: no learned code (not compiled in the compat run)"), what)
	check(name, !strings.contains(string(log), "learned:"), what)
	check(name, !os.exists(blob) && !os.exists(key), "a blob from the failed compile")

	// A compile that hangs, stopped after COMPAT_BOOT_FACTOR (5) times a
	// 1 s COMPAT_WAIT. The fake compile sleeps 60 s: a run that did not
	// stop it takes that long, and one left running is killed here.
	pid_path, _ := filepath.join({dir, HANG_PID}, context.temp_allocator)
	_ = os.remove(pid_path)
	defer kill_fake_compile(pid_path)
	os.set_env(core.env_name("COMPAT_WAIT"), "1")
	os.set_env(PLAY_TEST_CHILD, "hang")
	start := time.tick_now()
	out, errs, ok = run_compat(name, {path, fmt.tprint(FRAMES)})
	took := time.duration_seconds(time.tick_since(start))
	os.unset_env(PLAY_TEST_CHILD)
	os.unset_env(core.env_name("COMPAT_WAIT"))
	row, found = compat_row(compat_rows(name), id)
	what = fmt.tprintf("hung compile: %.1f s %v\nstdout:\n%s\nstderr:\n%s", took, row, out, errs)
	check(name, ok && found && row[.Fatal] == "fake child: learned blob missing", what)
	check(name, os.exists(pid_path), what)
	check(name, took >= 5 && took < 15, what)
	check(name, strings.contains(errs, "play: no learned code (the compile took over 5 s, stopped)"), what)
	check(name, !os.exists(blob) && !os.exists(key) && !os.exists(in_way), "a blob from the hung compile")
	data, _ := core.data_dir(context.temp_allocator)
	tsv, _ := filepath.join({data, "compat.tsv"}, context.temp_allocator)
	_ = os.remove(tsv)
}

// play --compat on a directory, then twice on its looping disc.
@(private = "file")
test_compat :: proc() {
	name := "compat"
	dir, _ := filepath.join({tmp, "compat"}, context.temp_allocator)
	if os.make_directory(dir) != nil {
		check(name, false, "cannot make the disc directory")
		return
	}
	Fixture :: struct {
		file:   string,
		img:    []u8,
		system: string,
		result: string,
		status: string,
		unimpl: string,
		entry:  string, // in the row's entries, with interp_insns > 0
		log:    string, // in compat.log
		fatal:  string, // of a stalled row
	}
	fixtures := [?]Fixture {
		{"loop.iso", cnf_disc(), "ps1", "stalled", "1", "", "", "", "stalled: no picture shown"},
		// li t1, 0xff; jal 0xa0; nop; b .; nop: BIOS A(ffh), then loop.
		{"stub.iso", cnf_disc("", 0x240900ff, 0x0c000028, 0, 0x1000ffff, 0), "ps1", "stalled", "1", "BIOS A(ffh)=1", "", "", "stalled: no picture shown"},
		// Opcode 0x3f is reserved.
		{"fatal.iso", cnf_disc("", 0xfc000000), "ps1", "fatal", "1", "", "", "", ""},
		{"ps2_loop.iso", ps2_disc(), "ps2", "stalled", "1", "", "", "", "stalled: no picture shown"},
		// li v1, 12; syscall; b .; nop: Interrupt2Iop, which only the retail ROM
		// has (checked below), then loop. compat.log says where it was made.
		{"ps2_stub.iso", ps2_disc(0x2403000c, 0x0000000c, 0x1000ffff, 0), "ps2", "stalled", "1", "syscall 12=1", "", "\"pc\":\"00100004\",\"ra\":\"", "stalled: no picture shown"},
		// Opcode 0x3b is not an EE instruction.
		{"ps2_fatal.iso", ps2_disc(0xec000000), "ps2", "fatal", "1", "", "", "", ""},
		{"loadexec.iso", loadexec_disc(), "ps1", "stalled", "1", "", "80010100:", "", "stalled: no picture shown"},
		{"loadexec_missing.iso", loadexec_missing_disc(), "ps1", "stalled", "1", "", "", "running the boot executable again", "stalled: no picture shown"},
		{"load_exec.iso", load_exec_disc(), "ps1", "stalled", "1", "", "80020000:", "", "stalled: no picture shown"},
		{"ps2_loadexec.iso", ps2_loadexec_disc(), "ps2", "stalled", "1", "", "00100040:", "kernel: LoadExecPS2", "stalled: no picture shown"},
		{"ps2_loadexec_missing.iso", ps2_loadexec_disc("cdrom0:\\DATA\\NONE.ELF;1"), "ps2", "fatal", "1", "", "", "LoadExecPS2: no ELF", ""},
		{"ps2_execps2.iso", ps2_execps2_disc(), "ps2", "stalled", "1", "", "00100000:", "differs from the recompiled program; interpreting", "stalled: no picture shown"},
		// GP1(03000000) turns the display on, then a word in RAM counts up.
		{"show.iso", cnf_disc("", ..PS1_SHOW[:]), "ps1", "ok", "0", "", "", "", ""},
		// The display on, then b .: a picture, and RAM still.
		{"still.iso", cnf_disc("", ..PS1_STILL[:]), "ps1", "stalled", "1", "", "", "", fmt.tprintf("stalled: main RAM unchanged f%d-f%d", FRAMES / 2, FRAMES)},
		// A picture drawn, PMODE 1 turns read circuit 1 on, then a word in
		// RAM counts up.
		{"ps2_show.iso", ps2_show_disc(), "ps2", "ok", "0", "", "", "", ""},
		// The same with nothing drawn.
		{"ps2_dark.iso", ps2_disc(..PS2_DARK[:]), "ps2", "stalled", "1", "", "", "", "stalled: nothing drawn"},
		{"ps2_sleep.iso", ps2_disc(..PS2_SLEEP[:]), "ps2", "stalled", "1", "", "", "", "stalled: nothing drawn"},
	}
	// ps2_stub needs a syscall the HLE lacks; one the kernel implements
	// stubs nothing.
	check(name, kernel.ROM_ONLY_SYSCALLS[12] == "Interrupt2Iop", "syscall 12 is no longer one only the retail ROM has")
	ids: [len(fixtures)]string
	for f, k in fixtures {
		path, _ := filepath.join({dir, f.file}, context.temp_allocator)
		if os.write_entire_file(path, f.img) != nil {
			check(name, false, fmt.tprintf("cannot write %s", path))
			return
		}
		ids[k] = disc_id(name, path)
	}
	loop, _ := filepath.join({dir, "loop.iso"}, context.temp_allocator)
	junk, _ := filepath.join({dir, "notadisc.bin"}, context.temp_allocator)
	if os.write_entire_file(junk, make([]u8, 64 * 1024, context.temp_allocator)) != nil {
		check(name, false, "cannot write the file that is not a disc")
		return
	}

	// A compat.tsv from before the shown column keeps its rows.
	cols := play.COLUMNS
	old := slice.enumerated_array(&cols)[:int(play.Column.Shown)]
	data, _ := core.data_dir()
	tsv, _ := filepath.join({data, "compat.tsv"}, context.temp_allocator)
	old_row := strings.repeat("\tx", len(old) - 1, context.temp_allocator)
	old_text := strings.concatenate({strings.join(old, "\t", context.temp_allocator), "\nOLD", old_row, "\n"}, context.temp_allocator)
	if os.write_entire_file(tsv, transmute([]u8)old_text) != nil {
		check(name, false, fmt.tprintf("cannot write %s", tsv))
		return
	}

	out, errs, ok := run_compat(name, {dir, fmt.tprint(FRAMES)})
	rows := compat_rows(name)
	if row, found := compat_row(rows, "OLD"); found {
		check(name, row[.When] == "x" && row[.Shown] == "" && row[.Idle_Share] == "" && row[.Lit] == "", fmt.tprintf("old row: %v", row))
	} else {
		check(name, false, "the old compat.tsv's row is gone")
	}
	check(name, ok, fmt.tprintf("status, stdout:\n%s\nstderr:\n%s", out, errs))
	check(name, strings.count(out, "\n") == len(fixtures), fmt.tprintf("stdout:\n%s", out))
	check(name, len(rows) == len(fixtures) + 1, fmt.tprintf("%d rows, want %d", len(rows), len(fixtures) + 1))
	first_when: string
	for f, k in fixtures {
		row, found := compat_row(rows, ids[k])
		if !found {
			check(name, false, fmt.tprintf("no row for %s", f.file))
			continue
		}
		what := fmt.tprintf("%s: %v", f.file, row)
		check(name, row[.Result] == f.result && row[.Status] == f.status, what)
		check(name, row[.Unimplemented] == f.unimpl, what)
		check(name, row[.System] == f.system && row[.Frames_Wanted] == fmt.tprint(FRAMES), what)
		check(name, row[.Vmode] == (f.system == "ps2" ? "NTSC" : ""), what)
		check(name, row[.Native] == "yes" && row[.Build] == "test", what)
		if f.entry != "" {
			check(name, strings.contains(row[.Entries], f.entry) && row[.Interp_Insns] != "0", what)
		}
		switch f.result {
		case "ok":
			check(name, row[.Frames] == fmt.tprint(FRAMES) && row[.Fatal] == "" && row[.Shown] != "0", what)
			check(name, row[.Lit] != "0", what)
		case "stalled":
			check(name, row[.Frames] == fmt.tprint(FRAMES) && row[.Fatal] == f.fatal, what)
			check(name, (row[.Shown] == "0") == (f.fatal == "stalled: no picture shown"), what)
			check(name, f.fatal != "stalled: nothing drawn" || row[.Lit] == "0", what)
		case:
			check(name, row[.Fatal] != "", what)
		}
		if f.result != "fatal" {
			idle, has_idle := strconv.parse_f64(row[.Idle_Share])
			check(name, has_idle && (idle > 0.95) == (f.file == "ps2_sleep.iso") && (f.system == "ps2" || idle == 0), what)
			check(name, (row[.Lit] != "") == (f.system == "ps2"), what)
		}
		if ddir, has := core.disc_dir(ids[k], context.temp_allocator); has {
			log, err := os.read_entire_file(core.disc_path(ddir, .Compat_Log, context.temp_allocator), context.temp_allocator)
			check(name, err == nil && len(log) > 0, fmt.tprintf("%s: the child's output is not in compat.log (%v)", f.file, err))
			check(name, strings.contains(string(log), f.log), fmt.tprintf("%s: %q not in compat.log", f.file, f.log))
			// The last vblank's picture, when the display was on, as the
			// launcher's thumbnail.
			thumb := core.thumb_load(core.disc_path(ddir, .Thumb, context.temp_allocator), context.temp_allocator)
			check(name, (thumb != nil) == (f.result != "fatal" && row[.Shown] != "0"), fmt.tprintf("%s: thumb.ppm %v, shown %s", f.file, thumb != nil, row[.Shown]))
			if f.file == "ps2_show.iso" {
				check(name, thumb != nil && slice.any_of_proc(thumb, proc(b: u8) -> bool {return b != 0}), "ps2_show.iso: a black thumbnail")
			}
		}
		if k == 0 {
			first_when = row[.When]
		}
	}

	// When is to the second (play/compat.odin), and the fixtures can all run
	// within one: wait for the next second, so the rerun's row differs.
	for {
		now, _ := time.time_to_rfc3339(time.now(), 0, false, context.temp_allocator)
		if now != first_when {break}
		time.sleep(20 * time.Millisecond)
	}
	out, errs, ok = run_compat(name, {loop, fmt.tprint(FRAMES)})
	rows = compat_rows(name)
	check(name, ok && len(rows) == len(fixtures) + 1, fmt.tprintf("rerun: %d rows, stdout:\n%s\nstderr:\n%s", len(rows), out, errs))
	if row, found := compat_row(rows, ids[0]); found {
		check(name, row[.Result] == "stalled" && row[.When] != first_when, fmt.tprintf("rerun: %v", row))
	} else {
		check(name, false, "rerun: no row")
	}
	if ddir, has := core.disc_dir(ids[0], context.temp_allocator); has {
		b, err := os.read_entire_file(core.disc_path(ddir, .Compat_Progress, context.temp_allocator), context.temp_allocator)
		check(name, err == nil && len(b) == 8 && endian.unchecked_get_u64le(b) == 1, fmt.tprintf("rerun: compat.progress %v %v", b, err))
	}

	// Fake children, timed by the parent's progress windows.
	os.set_env(core.env_name("COMPAT_WAIT"), "1")
	Wait_Case :: struct {
		mode, result: string,
		// Bounds of the row's wall_s.
		lo, hi:       f64,
	}
	for c in ([]Wait_Case{{"stuck", "hang", 1, 4}, {"boot", "hang", 5, 8}, {"slow", "crash", 6.5, 10}}) {
		os.set_env(PLAY_TEST_CHILD, c.mode)
		out, errs, ok = run_compat(name, {loop})
		os.unset_env(PLAY_TEST_CHILD)
		rows = compat_rows(name)
		what := fmt.tprintf("%s child: stdout:\n%s\nstderr:\n%s", c.mode, out, errs)
		row, found := compat_row(rows, ids[0])
		check(name, ok && found, what)
		wall, has_wall := strconv.parse_f64(row[.Wall_S])
		what = fmt.tprintf("%s child: %v", c.mode, row)
		check(name, row[.Result] == c.result && has_wall && wall >= c.lo && wall < c.hi, what)
		check(name, row[.Status] == ("" if c.result == "hang" else "0"), what)
		check(name, c.result == "hang" ? row[.Fatal] == "" : row[.Fatal] == "fake child: done", what)
	}
	os.unset_env(core.env_name("COMPAT_WAIT"))
}

// fake_child's "orphan" pid file, in the disc directory.
@(private = "file")
ORPHAN_PID :: "orphan.pid"

// How soon an orphaned compat child must end.
@(private = "file")
ORPHAN_WITHIN :: 2 * time.Second

test_orphan :: proc() {
	name := "orphan"
	self, serr := os.get_executable_path(context.temp_allocator)
	if serr != nil {
		check(name, false, fmt.tprintf("cannot run play: %v", serr))
		return
	}
	// A disc id of its own: no other test's row or files change.
	path := write(name, labeled(cnf_disc(), "ORPHAN"))
	ddir, has := core.disc_dir(disc_id(name, path), context.temp_allocator)
	if !has {
		check(name, false, "no disc directory")
		return
	}
	pid_path, _ := filepath.join({ddir, ORPHAN_PID}, context.temp_allocator)
	os.set_env(PLAY_TEST_CHILD, "orphan")
	defer os.unset_env(PLAY_TEST_CHILD)
	for how in STOPS {
		what := fmt.tprintf("%v", how)
		_ = os.remove(pid_path)
		parent, err := os.process_start({command = {self, "--compat", path}})
		if err != nil {
			check(name, false, fmt.tprintf("%s: cannot run play: %v", what, err))
			return
		}
		// The child's pid, once it has started watching.
		child := 0
		for _ in 0 ..< 300 {
			if text, rerr := os.read_entire_file(pid_path, context.temp_allocator); rerr == nil {
				if pid, ok := strconv.parse_int(string(text), 10); ok {
					child = pid
					break
				}
			}
			time.sleep(100 * time.Millisecond)
		}
		check(name, child != 0, fmt.tprintf("%s: the child wrote no pid", what))
		check(name, stop(parent, how), fmt.tprintf("%s: cannot stop the parent", what))
		_, _ = os.process_wait(parent)
		if child == 0 {
			continue
		}
		start := time.tick_now()
		for alive(child) && time.tick_since(start) < ORPHAN_WITHIN {
			time.sleep(50 * time.Millisecond)
		}
		gone := !alive(child)
		check(name, gone, fmt.tprintf("%s: the child still runs %v after its parent ended", what, ORPHAN_WITHIN))
		if !gone {
			kill_fake_compile(pid_path)
		}
	}
}

// Presents test_quit writes a picture of, from 1: it sends SIGTERM once
// picture QUIT_AFTER is written, and the run must quit before the last one.
@(private = "file")
QUIT_PICTURES :: 600
@(private = "file")
QUIT_AFTER :: 10

// GP1(03000000), the display on; GP0(02ffffff), (0, 0), (320 x 240): VRAM's
// top left filled white; then the count as PS1_SHOW's.
@(private = "file")
PS1_FILL := [?]u32 {
	0x3c081f80, 0x3c090300, 0xad091814, 0x3c0902ff, 0x3529ffff, 0xad091810, 0xad001810, 0x3c0900f0,
	0x35290140, 0xad091810, 0x3c0a8002, 0x8d4b0000, 0, 0x256b0001, 0xad4b0000, 0x1000fffb, 0,
}

test_quit :: proc() {
	name := "quit"
	when ODIN_OS == .Windows {
		return
	}
	self, serr := os.get_executable_path(context.temp_allocator)
	if serr != nil {
		check(name, false, fmt.tprintf("cannot run play: %v", serr))
		return
	}
	dir, _ := filepath.join({tmp, "quit"}, context.temp_allocator)
	if os.make_directory(dir) != nil {
		check(name, false, fmt.tprintf("cannot make %s", dir))
		return
	}
	vblanks := make([dynamic]string, context.temp_allocator)
	for v in 1 ..= QUIT_PICTURES {
		append(&vblanks, fmt.tprint(v))
	}
	// A window, not headless and not to FRAMES; SDL's dummy drivers need no
	// display or sound device. SDL 2's dummy video has no accelerated
	// renderer, so there the PS1 window and the PS2 software GS's take the
	// software fallback (play quits when its renderer is not made).
	os.unset_env(core.env_name("HEADLESS"))
	os.unset_env(core.env_name("FRAMES"))
	os.set_env("SDL_VIDEODRIVER", "dummy")
	os.set_env("SDL_AUDIODRIVER", "dummy")
	defer {
		os.set_env(core.env_name("HEADLESS"), "1")
		os.set_env(core.env_name("FRAMES"), fmt.tprint(FRAMES))
		os.unset_env("SDL_VIDEODRIVER")
		os.unset_env("SDL_AUDIODRIVER")
	}
	// PS2: SHOT pictures (shot_<vblank>.ppm); PS1: DUMP's (frame_<present,
	// 5 digits>.ppm), written as the frame is presented.
	cases := [?]struct {
		file, setting, value, picture: string,
		image:                         []u8,
	} {
		{"ps2_show.iso", "SHOT", strings.join(vblanks[:], ",", context.temp_allocator), "shot_%d.ppm", ps2_show_disc()},
		{"fill.iso", "DUMP", dir, "frame_%05d.ppm", cnf_disc("", ..PS1_FILL[:])},
	}
	for c in cases {
		what := c.file
		iso, _ := filepath.join({dir, c.file}, context.temp_allocator)
		log, _ := filepath.join({dir, strings.concatenate({c.file, ".log"}, context.temp_allocator)}, context.temp_allocator)
		if os.write_entire_file(iso, c.image) != nil {
			check(name, false, fmt.tprintf("%s: cannot write it", what))
			continue
		}
		id := disc_id(name, iso)
		ddir, has_dir := core.disc_dir(id, context.temp_allocator)
		if !has_dir {
			check(name, false, fmt.tprintf("%s: no disc directory", what))
			continue
		}
		// An earlier run of the disc (test_compat's) may have left one.
		thumb_path := core.disc_path(ddir, .Thumb, context.temp_allocator)
		_ = os.remove(thumb_path)
		picture :: proc(dir, format: string, v: int) -> string {
			path, _ := filepath.join({dir, fmt.tprintf(format, v)}, context.temp_allocator)
			return path
		}
		out, ferr := os.create(log)
		if ferr != nil {
			check(name, false, fmt.tprintf("%s: cannot make %s: %v", what, log, ferr))
			continue
		}
		os.set_env(core.env_name(c.setting), c.value)
		p, perr := os.process_start({command = {self, iso}, working_dir = dir, stdout = out, stderr = out})
		os.unset_env(core.env_name(c.setting))
		os.close(out)
		if perr != nil {
			check(name, false, fmt.tprintf("%s: cannot run play: %v", what, perr))
			continue
		}
		// Stops at once if play exits before the picture (a timeout of 0
		// only polls).
		start := time.tick_now()
		state, werr := os.process_wait(p, 0)
		for werr == os.General_Error.Timeout && !os.exists(picture(dir, c.picture, QUIT_AFTER)) && time.tick_since(start) < 60 * time.Second {
			time.sleep(20 * time.Millisecond)
			state, werr = os.process_wait(p, 0)
		}
		if werr != os.General_Error.Timeout {
			text, _ := os.read_entire_file(log, context.temp_allocator)
			check(name, false, fmt.tprintf("%s: play quit by itself before picture %d: %v %v, its output: %s", what, QUIT_AFTER, werr, state, text))
			continue
		}
		check(name, os.exists(picture(dir, c.picture, QUIT_AFTER)), fmt.tprintf("%s: no picture %d within 60 s", what, QUIT_AFTER))
		check(name, sigterm(p.pid), fmt.tprintf("%s: cannot send SIGTERM", what))
		state, werr = os.process_wait(p, 30 * time.Second)
		if werr != nil {
			_ = os.process_kill(p)
			_, _ = os.process_wait(p)
		}
		text, _ := os.read_entire_file(log, context.temp_allocator)
		check(name, werr == nil && state.exited && state.exit_code == 0, fmt.tprintf("%s: play %v %v, its output: %s", what, werr, state, text))
		// The picture of the last present before the quit: the last one
		// shown.
		last := 0
		for v in 1 ..= QUIT_PICTURES {
			if os.exists(picture(dir, c.picture, v)) {last = v}
		}
		check(name, last >= QUIT_AFTER && last < QUIT_PICTURES, fmt.tprintf("%s: last picture %d", what, last))
		data, _ := os.read_entire_file(picture(dir, c.picture, last), context.temp_allocator)
		w, h, rgb, ok := core.ppm_parse(data)
		if !ok {
			check(name, false, fmt.tprintf("%s: picture %d unread", what, last))
			continue
		}
		px := make([]u32, w * h, context.temp_allocator)
		for &v, i in px {
			v = u32(rgb[i * 3]) << 16 | u32(rgb[i * 3 + 1]) << 8 | u32(rgb[i * 3 + 2])
		}
		want := core.thumb_make(px, w, w, h, .Xrgb)
		thumb := core.thumb_load(thumb_path, context.temp_allocator)
		check(name, thumb != nil && slice.equal(thumb, want), fmt.tprintf("%s: thumb.ppm %v, not picture %d shrunk", what, thumb != nil, last))
		check(name, slice.any_of_proc(want, proc(b: u8) -> bool {return b != 0}), fmt.tprintf("%s: picture %d is black", what, last))
	}
}

// The disc's id; "" on a failure.
@(private = "file")
disc_id :: proc(name, path: string) -> string {
	d, ok := disc.open(path, context.temp_allocator)
	if !ok {
		check(name, false, fmt.tprintf("%s does not open", path))
		return ""
	}
	defer disc.close(&d)
	id, has_id := disc.id(&d, context.temp_allocator)
	check(name, has_id, fmt.tprintf("%s has no id", path))
	return id
}

// Kill the fake compile whose pid is in the file at path, if it still runs.
@(private = "file")
kill_fake_compile :: proc(path: string) {
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return
	}
	pid, ok := strconv.parse_int(string(text), 10)
	if !ok {
		return
	}
	// One already reaped is not found.
	if p, perr := os.process_open(pid); perr == nil {
		_ = os.process_kill(p)
		_, _ = os.process_wait(p)
	}
}

// Run play --compat with args: stdout, stderr, and whether it ended with
// status 0.
@(private = "file")
run_compat :: proc(name: string, args: []string) -> (out, errs: string, ok: bool) {
	self, err := os.get_executable_path(context.temp_allocator)
	if err != nil {
		check(name, false, fmt.tprintf("cannot run play: %v", err))
		return
	}
	command := make([dynamic]string, context.temp_allocator)
	append(&command, self, "--compat")
	append(&command, ..args)
	state: os.Process_State
	o, e: []u8
	state, o, e, err = capture.exec({command = command[:]}, context.temp_allocator)
	if err != nil {
		check(name, false, fmt.tprintf("cannot run play: %v", err))
		return
	}
	return string(o), string(e), state.exited && state.exit_code == 0
}

// compat.tsv's rows, after checking its header.
@(private = "file")
compat_rows :: proc(name: string) -> []play.Row {
	data, _ := core.data_dir()
	path, _ := filepath.join({data, "compat.tsv"}, context.temp_allocator)
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		check(name, false, fmt.tprintf("cannot read %s: %v", path, err))
		return nil
	}
	cols := play.COLUMNS
	rest := string(text)
	header, _ := strings.split_lines_iterator(&rest)
	check(name, header == strings.join(slice.enumerated_array(&cols), "\t", context.temp_allocator), fmt.tprintf("header %q", header))
	rows := make([dynamic]play.Row, context.temp_allocator)
	for line in strings.split_lines_iterator(&rest) {
		fields := strings.split(line, "\t", context.temp_allocator)
		if len(fields) != len(play.Column) {
			check(name, false, fmt.tprintf("row %q", line))
			continue
		}
		row: play.Row
		for &f, c in row {
			f = fields[int(c)]
		}
		append(&rows, row)
	}
	return rows[:]
}

@(private = "file")
compat_row :: proc(rows: []play.Row, id: string) -> (play.Row, bool) {
	for r in rows {
		if r[.Id] == id {
			return r, true
		}
	}
	return {}, false
}

// MIPS encodings for the hand-built executables.
@(private = "file")
V0 :: 2
@(private = "file")
V1 :: 3
@(private = "file")
A0 :: 4
@(private = "file")
A1 :: 5
@(private = "file")
A2 :: 6
@(private = "file")
A3 :: 7
@(private = "file")
T0 :: 8
@(private = "file")
T1 :: 9
@(private = "file")
T2 :: 10
@(private = "file")
S0 :: 16
@(private = "file")
S1 :: 17
@(private = "file")
S2 :: 18
@(private = "file")
GP :: 28
@(private = "file")
SP :: 29
@(private = "file")
NOP :: 0
@(private = "file")
LOOP :: 0x1000ffff // b .
@(private = "file")
RESERVED :: 0xfc000000 // opcode 0x3f
@(private = "file")
JAL_A0 :: 0x0c000028
@(private = "file")
JR_RA :: 0x03e00008
@(private = "file")
SYSCALL :: 0x0000000c
@(private = "file")
EE_BAD :: 0xec000000 // opcode 0x3b, no EE instruction

@(private = "file")
lui :: proc(rt, imm: u32) -> u32 {return 0x3c000000 | rt << 16 | imm}
@(private = "file")
ori :: proc(rt, rs, imm: u32) -> u32 {return 0x34000000 | rs << 21 | rt << 16 | imm}
@(private = "file")
li :: proc(rt, imm: u32) -> u32 {return 0x24000000 | rt << 16 | imm}
@(private = "file")
lw :: proc(rt, off, base: u32) -> u32 {return 0x8c000000 | base << 21 | rt << 16 | off}
@(private = "file")
sw :: proc(rt, off, base: u32) -> u32 {return 0xac000000 | base << 21 | rt << 16 | off}
@(private = "file")
move :: proc(rd, rs: u32) -> u32 {return rs << 21 | rd << 11 | 0x21}
// Branches to the instruction `to` words after the one after the branch.
@(private = "file")
beq :: proc(rs, rt, to: u32) -> u32 {return 0x10000000 | rs << 21 | rt << 16 | to}
@(private = "file")
bne :: proc(rs, rt, to: u32) -> u32 {return 0x14000000 | rs << 21 | rt << 16 | to}
@(private = "file")
jal :: proc(to: u32) -> u32 {return 0x0c000000 | (to >> 2) & 0x3ffffff}
// rt = the 32-bit value.
@(private = "file")
la :: proc(rt, v: u32) -> [2]u32 {return {lui(rt, v >> 16), ori(rt, rt, v & 0xffff)}}

// The launcher under a DATA of its own, with a PS1 and a PS2 disc: moving
// stays within the list; Ok runs a disc; the settings screen cycles only the
// values the runtime reads and saves them to the disc's settings.tsv (the
// file gone when all are unset), refuses one the environment sets and shows
// it locked; Tab/X switches it to all discs' settings, saved to the global
// file, which a disc's own value overrides; a clear takes the row out of
// the scope's file and writes nothing when the file has no such row; the
// picture has the selection bar and the thumbnail, and a
// point maps to its row; Export (X, or Y on the list) asks for an export
// and launcher_export writes one under a free name; a missing disc will not
// run or export and can be removed; a
// dropped disc or directory joins the library, a duplicate or a non-disc
// does not.
// run_disc runs a disc to FRAMES with its stderr in play.log, and reports a
// failed run's last stderr line.
test_launcher :: proc() {
	name := "launcher"
	data, _ := filepath.join({tmp, "launcher_data"}, context.temp_allocator)
	dir, _ := filepath.join({tmp, "launcher"}, context.temp_allocator)
	old_data, old_sw, old_gpu := core.env("DATA"), core.env("SW"), core.env("GPU")
	os.set_env(core.env_name("DATA"), data)
	os.unset_env(core.env_name("SW"))
	os.unset_env(core.env_name("GPU"))
	defer {
		os.set_env(core.env_name("DATA"), old_data)
		os.set_env(core.env_name("SW"), old_sw)
		os.set_env(core.env_name("GPU"), old_gpu)
	}
	if os.make_directory(dir) != nil {
		check(name, false, "cannot make the launcher directory")
		return
	}
	a, _ := filepath.join({dir, "a.iso"}, context.temp_allocator)
	b, _ := filepath.join({dir, "b.iso"}, context.temp_allocator)
	if os.write_entire_file(a, labeled(cnf_disc(), "DISC A")) != nil || os.write_entire_file(b, ps2_disc()) != nil {
		check(name, false, "cannot write the discs")
		return
	}
	// The library keeps a path with its symlinks resolved (a macOS temp
	// directory is under /var).
	a_real, _ := filepath.abs(a, context.temp_allocator)
	b_real, _ := filepath.abs(b, context.temp_allocator)
	_, _, added := play.library_add(dir)
	l: play.Launcher
	defer play.launcher_destroy(&l)
	if !added || !play.launcher_init(&l) || len(l.discs) != 2 {
		check(name, false, fmt.tprintf("library of %d", len(l.discs)))
		return
	}
	W, H :: 480, 360
	play.launcher_resize(&l, W, H)
	lo := l.layout
	check(name, lo.scale == 1 && lo.rows > 2, fmt.tprint("layout:", lo))
	play.launcher_resize(&l, 2 * W + 7, 3 * H)
	check(name, l.layout.scale == 2, fmt.tprint("scale at 967 x 1080:", l.layout.scale))
	// A phone (Pixel 8 Pro, 360 dpi): a glyph about 2.5 mm high (at least
	// 1.8 once whole scales and the value column have their say), the grid
	// in fewer columns in portrait, every item inside the picture.
	for c in ([?][3]int{{1008, 2244, 360}, {2244, 1008, 360}, {720, 1280, 320}}) {
		play.launcher_resize(&l, c[0], c[1], f32(c[2]))
		p := l.layout
		right := p.grid_x + (p.cols - 1) * p.pitch + p.block
		bottom := p.list_y + (p.grid_rows - 1) * p.row_pitch + p.block
		ok := p.scale * 8 * 254 >= c[2] * 18 && right <= c[0] - p.margin && bottom <= p.footer_y && play.launcher_value_chars(&l) >= 8
		check(name, ok, fmt.tprint("phone layout at", c, p, play.launcher_value_chars(&l)))
	}
	check(name, play.launcher_scale(1008, 2244, 360) == 4 && play.launcher_scale(1008, 2244, 0) == 2, "phone scale")
	// A narrow footer drops whole hints, never half of one, buttons counted:
	// keyboard play 11 cells (Enter keycap 6), settings 13, export 9, page
	// 15; a pad's 7, 11, 9, 11.
	{
		hb, sb: [8]play.Hint
		all := play.list_hints({}, 1, hb[:])
		kb := play.hints_for(all, .Keyboard, sb[:])
		n1, c1 := play.hints_fit(kb, .Keyboard, 26)
		n2, _ := play.hints_fit(kb, .Keyboard, 25)
		n3, c3 := play.hints_fit(kb, .Keyboard, 5)
		n4, c4 := play.hints_fit(kb, .Keyboard, 100)
		check(name, len(kb) == 4 && n1 == 2 && c1 == 26 && n2 == 1 && n3 == 1 && c3 == 11 && n4 == 4 && c4 == 54, fmt.tprint("footer hints fit", len(kb), n1, c1, n2, n3, c3, n4, c4))
		pb := play.hints_for(all, .PlayStation, sb[:])
		np, cp := play.hints_fit(pb, .PlayStation, 100)
		check(name, np == 4 && cp == 44, fmt.tprint("footer pad hints fit", np, cp))
		// A missing disc: remove alone (Del, and Y on a pad), and page.
		gone := play.list_hints({missing = true}, 2, hb[:])
		check(name, len(gone) == 3 && gone[0].label == "disc" && gone[1].label == "remove" && gone[1].pad[0] == .Pad_Y, fmt.tprint("missing disc hints", gone))
		// A present document disc: Delete removes it, Y exports, so the pad
		// shows no remove.
		doc: play.Library_Disc
		doc.info[.Path] = play.DOCUMENT_SCHEME + "x"
		dh := play.list_hints(doc, 1, hb[:])
		check(name, len(play.hints_for(dh, .Keyboard, sb[:])) == 5 && len(play.hints_for(dh, .Xbox, sb[:])) == 4, "document disc hints")
	}
	play.launcher_resize(&l, W, H)

	step :: proc(l: ^play.Launcher, a: play.Action) -> play.Command {return play.launcher_step(l, a)}
	_ = step(&l, .Down)
	_ = step(&l, .Page_Down)
	check(name, l.game == 1 && l.sel == 1, fmt.tprint("down past the end:", l.game, l.sel))
	_ = step(&l, .Page_Up)
	check(name, l.game == 0 && l.sel == 0, fmt.tprint("page up:", l.game, l.sel))
	check(name, step(&l, .Ok) == .Launch && step(&l, .Quit) == .Quit, "ok, quit")

	// PS1 settings: GPU vk, sw, unset; the file holds only what is set.
	a_dir, _ := core.disc_dir(l.discs[0].id, context.temp_allocator)
	a_set := core.disc_path(a_dir, .Settings, context.temp_allocator)
	saved :: proc(path: string) -> string {
		text, _ := os.read_entire_file(path, context.temp_allocator)
		return string(text)
	}
	_ = step(&l, .Menu)
	check(name, l.screen == .Settings && len(play.launcher_choices(&l)) == 2, "ps1 settings screen")
	_ = step(&l, .Right)
	check(name, saved(a_set) == "GPU\tvk\n", fmt.tprintf("GPU vk: %q", saved(a_set)))
	_ = step(&l, .Ok)
	check(name, saved(a_set) == "GPU\tsw\n", fmt.tprintf("GPU sw: %q", saved(a_set)))
	_ = step(&l, .Right)
	check(name, !os.exists(a_set) && l.settings.set == {}, "GPU unset leaves no file")
	_ = step(&l, .Left)
	check(name, saved(a_set) == "GPU\tsw\n", fmt.tprintf("GPU back to sw: %q", saved(a_set)))
	// Set in the environment, even to "": locked. Windows has no empty
	// variable (setting one to "" removes it), so there it is "1".
	os.set_env(core.env_name("NATIVE"), "1" when ODIN_OS == .Windows else "")
	_ = step(&l, .Down)
	_ = step(&l, .Right)
	text, locked := play.launcher_setting_text(&l, play.launcher_choices(&l)[1])
	check(name, saved(a_set) == "GPU\tsw\n" && locked && strings.contains(text, core.env_name("NATIVE")), fmt.tprintf("locked: %q %q", text, saved(a_set)))
	check(name, strings.contains(l.toast, core.env_name("NATIVE")), fmt.tprintf("locked toast %q", l.toast))
	os.unset_env(core.env_name("NATIVE"))
	_ = step(&l, .Back)
	check(name, l.screen == .List && l.toast == "", "back to the list")

	// PS2 settings: SCALE steps back from unset to 8.
	_ = step(&l, .Down)
	_ = step(&l, .Menu)
	check(name, len(play.launcher_choices(&l)) == 4, "ps2 settings screen")
	_ = step(&l, .Down)
	_ = step(&l, .Left)
	b_dir, _ := core.disc_dir(l.discs[1].id, context.temp_allocator)
	b_set := core.disc_path(b_dir, .Settings, context.temp_allocator)
	check(name, saved(b_set) == "SCALE\t8\n", "SCALE 8")

	// All discs: Tab/X switches the scope. An edit there writes only the
	// global file; clearing a row a file lacks writes nothing.
	g_set, _ := core.settings_global_path(context.temp_allocator)
	_ = step(&l, .Menu)
	check(name, l.screen == .Settings && l.scope == .Global && l.row == 0 && len(play.launcher_choices(&l)) == len(play.GLOBAL_CHOICES), "all discs screen")
	_ = step(&l, .Down)
	_ = step(&l, .Down)
	_ = step(&l, .Right)
	_ = step(&l, .Right)
	text, _ = play.launcher_setting_text(&l, play.launcher_choices(&l)[2])
	check(name, saved(g_set) == "SCALE\t2\n" && saved(b_set) == "SCALE\t8\n" && text == "2x (all discs)", fmt.tprintf("all discs SCALE 2: %q %q %q", saved(g_set), saved(b_set), text))
	_ = step(&l, .Down)
	_ = step(&l, .Remove)
	check(name, saved(g_set) == "SCALE\t2\n" && l.row == 3 && l.toast != "", fmt.tprintf("clear an unset IRX: %q %d %q", saved(g_set), l.row, l.toast))

	// The disc's own value wins on its screen; cleared, the global one shows;
	// cleared again with no file, none is made.
	_ = step(&l, .Menu)
	check(name, l.scope == .Disc && l.row == 0, "back to the disc's scope")
	_ = step(&l, .Down)
	text, _ = play.launcher_setting_text(&l, play.launcher_choices(&l)[1])
	check(name, text == "8x (this disc)", fmt.tprintf("disc over global: %q", text))
	_ = step(&l, .Remove)
	text, _ = play.launcher_setting_text(&l, play.launcher_choices(&l)[1])
	check(name, !os.exists(b_set) && text == "2x (all discs)", fmt.tprintf("disc cleared: %v %q", os.exists(b_set), text))
	_ = step(&l, .Remove)
	check(name, !os.exists(b_set) && l.toast != "", "clear with no file makes none")

	// Set in the environment: locked on the all discs screen too, neither
	// changed nor cleared. Then cleared there, the default shows.
	os.set_env(core.env_name("SCALE"), "3")
	_ = step(&l, .Menu)
	_ = step(&l, .Down)
	_ = step(&l, .Down)
	_ = step(&l, .Right)
	check(name, saved(g_set) == "SCALE\t2\n" && strings.contains(l.toast, core.env_name("SCALE")), fmt.tprintf("locked change: %q %q", saved(g_set), l.toast))
	_ = step(&l, .Remove)
	text, locked = play.launcher_setting_text(&l, play.launcher_choices(&l)[2])
	check(name, saved(g_set) == "SCALE\t2\n" && strings.contains(l.toast, core.env_name("SCALE")) && locked && text == fmt.tprintf("3x (set by %s)", core.env_name("SCALE")), fmt.tprintf("locked clear: %q %q %q", saved(g_set), l.toast, text))
	os.unset_env(core.env_name("SCALE"))
	_ = step(&l, .Remove)
	text, locked = play.launcher_setting_text(&l, play.launcher_choices(&l)[2])
	check(name, !os.exists(g_set) && text == "default" && !locked, fmt.tprintf("all discs cleared: %v %q", os.exists(g_set), text))
	_ = step(&l, .Back)
	check(name, l.screen == .List, "Esc/B back to the list")

	// The picture: the selected item glowing, its cover in it and nowhere
	// else, a game never played its title; blocks by point. A save state's
	// thumbnail is not a game's picture.
	red := make([]u32, 320 * 240, context.temp_allocator)
	slice.fill(red, 0xff0000)
	core.thumb_path = core.disc_path(b_dir, .Thumb, context.temp_allocator)
	core.thumb_save(red, 320, 320, 240, .Xrgb)
	core.thumb_path = ""
	check(name, play.launcher_reload(&l, b) && l.sel == 1 && l.icons[1].kind == .Case && !l.icons[1].cover, "a thumbnail is no picture")
	play.covers_wait()
	covers, _ := filepath.join({data, "covers"}, context.temp_allocator)
	cover_ppm, _ := filepath.join({covers, fmt.tprintf("%s%s", play.cover_id(l.games[1], l.discs[:]), play.COVER_EXT)}, context.temp_allocator)
	red_rgb := make([]u8, play.COVER_BOX * play.COVER_BOX * 3, context.temp_allocator)
	for i in 0 ..< play.COVER_BOX * play.COVER_BOX {
		red_rgb[3 * i] = 0xff
	}
	_ = os.make_directory_all(covers)
	if os.write_entire_file(cover_ppm, core.ppm_encode(play.COVER_BOX, play.COVER_BOX, red_rgb)) != nil {
		check(name, false, "cannot write the cover")
	}
	check(name, play.launcher_reload(&l, b) && l.sel == 1 && l.icons[1].kind == .Case && l.icons[1].cover, "reload keeps b with its cover")
	px := make([]u32, W * H, context.temp_allocator)
	play.launcher_draw(&l, px)
	lo = l.layout
	b1 := lo.grid_x + lo.pitch
	check(name, l.icons[1].cover && !l.icons[0].cover, fmt.tprint("covers:", l.icons[0].cover, l.icons[1].cover))
	// The selected item glows: above it, lighter than above the one left of
	// it, though the background darkens to the right; no box round it.
	above, beside := px[(lo.list_y - 2) * W + b1 + lo.block / 2], px[(lo.list_y - 2) * W + lo.grid_x + lo.block / 2]
	check(name, above & 0xff > beside & 0xff + 10 && !has_color(px, W, 0, lo.list_y, W, H - lo.list_y, 0x2c4c70), fmt.tprintf("selected item: %6x over %6x", above, beside))
	check(name, px[(lo.list_y + lo.block / 2) * W + b1 + lo.block / 2] == 0xff0000, "the item's cover")
	check(name, has_color(px, W, lo.grid_x, lo.list_y, lo.block, lo.block, 0xffffff), "a game never played: its title")
	// The cover shows only in its item, nowhere larger.
	reds := 0
	for c in px {
		reds += 1 if c == 0xff0000 else 0
	}
	check(name, reds > 0 && reds <= lo.block * lo.block, fmt.tprintf("the cover's %d pixels, a %d item", reds, lo.block))
	check(name, play.launcher_block_at(&l, b1, lo.list_y) == 1 && play.launcher_block_at(&l, lo.grid_x + lo.block, lo.list_y) == -1 && play.launcher_block_at(&l, b1 + lo.pitch, lo.list_y) == -1 && play.launcher_block_at(&l, 0, lo.list_y) == -1 && play.launcher_row_at(&l, lo.margin, lo.list_y) == -1, "block at a point")

	// A title with runes outside ASCII: each such rune one blank cell, the
	// ASCII after it at its rune's cell, in the header's title line at the
	// top right, and the cell past the last rune blank.
	TITLE :: "é中Z-x"
	l.games[l.game].title = TITLE
	play.launcher_draw(&l, px)
	runes := utf8.rune_count_in_string(TITLE)
	cell := core.FONT_GLYPH * lo.scale
	bad := glyph_cells(px, W, W - lo.margin - runes * cell, lo.margin, lo.scale, TITLE)
	check(name, bad == "", fmt.tprint("header title:", bad))
	// A long title: 2 lines cut at a space, a word too long for its line cut
	// where the line ends, a space just past the line ending a full one.
	for c in ([?]struct {
			title, first, rest: string,
			cols:               int,
		}{{"Baldur's Gate Dark Alliance 2", "Baldur's Gate", "Dark Alliance 2", 14}, {"ABCDEFGH", "ABCD", "EFGH", 4}, {"abcd efg", "abcd", "efg", 4}, {" Short ", "Short", "", 9}}) {
		first, rest := play.title_lines(c.title, c.cols)
		check(name, first == c.first && rest == c.rest, fmt.tprintf("title lines of %q: %q %q", c.title, first, rest))
	}

	// Export: Y exports on the list and clears on the settings screen; the
	// disc goes to <root>/<title as a file name>, then to "<name> 2".
	check(name, play.launcher_y(&l) == .Export && step(&l, .Export) == .Export, "export a disc")

	// The action list a long press opens does what the keys do: all discs
	// settings from the list; there, the other scope, then the list again.
	_ = step(&l, .Actions)
	check(name, l.popup == .Actions && len(play.launcher_popup_items(&l)) == len(play.POPUP_LIST), "list action list")
	_ = step(&l, .Down)
	_ = step(&l, .Ok)
	check(name, l.popup == .None && l.screen == .Settings && l.scope == .Global, fmt.tprint("action list: all discs:", l.popup, l.screen, l.scope))
	_ = step(&l, .Actions)
	check(name, len(play.launcher_popup_items(&l)) == len(play.POPUP_SETTINGS), "settings action list")
	_ = step(&l, .Down)
	_ = step(&l, .Ok)
	check(name, l.screen == .Settings && l.scope == .Disc, "action list: this disc")
	_ = step(&l, .Actions)
	_ = step(&l, .Up)
	_ = step(&l, .Ok)
	check(name, l.popup == .None && l.screen == .List, "action list: the library")
	_ = step(&l, .Actions)
	_ = step(&l, .Down)
	_ = step(&l, .Down)
	check(name, step(&l, .Ok) == .Export && l.popup == .None, "action list: export")
	_ = step(&l, .Actions)
	_ = step(&l, .Back)
	check(name, l.popup == .None && l.screen == .List, "Back closes the action list")
	_ = step(&l, .Menu)
	check(name, play.launcher_y(&l) == .Remove, "Y clears in the settings")
	_ = step(&l, .Back)
	ports, _ := filepath.join({tmp, "launcher_ports"}, context.temp_allocator)
	l.discs[l.sel].info[.Title] = " x/y: z. "
	for want in ([]string{"x_y_ z", "x_y_ z 2"}) {
		out, _ := filepath.join({ports, want}, context.temp_allocator)
		readme, _ := filepath.join({out, "README.md"}, context.temp_allocator)
		play.launcher_export(&l, ports)
		check(name, l.toast == fmt.tprintf("Exported to %s", out) && os.exists(readme), fmt.tprintf("exported to %q: %q", want, l.toast))
	}

	// A missing disc: no run, no settings, no export; removed.
	_ = os.rename(a, fmt.tprint(a, ".gone"))
	check(name, play.launcher_reload(&l, a) && l.sel == 0 && l.discs[0].missing, "a missing")
	check(name, step(&l, .Launch) == .None && l.toast != "" && step(&l, .Menu) == .None && l.screen == .List, "a missing runs")
	check(name, play.launcher_y(&l) == .Remove && step(&l, .Export) == .None && l.toast != "", "a missing exports")
	// The action list's Remove asks first; Back, or Keep, keeps it.
	for answer in ([]play.Action{.Back, .Ok}) {
		_ = step(&l, .Actions)
		for _ in 0 ..< 3 {
			_ = step(&l, .Down)
		}
		_ = step(&l, .Ok)
		check(name, l.popup == .Confirm && l.popup_row == 0, fmt.tprint("remove asks:", l.popup, l.popup_row))
		_ = step(&l, answer)
		check(name, l.popup == .None && len(l.discs) == 2, fmt.tprint("kept on", answer, len(l.discs)))
	}
	_ = step(&l, .Remove)
	check(name, len(l.discs) == 1 && l.discs[0].info[.Path] == b_real, fmt.tprint("removed:", len(l.discs)))
	_ = os.rename(fmt.tprint(a, ".gone"), a)

	// Dropped on the window: a disc, selected and back on the list; the
	// same again; a file that is not a disc; a directory of two more.
	_ = step(&l, .Menu)
	play.launcher_add(&l, a)
	check(name, len(l.discs) == 2 && l.sel == 1 && l.discs[1].info[.Path] == a_real && l.screen == .List && l.toast == "Added 1 disc.", fmt.tprintf("dropped a: %d %d %q", len(l.discs), l.sel, l.toast))
	play.launcher_select_row(&l, 0)
	play.launcher_add(&l, a)
	check(name, len(l.discs) == 2 && l.sel == 1 && l.toast == "Already in the library.", fmt.tprintf("dropped a again: %d %d %q", len(l.discs), l.sel, l.toast))
	drop, _ := filepath.join({tmp, "launcher_drop"}, context.temp_allocator)
	c, _ := filepath.join({drop, "c.iso"}, context.temp_allocator)
	e, _ := filepath.join({drop, "e.iso"}, context.temp_allocator)
	junk, _ := filepath.join({drop, "junk.iso"}, context.temp_allocator)
	if os.make_directory(drop) != nil || os.write_entire_file(c, labeled(cnf_disc(), "DISC C")) != nil || os.write_entire_file(e, labeled(cnf_disc(), "DISC E")) != nil || os.write_entire_file(junk, transmute([]u8)string("not a disc")) != nil {
		check(name, false, "cannot write the dropped discs")
		return
	}
	c_real, _ := filepath.abs(c, context.temp_allocator)
	play.launcher_add(&l, junk)
	check(name, len(l.discs) == 2 && l.sel == 1 && strings.has_prefix(l.toast, "No disc image"), fmt.tprintf("dropped junk: %d %q", len(l.discs), l.toast))
	play.launcher_add(&l, drop)
	check(name, len(l.discs) == 4 && l.sel == 2 && l.discs[2].info[.Path] == c_real && l.toast == "Added 2 discs, 1 not a disc image (see the terminal).", fmt.tprintf("dropped a directory: %d %d %q", len(l.discs), l.sel, l.toast))
	check(name, step(&l, .Down) == .None && l.toast == "", "the toast goes with the next action")

	// One drop of several paths: one toast for them all, the first new disc
	// selected. A drop begun and never ended counts no more once another
	// begins; a path dropped after an end is a drop of its own.
	burst, _ := filepath.join({tmp, "launcher_burst"}, context.temp_allocator)
	f, _ := filepath.join({burst, "f.iso"}, context.temp_allocator)
	g, _ := filepath.join({burst, "g.iso"}, context.temp_allocator)
	if os.make_directory(burst) != nil || os.write_entire_file(f, labeled(cnf_disc(), "DISC F")) != nil || os.write_entire_file(g, labeled(cnf_disc(), "DISC G")) != nil {
		check(name, false, "cannot write the burst's discs")
		return
	}
	f_real, _ := filepath.abs(f, context.temp_allocator)
	n := len(l.discs)
	play.launcher_drop_begin(&l)
	play.launcher_add(&l, f)
	play.launcher_add(&l, a)
	play.launcher_add(&l, junk)
	play.launcher_add(&l, g)
	play.launcher_drop_end(&l)
	check(name, len(l.discs) == n + 2 && l.sel == n && l.discs[n].info[.Path] == f_real && l.toast == "Added 2 discs, 1 already in the library, 1 not a disc image (see the terminal).", fmt.tprintf("a burst: %d %d %q", len(l.discs), l.sel, l.toast))
	play.launcher_drop_begin(&l)
	play.launcher_add(&l, f)
	play.launcher_drop_begin(&l)
	play.launcher_add(&l, junk)
	check(name, l.toast == "No disc image there (see the terminal).", fmt.tprintf("a burst never ended: %q", l.toast))
	play.launcher_drop_end(&l)
	play.launcher_add(&l, g)
	check(name, l.toast == "Already in the library.", fmt.tprintf("a drop after the end: %q", l.toast))

	// At the smallest window each value a choice can take, from wherever it
	// comes, fits the settings' value column whole, across the window's
	// width; a value from the environment that is no choice ends in "..."
	// where it is cut.
	vc := play.launcher_value_chars(&l)
	worst := ""
	setting_names := core.SETTING_NAMES
	for row in 0 ..< 2 {
		play.launcher_select_row(&l, row)
		for scope in play.Scope {
			l.scope = scope
			for c in play.launcher_choices(&l) {
				for v in c.values {
					for from in 0 ..< 3 {
						l.settings, l.global = {}, {}
						switch from {
						case 0:
							l.settings.set, l.settings.value[c.setting] = {c.setting}, v
						case 1:
							l.global.set, l.global.value[c.setting] = {c.setting}, v
						case 2:
							when ODIN_OS == .Windows {
								if v == "" {continue}
							}
							os.set_env(core.env_name(setting_names[c.setting]), v)
						}
						t, _ := play.launcher_setting_text(&l, c)
						if len(t) > vc {
							worst = t
						}
						os.unset_env(core.env_name(setting_names[c.setting]))
					}
				}
			}
		}
	}
	check(name, vc > 0 && worst == "", fmt.tprintf("a value cut at %d: %q", vc, worst))
	l.scope = .Global
	os.set_env(core.env_name("SCALE"), "a value no choice has, set by hand")
	text, _ = play.launcher_setting_text(&l, play.GLOBAL_CHOICES[2])
	cut := play.launcher_fit(text, vc)
	check(name, len(text) > vc && len(cut) == vc && strings.has_suffix(cut, "...") && strings.has_prefix(text, cut[:vc - 3]), fmt.tprintf("a long value cut: %q", cut))
	// A value of 3-byte runes: its cut falls inside a rune's bytes unless it
	// is made on a rune boundary, and still ends in "...".
	os.set_env(core.env_name("SCALE"), strings.repeat("€", vc, context.temp_allocator))
	text, _ = play.launcher_setting_text(&l, play.GLOBAL_CHOICES[2])
	cut = play.launcher_fit(text, vc)
	check(name, utf8.rune_count_in_string(text) > vc && utf8.valid_string(cut) && utf8.rune_count_in_string(cut) == vc && strings.has_suffix(cut, "...") && strings.has_prefix(text, cut[:len(cut) - 3]), fmt.tprintf("a long value of 3-byte runes cut: %q", cut))
	os.unset_env(core.env_name("SCALE"))
	check(name, play.launcher_reload(&l, "") && step(&l, .Menu) == .None, "back to the disc's settings")
	play.launcher_draw(&l, px)
	lo = l.layout
	check(name, px[lo.list_y * W + lo.margin] == 0x2c4c70 && px[lo.list_y * W + lo.margin + lo.wide_w - 1] == 0x2c4c70 && px[0] == 0x14181e, "the settings rows take the window's width, on the dark background")
	_ = step(&l, .Back)

	// A window too short for every row: the grid scrolls by its rows and the
	// settings by theirs to keep the selected one in view, and a point maps
	// through the scroll.
	play.launcher_resize(&l, W, lo.list_y + 4 * lo.line + lo.margin)
	lo = l.layout
	check(name, lo.rows == 2 && lo.grid_rows == 1 && len(l.games) == 6, fmt.tprintf("a short window: %d rows, %d grid rows, %d games", lo.rows, lo.grid_rows, len(l.games)))
	play.launcher_select_row(&l, 0)
	_ = step(&l, .Down)
	check(name, l.game == 5 && l.top == 1 && play.launcher_block_at(&l, lo.grid_x, lo.list_y) == 5 && play.launcher_block_at(&l, lo.grid_x + lo.pitch, lo.list_y) == -1, fmt.tprintf("grid scrolled: game %d top %d", l.game, l.top))
	_ = step(&l, .Page_Up)
	check(name, l.game == 0 && l.top == 0, fmt.tprintf("grid page up: game %d top %d", l.game, l.top))
	_ = step(&l, .Menu)
	_ = step(&l, .Menu)
	_ = step(&l, .Down)
	_ = step(&l, .Down)
	_ = step(&l, .Down)
	check(name, l.scope == .Global && l.row == 3 && l.row_top == 2 && play.launcher_row_at(&l, lo.margin, lo.list_y + lo.line) == 3, fmt.tprintf("settings scrolled: row %d top %d", l.row, l.row_top))
	for _ in 0 ..< 4 {
		_ = step(&l, .Up)
	}
	check(name, l.row == 5 && l.row_top == 4, fmt.tprintf("settings up past the top: row %d top %d", l.row, l.row_top))
	_ = step(&l, .Page_Up)
	check(name, l.row == 3 && l.row_top == 3, fmt.tprintf("settings page up: row %d top %d", l.row, l.row_top))
	_ = step(&l, .Back)
	play.launcher_resize(&l, W, H)

	// A run: to FRAMES, its stderr in play.log; a failed one's last line.
	self, _ := os.get_executable_path(context.temp_allocator)
	ok, last := play.run_disc(self, a, id_of(a), id_of(a))
	log := saved(core.disc_path(a_dir, .Play_Log, context.temp_allocator))
	check(name, ok && strings.contains(log, fmt.tprintf("frames: %d reached", FRAMES)), fmt.tprintf("run: %v %q, play.log %q", ok, last, log))
	not_disc, _ := filepath.join({dir, "c.iso"}, context.temp_allocator)
	_ = os.write_entire_file(not_disc, transmute([]u8)string("not a disc"))
	ok, last = play.run_disc(self, not_disc, l.discs[0].id, l.discs[0].id)
	check(name, !ok && strings.contains(last, "is not a disc image"), fmt.tprintf("failed run: %v %q", ok, last))
}

LAUNCHER_TEXT :: 0xf0d048 // the launcher's selected title color
GLYPH_CELL :: core.FONT_GLYPH * core.FONT_GLYPH

// Check the launcher text str drawn at (x, y) of a picture stride pixels
// wide, cell by cell against the font: a rune outside ASCII and the cell
// past the last rune blank. A pixel is lit when it is the launcher's
// selected title color. Returns "" or the first cell that differs.
glyph_cells :: proc(px: []u32, stride, x, y, scale: int, str: string) -> string {
	k := 0
	for r in str {
		want: [GLYPH_CELL]u32
		if r < 0x80 {
			core.font_glyph(want[:], core.FONT_GLYPH, u8(r), 0, 0, LAUNCHER_TEXT)
		}
		if !glyph_cell_is(px, stride, x + k * core.FONT_GLYPH * scale, y, scale, want) {
			return fmt.tprintf("cell %d (%q)", k, r)
		}
		k += 1
	}
	if !glyph_cell_is(px, stride, x + k * core.FONT_GLYPH * scale, y, scale, {}) {
		return fmt.tprintf("cell %d past the end", k)
	}
	return ""
}

// One cell of glyph_cells: lit where want is, unlit elsewhere.
glyph_cell_is :: proc(px: []u32, stride, x, y, scale: int, want: [GLYPH_CELL]u32) -> bool {
	for row in 0 ..< core.FONT_GLYPH * scale {
		for col in 0 ..< core.FONT_GLYPH * scale {
			lit := px[(y + row) * stride + x + col] == LAUNCHER_TEXT
			if lit != (want[(row / scale) * core.FONT_GLYPH + col / scale] != 0) {
				return false
			}
		}
	}
	return true
}

// launcher_fit at every width from 0 to past the whole string, of strings of
// 1-, 2-, 3- and 4-byte runes and a mix: valid UTF-8, at most the width in
// runes, the string itself when it fits, else its first runes and "..." (or
// only its first runes under 3).
test_launcher_fit :: proc() {
	name :: "launcher_fit"
	strs := [?]string{"abcdefgh", "éèêëàâîï", "€₤₹₩₽₴₦₱", "😀😁😂🤣😃😄😅😆", "a€é😀b€é😀c", ""}
	for str in strs {
		count := utf8.rune_count_in_string(str)
		for n in 0 ..= count + 2 {
			cut := play.launcher_fit(str, n)
			runes := utf8.rune_count_in_string(cut)
			ok := utf8.valid_string(cut) && runes <= n
			if count <= n {
				ok &&= cut == str
			} else if n < 3 {
				ok &&= runes == n && strings.has_prefix(str, cut)
			} else {
				ok &&= runes == n && strings.has_suffix(cut, "...") && strings.has_prefix(str, cut[:len(cut) - 3])
			}
			check(name, ok, fmt.tprintf("%q cut to %d: %q", str, n, cut))
		}
	}
}

// The launcher's list from a fixed library (library_games): the player's
// Final Fantasy VII, a .cue and a .bin per disc but the last, is one game of
// three discs, disc 1 chosen, its .cue kept; a set whose discs differ in
// tags (Star Ocean) is one game too; one title in three regions is three
// games, each with its region; a name that is all tags shows the serial,
// and with no serial the id; a release named as another game with a
// subtitle (the Japanese Breath of Fire IV) shows its region alone; a
// title the player gave wins over the file
// name; the rows sort by title with case ignored, PS1 before PS2 on a tie.
@(private = "file")
test_launcher_games :: proc() {
	name :: "launcher_games"
	Fixed :: struct {
		path, id, serial, system, title, label: string,
	}
	fixed := [?]Fixed {
		{"/g/PS1/Final Fantasy VII/Final Fantasy VII (Disc 1).bin", "SCUS-94163.a", "SCUS-94163", "ps1", "FINALFANTASY7", "FINALFANTASY7"},
		{"/g/PS1/Final Fantasy VII/Final Fantasy VII (Disc 1).cue", "SCUS-94163.a", "SCUS-94163", "ps1", "FINALFANTASY7", "FINALFANTASY7"},
		{"/g/PS1/Final Fantasy VII/Final Fantasy VII (Disc 2).bin", "SCUS-94164.b", "SCUS-94164", "ps1", "FINALFANTASY7", "FINALFANTASY7"},
		{"/g/PS1/Final Fantasy VII/Final Fantasy VII (Disc 2).cue", "SCUS-94164.b", "SCUS-94164", "ps1", "FINALFANTASY7", "FINALFANTASY7"},
		{"/g/PS1/Final Fantasy VII/Final Fantasy VII (Disc 3).cue", "SCUS-94165.c", "SCUS-94165", "ps1", "FINALFANTASY7", "FINALFANTASY7"},
		{"/g/PS1/SO2/Star Ocean - The Second Story (Disc 2).cue", "SCUS-94422.d", "SCUS-94422", "ps1", "STAROCEAN2ND2", "STAROCEAN2ND2"},
		{"/g/PS1/SO2/Star Ocean - The Second Story (USA) (Disc 1).cue", "SCUS-94421.e", "SCUS-94421", "ps1", "STAROCEAN2ND1", "STAROCEAN2ND1"},
		{"/g/PS2/God Hand/God Hand (Europe) (En,Fr,De,Es,It).iso", "SLES-54490.f", "SLES-54490", "ps2", "GODHAND", "GODHAND"},
		{"/g/PS2/God Hand/God Hand (Japan).iso", "SLPM-66550.g", "SLPM-66550", "ps2", "GODHAND", "GODHAND"},
		{"/g/PS2/God Hand/God Hand.iso", "SLUS-21503.h", "SLUS-21503", "ps2", "GODHAND", "GODHAND"},
		{"/g/PS2/[SLUS-20312].iso", "SLUS-20312.i", "SLUS-20312", "ps2", "", ""},
		{"/g/PS2/(Proto).iso", "noserial.j", "", "ps2", "", ""},
		{"/g/PS2/Jak and Daxter - The Precursor Legacy .iso", "SCUS-97124.k", "SCUS-97124", "ps2", "", ""},
		{"/g/PS2/ico (USA).cue", "SCUS-97113.l", "SCUS-97113", "ps2", "", ""},
		{"/g/PS1/Mine.cue", "SLUS-00001.m", "SLUS-00001", "ps1", "Kept Title", "LABEL"},
		{"/g/PS1/Final Fantasy VII.iso", "SLUS-00002.n", "SLUS-00002", "ps1", "", ""},
		{"/g/PS1/Breath of Fire IV (USA).cue", "SLUS-01324.o", "SLUS-01324", "ps1", "", ""},
		{"/g/PS1/Breath of Fire IV - Utsurowazaru Mono (Japan).cue", "SLPS-02728.p", "SLPS-02728", "ps1", "", ""},
	}
	discs := make([]play.Library_Disc, len(fixed), context.temp_allocator)
	for f, i in fixed {
		discs[i].id = f.id
		discs[i].info[.Path], discs[i].info[.Serial], discs[i].info[.System] = f.path, f.serial, f.system
		discs[i].info[.Title], discs[i].info[.Label] = f.title, f.label
	}
	games := play.library_games(discs, context.temp_allocator)
	// Each row: its title, system, and n library indices in disc order. The
	// two Final Fantasy VII games share a region too, so each gets its
	// serial.
	expect := [?]struct {
		title, system: string,
		discs:         [3]int,
		n:             int,
	} {
		{"Breath of Fire IV", "ps1", {16, 0, 0}, 1},
		{"Breath of Fire IV - Utsurowazaru Mono (Japan)", "ps1", {17, 0, 0}, 1},
		{"Final Fantasy VII (SCUS-94163)", "ps1", {1, 3, 4}, 3},
		{"Final Fantasy VII (SLUS-00002)", "ps1", {15, 0, 0}, 1},
		{"God Hand (Europe)", "ps2", {7, 0, 0}, 1},
		{"God Hand (Japan)", "ps2", {8, 0, 0}, 1},
		{"God Hand (USA)", "ps2", {9, 0, 0}, 1},
		{"ico", "ps2", {13, 0, 0}, 1},
		{"Jak and Daxter - The Precursor Legacy", "ps2", {12, 0, 0}, 1},
		{"Kept Title", "ps1", {14, 0, 0}, 1},
		{"noserial.j", "ps2", {11, 0, 0}, 1},
		{"SLUS-20312", "ps2", {10, 0, 0}, 1},
		{"Star Ocean - The Second Story", "ps1", {6, 5, 0}, 2},
	}
	check(name, len(games) == len(expect), fmt.tprintf("%d games", len(games)))
	for e, i in expect {
		if i >= len(games) {
			break
		}
		g := games[i]
		ok := g.title == e.title && g.system == e.system && g.disc == 0 && len(g.discs) == e.n
		for k in 0 ..< min(e.n, len(g.discs)) {
			ok &&= g.discs[k] == e.discs[k]
		}
		check(name, ok, fmt.tprintf("row %d: %q %s %v disc %d", i, g.title, g.system, g.discs, g.disc))
	}
	// The file name alone: title cut at the first tag, the disc number.
	names := [?]struct {
		path, title: string,
		disc:        int,
	} {
		{"/x/Final Fantasy VII (Disc 3).cue", "Final Fantasy VII", 3},
		{"Legend of Dragoon, The (USA) (Disc 4).cue", "Legend of Dragoon, The", 4},
		{"Breath of Fire IV (Europe) (Track 1).bin", "Breath of Fire IV", 0},
		{"Gran Turismo 4 [SCUS-97328].iso", "Gran Turismo 4", 0},
		{"Game (disc 12 of 12).iso", "Game", 12},
		{"(Disc 1).iso", "", 1},
		{"noext", "noext", 0},
	}
	for n in names {
		title, disc := play.disc_name(n.path)
		check(name, title == n.title && disc == n.disc, fmt.tprintf("%q: %q disc %d", n.path, title, disc))
	}
}

// PRESS scripts through input_script_load and input_poll (see the header).
@(private = "file")
test_press :: proc() {
	name := "press"
	defer os.unset_env(core.env_name("PRESS"))
	load :: proc(spec: string) -> bool {
		os.set_env(core.env_name("PRESS"), spec)
		return core.input_script_load(6, 1 << 20)
	}
	check(name, load("Cross@10+3,Start@11"), "buttons-only script did not load")
	for f in u64(0) ..< 20 {
		p := core.input_poll(f)[0]
		want: core.Buttons
		if f >= 10 && f < 13 {
			want += {.Cross}
		}
		if f >= 11 && f < 17 {
			want += {.Start}
		}
		check(name, p.buttons == want, fmt.tprintf("frame %d buttons %v, want %v", f, p.buttons, want))
		check(name, p.left == {} && p.right == {}, fmt.tprintf("frame %d sticks %v %v with no stick named", f, p.left, p.right))
	}
	check(name, load("LRight@5+4"), "LRight did not load")
	for f in u64(0) ..< 12 {
		p := core.input_poll(f)[0]
		want := f >= 5 && f < 9 ? [2]f32{1, 0} : [2]f32{}
		check(name, p.left == want && p.right == {} && p.buttons == {}, fmt.tprintf("frame %d LRight gives %v %v %v, want left %v", f, p.left, p.right, p.buttons, want))
	}
	check(name, load("lup&LRIGHT&Cross@2+2,LUp@7+3,RDown@8+3:2,RDown@8+3"), "combined entries did not load")
	p := core.input_poll(2)[0]
	check(name, p.left == {1, -1} && p.buttons == {.Cross}, fmt.tprintf("LUp&LRight&Cross gives %v %v", p.left, p.buttons))
	ps := core.input_poll(8)
	check(name, ps[0].left == {0, -1} && ps[0].right == {0, 1} && ps[1].right == {0, 1} && ps[1].left == {}, fmt.tprintf("overlapping LUp, RDown gives %v", ps))
	check(name, !load("LRight@5,Sideways@6"), "an unknown name loaded")
	core.input_script_clear()
}

// What the press script gives player 1 at one frame.
@(private = "file")
Press_Frame :: struct {
	buttons: core.Buttons,
	left:    [2]f32,
	started: u64,
}

// PRESS conditions through input_script_load, input_script_frame and
// input_poll, on a RAM slice the test writes: a wait, a repeat, a wait with
// no names, the shift of the entries after them in the text, timeouts, and
// bad entries.
@(private = "file")
test_press_watch :: proc() {
	name := "press_watch"
	defer os.unset_env(core.env_name("PRESS"))
	defer core.input_script_clear()
	RAM :: 0x100
	// The script run frames 0 ..< n, `polls` input_polls a frame, with
	// ram[at] = v from frame `from` on (before it 0 for "pokes" given).
	Poke :: struct {
		from: u64,
		at:   int,
		v:    u8,
	}
	run :: proc(spec: string, n: u64, pokes: []Poke, polls := 1) -> (fs: [dynamic]Press_Frame, ok: bool) {
		os.set_env(core.env_name("PRESS"), spec)
		core.input_script_load(2, RAM) or_return
		ram: [RAM]u8
		fs = make([dynamic]Press_Frame, context.temp_allocator)
		for f in u64(0) ..< n {
			for p in pokes {
				if f == p.from {
					ram[p.at] = p.v
				}
			}
			core.input_script_frame(f, ram[:])
			p: core.Player_Input
			for _ in 0 ..< polls {
				p = core.input_poll(f)[0]
			}
			append(&fs, Press_Frame{p.buttons, p.left, core.input.script_started})
		}
		return fs, true
	}
	// The frames at which fs has buttons b (or the left stick at left).
	at :: proc(fs: []Press_Frame, b: core.Buttons, left := [2]f32{}) -> []u64 {
		out := make([dynamic]u64, context.temp_allocator)
		for f, i in fs {
			if b != {} && b <= f.buttons || left != {} && f.left == left {
				append(&out, u64(i))
			}
		}
		return out[:]
	}
	same :: proc(a: []u64, b: ..u64) -> bool {
		return slice.equal(a, b)
	}

	// A wait from 10, met at 14: Cross pressed at 14. Circle and Square,
	// after it in the text, move 4 later (Square to 8, already past, so it
	// never presses); Start, before it, does not move.
	fs, ok := run("Start@3,Cross@10?u8[80000010]==3~20,Circle@15,Square@4", 24, {{14, 0x10, 3}})
	check(name, ok, "wait script did not load")
	check(name, same(at(fs[:], {.Start}), 3, 4), fmt.tprint("wait: Start at", at(fs[:], {.Start})))
	check(name, same(at(fs[:], {.Cross}), 14, 15), fmt.tprint("wait: Cross at", at(fs[:], {.Cross})))
	check(name, same(at(fs[:], {.Circle}), 19, 20), fmt.tprint("wait: Circle at", at(fs[:], {.Circle})))
	check(name, len(at(fs[:], {.Square})) == 0, fmt.tprint("wait: Square at", at(fs[:], {.Square})))
	check(name, fs[13].started == 1 && fs[14].started == 3, fmt.tprint("wait: started", fs[13].started, fs[14].started))
	check(name, core.input_watch_failed() == "", core.input_watch_failed())

	// A repeat from 5 every 4: LUp at 5 and 9 while the byte is 2, none at
	// 13 where it is 0; Cross moves 8 later, to 14.
	spec := "LUp@5*4?u8[80000010]==0~40,Cross@6"
	pokes := []Poke{{0, 0x10, 2}, {13, 0x10, 0}}
	fs, ok = run(spec, 20, pokes)
	check(name, ok, "repeat script did not load")
	check(name, same(at(fs[:], {}, {0, -1}), 5, 6, 9, 10), fmt.tprint("repeat: LUp at", at(fs[:], {}, {0, -1})))
	check(name, same(at(fs[:], {.Cross}), 14, 15), fmt.tprint("repeat: Cross at", at(fs[:], {.Cross})))
	check(name, fs[12].started == 2 && fs[14].started == 3, fmt.tprint("repeat: started", fs[12].started, fs[14].started))
	// The same with three input_polls a frame.
	fs3, _ := run(spec, 20, pokes, 3)
	check(name, slice.equal(fs[:], fs3[:]), "three polls a frame press differently from one")

	// A wait with no names, met at 7: Cross moves from 4 to 8, and the wait
	// is not a started press.
	fs, ok = run("@3?u16[80000012]!=0~10,Cross@4", 12, {{7, 0x13, 1}})
	check(name, ok, "a wait with no names did not load")
	check(name, same(at(fs[:], {.Cross}), 8, 9), fmt.tprint("gate: Cross at", at(fs[:], {.Cross})))
	check(name, fs[7].started == 0 && fs[8].started == 1, fmt.tprint("gate: started", fs[7].started, fs[8].started))

	// Timeouts: a wait at 5 + 6, the message naming the entry and the value
	// read; a repeat at its last check, 10, after two presses. Nothing after
	// a timeout presses.
	fs, ok = run("Cross@5?u32[80000014]==0x01020304~6,Start@6", 16, {{0, 0x14, 9}})
	check(name, ok, "timeout script did not load")
	want := "PRESS: Cross@5?u32[80000014]==0x01020304~6 timed out at frame 11 (u32[00000014]=9)"
	check(name, core.input_watch_failed() == want, fmt.tprintf("timeout: %q", core.input_watch_failed()))
	check(name, len(at(fs[:], {.Cross})) == 0 && len(at(fs[:], {.Start})) == 0, "timeout: a press after it")
	fs, ok = run("LUp@0*5?u8[80000010]==1~10", 16, {})
	fail := core.input_watch_failed()
	check(name, ok && strings.contains(fail, "LUp@0*5?u8[80000010]==1~10 timed out at frame 10 "), fmt.tprintf("repeat timeout: %q", fail))
	check(name, same(at(fs[:], {}, {0, -1}), 0, 1, 5, 6), fmt.tprint("repeat timeout: LUp at", at(fs[:], {}, {0, -1})))
	// A repeat whose timeout, 30, is not one of its steps (0, 20, 40):
	// RAM is read at 30 too, the byte is 0 from 25, so it ends at 30 and
	// Cross moves from 1 to 31.
	fs, ok = run("LUp@0*20?u8[80000010]==0~30,Cross@1", 34, {{0, 0x10, 2}, {25, 0x10, 0}})
	check(name, ok && core.input_watch_failed() == "", fmt.tprintf("timeout off a step: %q", core.input_watch_failed()))
	check(name, same(at(fs[:], {}, {0, -1}), 0, 1, 20, 21), fmt.tprint("timeout off a step: LUp at", at(fs[:], {}, {0, -1})))
	check(name, same(at(fs[:], {.Cross}), 31, 32), fmt.tprint("timeout off a step: Cross at", at(fs[:], {.Cross})))
	// A load after a timeout starts clean.
	_, ok = run("Cross@2", 4, {})
	check(name, ok && core.input_watch_failed() == "", "a load kept the last timeout")

	bad := [?]string {
		"Cross@5?u9[80000010]==1~5", // unknown width
		"Cross@5?u8[80000100]==1~5", // outside RAM
		"Cross@5?u16[80000011]==1~5", // unaligned
		"Cross@5?u8[80000010]==1", // no timeout
		"Cross@5?u8[80000010]==256~5", // value wider than u8
		"Cross@5?u8[80000010]=1~5", // no == or !=
		"Cross@5?u8[80000010==1~5", // no ]
		"Cross@5+4*4?u8[80000010]==1~5", // every not more than hold
		"Cross@5*10", // every with no condition
		"@5", // no names with no condition
		"@5*10?u8[80000010]==1~5", // no names with every
		"Cross@1_0", // "_" in a number
		"Cross@5?u8[80000010]==1~1_0", // "_" in a timeout
	}
	for b in bad {
		os.set_env(core.env_name("PRESS"), b)
		check(name, !core.input_script_load(2, RAM), fmt.tprintf("%q loaded", b))
	}
}

// play --ramdiff on three small dumps: the bytes that change, then change
// again, then stay; its exit status for a missing dump, a dump not main
// RAM's size and a bad frame.
@(private = "file")
test_ramdiff :: proc() {
	name := "ramdiff"
	dir, _ := filepath.join({tmp, name}, context.temp_allocator)
	if os.make_directory(dir) != nil {
		check(name, false, fmt.tprintf("cannot make %s", dir))
		return
	}
	rams := [][]u8{{0, 1, 2, 3, 4}, {0, 2, 2, 4, 5}, {0, 3, 2, 4, 6}, {0, 3, 2, 4, 6}}
	// The dumps: PS1 main RAM (2 MB), rams[i] at its start.
	ram := make([]u8, 2 << 20, context.temp_allocator)
	for r, i in rams {
		copy(ram, r)
		path, _ := filepath.join({dir, fmt.tprintf("ram_%05d.bin", i * 10)}, context.temp_allocator)
		if os.write_entire_file(path, ram) != nil {
			check(name, false, fmt.tprintf("cannot write %s", path))
		}
	}
	small, _ := filepath.join({dir, "ram_00040.bin"}, context.temp_allocator)
	if os.write_entire_file(small, rams[0]) != nil {
		check(name, false, fmt.tprintf("cannot write %s", small))
	}
	// Bytes 1 and 4 change at both; byte 3 changes, then stays.
	got := play.ramdiff_offsets(rams[:3], {false, false, false}, context.temp_allocator)
	check(name, slice.equal(got, []int{1, 4}), fmt.tprint("changed twice:", got))
	got = play.ramdiff_offsets(rams[:3], {false, false, true}, context.temp_allocator)
	check(name, slice.equal(got, []int{3}), fmt.tprint("changed then stayed:", got))
	check(name, play.ramdiff(dir, {"0", "10", "=20"}) == 0, "a good ramdiff failed")
	check(name, play.ramdiff(dir, {"0", "15"}) == 1, "a missing dump did not fail with 1")
	check(name, play.ramdiff(dir, {"=0", "10"}) == 2, "a first frame with = did not fail with 2")
	check(name, play.ramdiff(dir, {"0", "x"}) == 2, "a bad frame did not fail with 2")
	check(name, play.ramdiff(dir, {"0", "1_0"}) == 2, "a frame with _ did not fail with 2")
	check(name, play.ramdiff(dir, {"00", "010"}) == 0, "frames with leading zeros did not read ram_0, ram_10")
	check(name, play.ramdiff(dir, {"0", "40"}) == 1, "a dump not 2 or 32 MB did not fail with 1")
}

// play.log's text: a carriage return a line break, CSI sequences and
// two-byte ESC sequences dropped, a sequence cut between chunks too.
test_log_strip :: proc() {
	cases := [?]struct {
		chunks: []string,
		want:   string,
	} {
		{{"plain\n"}, "plain\n"},
		{{"1/3\r\x1b[K2/3\r\x1b[K3/3\n"}, "1/3\n2/3\n3/3\n"},
		{{"a\x1b[1;31mred\x1b[0m b\r\n"}, "ared b\n\n"},
		{{"x\x1b", "[2", "Ky"}, "xy"},
		{{"x\x1b", "7y"}, "xy"},
		{{"\x1b"}, ""},
	}
	for c in cases {
		esc: play.Log_Escape
		out := strings.builder_make(context.temp_allocator)
		for chunk in c.chunks {
			dst := make([]u8, len(chunk), context.temp_allocator)
			n := play.log_strip(&esc, transmute([]u8)chunk, dst)
			strings.write_bytes(&out, dst[:n])
		}
		got := strings.to_string(out)
		check("log_strip", got == c.want, fmt.tprintf("%q gave %q, want %q", c.chunks, got, c.want))
	}
}
