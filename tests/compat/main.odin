// Compat line test (core/compat). The test runs itself as a child per case,
// headless, and reads the child's compat line from stderr:
// - psx: under COMPAT an unknown BIOS call returns 0 and the game goes on;
//   a RAM function is interpreted twice; the run ends at FRAMES with a line
//   that names the call and counts the interpreter's entries and work;
// - psx_fatal: a fatal error ends the run with status 1 and a fatal line;
// - psx_off: without COMPAT the unknown BIOS call stops the game, and no
//   line is printed;
// - ps2: under COMPAT a syscall only the retail ROM has returns 0, a bind to
//   a SIF server the HLE lacks goes on, a function is interpreted twice,
//   and the run ends at FRAMES. A syscall the retail table leaves undefined
//   is not listed.
// Each unimplemented call is named with where the first was made: ra, the
// pc of a syscall, and the client data of a SIF bind. Neither run shows a
// picture, and main RAM is the same at the end as at FRAMES/2.
// - psx_press: the PSX host takes PRESS, the script both hosts read;
// - psx_dark, ps2_dark: each host, run to DARK_FRAMES with the display off
//   and RAM still, samples a black stretch and a RAM one of exactly
//   core.COMPAT_STRETCH vblanks, both on at the end;
// - stretches (in process): a stretch one sample short of
//   core.COMPAT_STRETCH is not listed and one of exactly it is, for each
//   kind; frozen needs a lit picture, a black one is not frozen; only
//   sample vblanks count. Then 32x16 pictures that change by one pixel
//   are a still stretch, deaf once a scripted press starts in it; a big
//   change, and a picture of another size, end it; a picture that never
//   changes is frozen only. Then probes (in process): a sample with a new
//   interpreter entry pc or an IRX load is not quiet; PS_COMPAT_PROBE
//   vblanks into quiet a probe is due, and every PS_COMPAT_PROBE after;
//   a probe counts nothing and holds learn and card writes, and its
//   branches write a heartbeat to COMPAT_PROGRESS; two deaf probes
//   in a row are a stuck stretch, one is not, and a probe a button moved
//   more than core.COMPAT_DEAF_BYTES for ends it.
// - mods (in process): a run with mods has "+mods.<set>" after the commit in
//   its build column.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "ps:core"
import "ps:ps2"
import "ps:tests/capture"
import ps2_cpu "ps:ps2/cpu"
import ps2_host "ps:ps2/host"
import "ps:ps2/iop"
import "ps:ps2/kernel"
import "ps:ps2/mem"
import _ "ps:psx"
import psx_cpu "ps:psx/cpu"
import psx_host "ps:psx/host"

@(private = "file")
FRAMES :: 5

// The first sample, and the last of a stretch of exactly COMPAT_STRETCH.
@(private = "file")
DARK_FRAMES :: core.COMPAT_SAMPLE + core.COMPAT_STRETCH

@(private = "file")
failed: int

@(private = "file")
check :: proc(name: string, ok: bool, what: string, loc := #caller_location) {
	if !ok {
		fmt.eprintfln("FAIL compat %s: %s (line %d)", name, what, loc.line)
		failed += 1
	}
}

// A RAM function: v0 = 7, return.
@(private = "file")
PSX_FUNC :: 0x80001000
// A function: MTSA $zero, return.
@(private = "file")
PS2_FUNC :: 0x00100000
// The ra each unimplemented call is made with.
@(private = "file")
PSX_RA :: 0x80002000
@(private = "file")
PS2_RA :: 0x00100100
// The SifSetDma syscall that sends the bind, and the bind's client data.
@(private = "file")
SIF_PC :: 0x00100008
@(private = "file")
SIF_CLIENT :: 0x00200000

main :: proc() {
	if len(os.args) == 2 {
		child(os.args[1])
	}
	if l, ok := run("psx", true, 0); ok {
		check("psx", l.system == "ps1" && l.result == "frames" && l.frames == FRAMES, "result")
		// No picture, and nothing in RAM moved after the call.
		check("psx", l.shown == 0 && l.ram_still_since == FRAMES / 2, "progress")
		check("psx", l.fatal == "" && l.cycles > 0 && l.cycles_per_insn == 2 && l.build == core.COMMIT, "fields")
		check("psx", len(l.unimplemented) == 1 && l.unimplemented[0] == {"BIOS A(ffh)", 1, "", "80002000", ""}, "unimplemented")
		check("psx", len(l.interp_entries) == 1 && l.interp_entries[0] == {"80001000", 2}, "entries")
		check("psx", l.interp_insns >= 4 && l.interp_entries_other == 0, "interpreter work")
	}
	if l, ok := run("psx_fatal", true, 1); ok {
		check("psx_fatal", l.result == "fatal" && strings.contains(l.fatal, "reserved instruction"), "result")
	}
	run("psx_off", false, 1)
	if l, ok := run("ps2", true, 0); ok {
		check("ps2", l.system == "ps2" && l.result == "frames" && l.frames == FRAMES && l.cycles_per_insn == 1, "result")
		// No picture, and nothing in RAM moved after the call.
		check("ps2", l.shown == 0 && l.ram_still_since == FRAMES / 2, "progress")
		check("ps2", len(l.unimplemented) == 2, "unimplemented")
		if len(l.unimplemented) == 2 {
			check("ps2", l.unimplemented[0] == {"SIF server 0badc0de", 1, "00100008", "00100100", "00200000"}, "SIF bind")
			check("ps2", l.unimplemented[1] == {"syscall 12", 1, "00100000", "00100100", ""}, "syscall")
		}
		check("ps2", len(l.interp_entries) == 1 && l.interp_entries[0] == {"00100000", 2}, "entries")
		check("ps2", l.interp_insns == 4 && l.interp_entries_other == 0, "interpreter work")
	}
	os.set_env(core.env_name("PRESS"), "Start@2+3")
	run("psx_press", true, 0)
	os.unset_env(core.env_name("PRESS"))
	for name in ([]string{"psx_dark", "ps2_dark"}) {
		if l, ok := run(name, true, 0, DARK_FRAMES); ok {
			want := []core.Compat_Stretch{{"black", core.COMPAT_SAMPLE, DARK_FRAMES}, {"ram_still", core.COMPAT_SAMPLE, DARK_FRAMES}}
			check(name, l.result == "frames" && l.frames == DARK_FRAMES && slice.equal(l.stretches, want) && l.stretches_other == 0, fmt.tprint("stretches:", l.stretches))
		}
	}
	test_stretches()
	// A run with mods says so in its build column.
	core.run_mods = 0x0123456789abcdef
	check("mods", core.compat_line().build == core.COMMIT + "+mods.0123456789abcdef", "build column")
	core.run_mods = 0
	if failed > 0 {
		os.exit(1)
	}
	fmt.println("ok compat")
}

// Run a case's child and check its status and its line: one, which parses,
// under COMPAT; none without.
@(private = "file")
run :: proc(name: string, compat: bool, status: int, frames: u64 = FRAMES) -> (l: core.Compat_Line, ok: bool) {
	os.set_env(core.env_name("HEADLESS"), "1")
	os.set_env(core.env_name("FRAMES"), fmt.tprint(frames))
	os.set_env(core.env_name("SW"), "1") // no Vulkan device needed
	os.set_env(core.env_name("GPU"), "sw")
	os.set_env(core.env_name("COMPAT"), compat ? "1" : "")
	self, err := os.get_executable_path(context.temp_allocator)
	state: os.Process_State
	out, errs: []u8
	if err == nil {
		state, out, errs, err = capture.exec({command = {self, name}}, context.temp_allocator)
	}
	if err != nil {
		check(name, false, fmt.tprintf("cannot run the child: %v", err))
		return
	}
	lines: [dynamic]string
	lines.allocator = context.temp_allocator
	for s in strings.split_lines(string(errs), context.temp_allocator) {
		if strings.has_prefix(s, "compat: ") {
			append(&lines, s[len("compat: "):])
		}
	}
	if !state.exited || state.exit_code != status || len(lines) != (compat ? 1 : 0) {
		check(name, false, fmt.tprintf("status %d, %d compat lines, stdout:\n%s\nstderr:\n%s", state.exit_code, len(lines), out, errs))
		return
	}
	if !compat {
		check(name, strings.contains(string(errs), "fatal: unimplemented BIOS A(ffh)"), "no fatal error")
		return
	}
	if jerr := json.unmarshal_string(lines[0], &l, allocator = context.temp_allocator); jerr != nil {
		check(name, false, fmt.tprintf("line does not parse (%v): %s", jerr, lines[0]))
		return
	}
	return l, true
}

// Run a case, then drive the host's vblank; the host exits at FRAMES.
@(private = "file")
child :: proc(name: string) -> ! {
	vblank: proc()
	switch name {
	case "psx_dark", "psx_press":
		if !psx_cpu.trace_init() || !psx_host.platform_init("compat") {os.exit(2)}
		if name == "psx_press" && !slice.equal(core.input.script[:], []core.Scripted_Press{{at = 2, hold = 3, buttons = {.Start}}}) {
			fmt.eprintln("PRESS not loaded:", core.input.script)
			os.exit(3)
		}
		vblank = psx_host.platform_frame
		psx_cpu.register_funcs(nil)
		psx_cpu.next_event = max(u64)
	case "ps2_dark":
		if !ps2_host.platform_init("compat") {os.exit(2)}
		vblank = kernel.vblank_hook
		mem.mem_init()
		kernel.kernel_init()
		iop.sif_init()
	case "psx", "psx_fatal", "psx_off":
		if !psx_cpu.trace_init() || !psx_host.platform_init("compat") {os.exit(2)}
		vblank = psx_host.platform_frame
		psx_cpu.register_funcs(nil)
		// No machine runs here, so no event is ever due.
		psx_cpu.next_event = max(u64)
		if name == "psx_fatal" {
			psx_cpu.bad_insn(PSX_FUNC, 0xffffffff)
		}
		psx_cpu.state.r[2] = 1
		psx_cpu.state.r[9] = 0xff
		psx_cpu.state.r[31] = PSX_RA
		psx_cpu.call(0xa0)
		if psx_cpu.state.r[2] != 0 {os.exit(3)}
		for w, i in ([]u32{0x24020007, 0x03e00008, 0}) {
			psx_cpu.w32(PSX_FUNC + 4 * u32(i), w)
		}
		psx_cpu.state.r[31] = PSX_FUNC - 0x10
		for _ in 0 ..< 2 {
			psx_cpu.state.r[2] = 0
			psx_cpu.call(PSX_FUNC)
			if psx_cpu.state.r[2] != 7 {os.exit(3)}
		}
	case "ps2":
		if !ps2_host.platform_init("compat") {os.exit(2)}
		vblank = kernel.vblank_hook
		mem.mem_init()
		kernel.kernel_init()
		iop.sif_init()
		ps2_cpu.reg(&ps2_cpu.state.r, 31).d[0] = PS2_RA
		ps2_cpu.reg(&ps2_cpu.state.r, 2).d[0] = 1
		ps2_cpu.reg(&ps2_cpu.state.r, 3).d[0] = 0x0c // Interrupt2Iop
		kernel.syscall(PS2_FUNC)
		if ps2_cpu.reg(&ps2_cpu.state.r, 2).d[0] != 0 {os.exit(3)}
		// SetTLBEntry, a number the retail table leaves undefined: retail
		// only prints and returns, so it is no gap and goes uncounted.
		ps2_cpu.reg(&ps2_cpu.state.r, 3).d[0] = 0x56
		kernel.syscall(PS2_FUNC)
		// SifSetDma of an RPC bind packet {header, rec_id, pkt, rpc_id,
		// client, sid} to the IOP's command buffer.
		PKT :: 0x00200100
		LIST :: 0x00200200
		for w, i in ([]u32{0x40, 0, iop.SIF_CMD_RPC_BIND, 0, 0, PKT, 1, SIF_CLIENT, 0x0badc0de}) {
			mem.wr32(PKT + 4 * u32(i), w)
		}
		for w, i in ([]u32{PKT, iop.IOP_CMDBUF, 0x40, 0}) {
			mem.wr32(LIST + 4 * u32(i), w)
		}
		ps2_cpu.reg(&ps2_cpu.state.r, 3).d[0] = 0x77
		ps2_cpu.reg(&ps2_cpu.state.r, 4).d[0] = LIST
		ps2_cpu.reg(&ps2_cpu.state.r, 5).d[0] = 1
		kernel.syscall(SIF_PC)
		for w, i in ([]u32{0x00000029, 0x03e00008, 0}) {
			mem.wr32(PS2_FUNC + 4 * u32(i), w)
		}
		for _ in 0 ..< 2 {
			ps2.interp_call(PS2_FUNC)
		}
	case:
		os.exit(2)
	}
	for _ in 1 ..= core.frames + 3 {
		vblank()
	}
	os.exit(1)
}

// The still and deaf stretches (see the header), after test_stretches'
// samples, from vblank n.
@(private = "file")
test_still :: proc(n: ^u64, ram: []u8) {
	name := "still"
	S :: core.COMPAT_SAMPLE
	core.compat.stretches_n, core.compat.stretches_other, core.compat.runs = 0, 0, {}
	gray, white: [32 * 16]u32
	slice.fill(gray[:], 0x00646464)
	slice.fill(white[:], 0x00ffffff)
	gray2, white2 := gray, white
	gray2[0], white2[0] = 0x00ffffff, 0
	wide: [48 * 16]u32
	slice.fill(wide[:], 0x00ffffff)
	sample :: proc(n: ^u64, ram: []u8, px: []u32, w: int) {
		n^ += core.COMPAT_SAMPLE
		ram[0] += 1
		core.compat_sample(n^, px, w, w, 16)
	}
	n0 := n^
	core.input.script_started = 0
	// Still: gray at 1, then one pixel on and off 2..7 with no press.
	sample(n, ram, gray[:], 32)
	for k in 2 ..= 7 {sample(n, ram, gray2[:] if k % 2 == 0 else gray[:], 32)}
	// Deaf: white at 8 starts again; a press starts at 10.
	sample(n, ram, white[:], 32)
	for k in 9 ..= 14 {
		if k == 10 {core.input.script_started += 1}
		sample(n, ram, white2[:] if k % 2 == 0 else white[:], 32)
	}
	// A wider picture at 15 ends it; the same picture 16..21 is frozen.
	for _ in 15 ..= 21 {sample(n, ram, wide[:], 48)}
	want := []core.Compat_Stretch{{"still", n0 + S, n0 + 7 * S}, {"deaf", n0 + 8 * S, n0 + 14 * S}, {"frozen", n0 + 15 * S, n0 + 21 * S}}
	l := core.compat_line()
	check(name, slice.equal(l.stretches, want) && l.stretches_other == 0, fmt.tprint("stretches:", l.stretches, "from", n0))
	core.input.script_started = 0
}

// Probes (see the header), after test_still's samples, from vblank n.
@(private = "file")
test_probe :: proc(n: ^u64, ram: []u8) {
	name := "probe"
	S :: core.COMPAT_SAMPLE
	EVERY :: core.COMPAT_STRETCH
	key := core.env_name("COMPAT_PROBE")
	for c in ([]struct {v: string, every: u64, ok: bool}{{"", core.COMPAT_PROBE, true}, {"0", 0, true}, {"600", 600, true}, {"x", 0, false}}) {
		os.set_env(key, c.v)
		every, ok := core.compat_probe_setting()
		check(name, every == c.every && ok == c.ok, fmt.tprint("PS_COMPAT_PROBE", c.v))
	}
	os.unset_env(key)
	a, b: [10000]u8
	b[0], b[4095], b[9999] = 1, 2, 3
	check(name, core.compat_bytes_differ(a[:], b[:]) == 3, "bytes differ")
	core.compat.stretches_n, core.compat.stretches_other, core.compat.runs = 0, 0, {}
	core.compat.probe_every = EVERY
	pc: u32 = 0x00300000
	// A sample: a new entry pc (new), an IRX load (load), or quiet; true
	// when a probe is due at it.
	sample :: proc(n: ^u64, ram: []u8, pc: ^u32, new, load: bool) -> bool {
		n^ += S
		ram[0] += 1
		core.compat_entry(0x00200000) // seen before: still quiet
		if new {
			core.compat_entry(pc^)
			pc^ += 4
		}
		if load {core.compat_code_load()}
		core.compat_sample(n^, nil, 0, 0, 0)
		return core.compat_probe_due(n^)
	}
	probe :: proc(n: u64, changed: []int) {
		core.compat_probe_begin()
		insns := core.compat.interp_insns
		core.compat.interp_insns += 100
		core.compat_entry(0x00400000) // not counted
		core.compat_code_load()
		core.compat_probe_end(n, changed)
		check("probe", core.compat.interp_insns == insns && core.compat.quiet_new == 0 && core.compat.quiet_loads == 0, "nothing counted")
	}
	// changed per COMPAT_PROBE_BRANCHES entry after the first: Start, Cross,
	// Circle, Up, Down, the left stick.
	#assert(len(core.COMPAT_PROBE_BRANCHES) == 7)
	deaf := []int{0, 64, 3, 0, 0, 0}
	heard := []int{0, 65, 0, 0, 0, 0}
	stick := []int{0, 0, 3, 0, 0, 65}
	check(name, !sample(n, ram, &pc, true, false), "new pc")
	quiet_from := n^
	// Quiet from the next sample: a probe EVERY vblanks after this one.
	due: [dynamic]u64
	defer delete(due)
	for _ in 0 ..< 3 * EVERY / S {
		if sample(n, ram, &pc, false, false) {append(&due, n^)}
	}
	check(name, len(due) == 3 && due[0] == quiet_from + EVERY && due[1] == due[0] + EVERY && due[2] == due[1] + EVERY, fmt.tprint("due", due[:], "quiet from", quiet_from))
	if len(due) != 3 {return}
	// Probes at those vblanks, replayed in order: deaf, deaf, heard.
	core.compat.runs[.Stuck], core.compat.deaf_at = {}, 0
	core.learn.cpus = {.Ee}
	core.compat_probe_begin()
	check(name, core.compat.probing && core.learn.cpus == {} && core.host_writes_off && !core.compat_sample_due(S), "held while probing")
	// A branch's vblanks: a heartbeat to COMPAT_PROGRESS every
	// COMPAT_PROGRESS_EVERY, each a value not written before.
	{
		dir, derr := os.make_directory_temp("", "ps_compat_beat_*", context.temp_allocator)
		check(name, derr == nil, "beat: temp directory")
		path := fmt.tprintf("%s/progress", dir)
		f, ferr := os.open(path, {.Read, .Write, .Create, .Trunc}, os.Permissions_Default_File)
		check(name, ferr == nil, "beat: progress file")
		core.compat.progress = f
		seen: [dynamic]u64
		defer delete(seen)
		for i in 1 ..= 3 * core.COMPAT_PROGRESS_EVERY {
			core.compat_probe_beat()
			if i % core.COMPAT_PROGRESS_EVERY != 0 {continue}
			b: [8]u8
			_, _ = os.read_at(f, b[:], 0)
			v := u64(b[0]) | u64(b[1]) << 8 | u64(b[2]) << 16 | u64(b[3]) << 24 | u64(b[4]) << 32 | u64(b[5]) << 40 | u64(b[6]) << 48 | u64(b[7]) << 56
			check(name, v >> 63 == 1 && !slice.contains(seen[:], v), fmt.tprintf("beat %d: %x", i, v))
			append(&seen, v)
		}
		core.compat.progress = nil
		os.close(f)
		os.remove_all(dir)
	}
	core.compat_probe_end(due[0], deaf)
	check(name, !core.compat.probing && core.learn.cpus == {.Ee} && !core.host_writes_off, "set back after")
	core.learn.cpus = {}
	stuck :: proc() -> [dynamic]core.Compat_Stretch {
		out := make([dynamic]core.Compat_Stretch, context.temp_allocator)
		for s in core.compat_line().stretches {
			if s.kind == "stuck" {append(&out, s)}
		}
		return out
	}
	check(name, len(stuck()) == 0, "one deaf probe")
	probe(due[1], deaf)
	want := []core.Compat_Stretch{{"stuck", due[0], due[1]}}
	check(name, slice.equal(stuck()[:], want), fmt.tprint("two deaf probes:", stuck()))
	probe(due[2], heard)
	check(name, slice.equal(stuck()[:], want), fmt.tprint("heard:", stuck()))
	// One deaf probe, then an IRX load: no stretch.
	probe(due[2] + EVERY, deaf)
	sample(n, ram, &pc, false, true)
	probe(due[2] + 2 * EVERY, deaf)
	check(name, slice.equal(stuck()[:], want) && core.compat.deaf_at == due[2] + 2 * EVERY, fmt.tprint("after a load:", stuck()))
	// Only the stick moved RAM: heard, so the deaf probe before stays alone.
	probe(due[2] + 3 * EVERY, stick)
	check(name, slice.equal(stuck()[:], want) && core.compat.deaf_at == 0, fmt.tprint("stick:", stuck()))
	core.compat.probe_every = 0
}

// Samples of 4x2 pictures in process: black (display off, or every pixel
// black), A or B (lit, different), with main RAM moved (fresh) or not.
@(private = "file")
test_stretches :: proc() {
	name := "stretches"
	S :: core.COMPAT_SAMPLE
	ram: [16]u8
	core.compat.on = true
	core.compat.ram = ram[:]
	dark := [8]u32{0xff000000, 0, 0, 0, 0, 0, 0, 0} // only the unused bits
	a := [8]u32{0, 0, 0, 0, 0, 0x00102030, 0, 0}
	b := [8]u32{0x00ffffff, 0, 0, 0, 0, 0, 0, 0}
	n: u64
	sample :: proc(n: ^u64, ram: []u8, px: []u32, fresh: bool) {
		n^ += core.COMPAT_SAMPLE
		if fresh {ram[0] += 1}
		core.compat_sample(n^ - 1, px, 4, 4, 2) // not a sample: nothing
		core.compat_sample(n^, px, 4, 4, len(px) > 0 ? 2 : 0)
	}
	// Sample k is vblank k*S. Black short: display off 1..6 (5*S), then A.
	for _ in 0 ..< 6 {sample(&n, ram[:], nil, true)}
	sample(&n, ram[:], a[:], true)
	// Black exactly: dark pixels 8..14 (6*S), then B at 15.
	for _ in 0 ..< 7 {sample(&n, ram[:], dark[:], true)}
	sample(&n, ram[:], b[:], true)
	// Frozen exactly: B again 16..21, so 15..21; then A at 22 and again
	// 23..27, frozen short (22..27).
	for _ in 0 ..< 6 {sample(&n, ram[:], b[:], true)}
	sample(&n, ram[:], a[:], true)
	for _ in 0 ..< 5 {sample(&n, ram[:], a[:], true)}
	// RAM still short: B at 28, RAM held 29..33 (28..33), the pictures
	// taking turns; RAM moves at 34, then held 35..40 (34..40), on at the
	// end.
	sample(&n, ram[:], b[:], true)
	for _ in 0 ..< 5 {sample(&n, ram[:], b[:] if n % (2 * S) == 0 else a[:], false)}
	sample(&n, ram[:], a[:], true)
	for _ in 0 ..< 6 {sample(&n, ram[:], b[:] if n % (2 * S) == 0 else a[:], false)}
	want := []core.Compat_Stretch{{"black", 8 * S, 14 * S}, {"frozen", 15 * S, 21 * S}, {"ram_still", 34 * S, 40 * S}}
	l := core.compat_line()
	check(name, slice.equal(l.stretches, want) && l.stretches_other == 0, fmt.tprint("stretches:", l.stretches, "frames", n))
	test_still(&n, ram[:])
	test_probe(&n, ram[:])
	check(name, core.compat_sample_near(S - 10, 10) && !core.compat_sample_near(S - 11, 10) && core.compat_sample_near(S, 10) && !core.compat_sample_due(0), "sample timing")
	core.compat.on = false
	check(name, !core.compat_sample_due(S) && !core.compat_sample_near(S, 10), "sampling outside COMPAT")
}
