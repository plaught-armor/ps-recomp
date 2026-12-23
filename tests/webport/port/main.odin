// A port of the test's program (../disc), for the web build of one
// (docs/porting.md, "On the web"): it hooks functions of the executable and
// of an overlay, and checks each vblank what the program noted in STATUS.
// It says so on stderr, a line each time a thing is first seen, for run.mjs:
//
//   webport: <what> through the interpreter | converted code
//   webport: ok <frames>       every REPORT frames that all were right
//   webport: FAIL <what>
//
// The hooks count their calls and note whether the original ran converted
// code: in the blob made before the run (the executable's), or loaded
// mid-run (the overlay's, learned as it ran).
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "ps:play"
import cpu "ps:psx/cpu"
import host "ps:psx/host"

ADD :: 0x80011000
LOOP :: 0x80011200
CHANGE :: 0x80012000
SLOT :: 0x80100000
OVL_A :: 2 // the overlay's id; the other's is 3
TWICE :: 0x80100010
STATUS :: 0x80020000

REPORT :: 120

PORT := play.Port {
	name     = "Test port",
	serial   = "TEST-00001",
	release  = "the test disc",
	recomp   = #load("recomp.tsv", string),
	funcs    = #load("funcs.tsv", string),
	patches  = #load("patches.tsv", string),
	setup    = setup,
	hooks    = hooks,
}

main :: proc() {
	os.exit(play.run_port(os.args, &PORT))
}

Hook :: enum {
	Add,
	Loop,
	Change,
	Twice,
}

orig: [Hook]cpu.Func_Proc
calls: [Hook]int
// What each hook's original ran, as said: 0 nothing, 1 the interpreter, 2
// converted code.
said: [Hook]int
extra: u32 = 1000
// The frame the run ends at, 0 never.
end: u32
frames, bad: int
last: u32

setup :: proc() -> bool {
	for kv in play.port_settings() {
		v, ok := strconv.parse_uint(kv[1], 10)
		if !ok {continue}
		switch kv[0] {
		case "add.extra": extra = u32(v)
		case "end.after": end = u32(v)
		}
	}
	// A file of the port's own, kept with the disc's data.
	path, _ := filepath.join({play.port_dir(), "webport.txt"}, context.temp_allocator)
	runs := 0
	if text, err := os.read_entire_file(path, context.temp_allocator); err == nil {
		runs, _ = strconv.parse_int(string(text), 10)
	}
	if err := os.write_entire_file(path, transmute([]u8)fmt.tprint(runs + 1)); err != nil {return false}
	fmt.eprintfln("webport: run %d, extra %d", runs + 1, extra)
	return true
}

hooks :: proc() -> (ok: bool) {
	// The patch (patches.tsv) holds in converted code alone.
	cpu.host_camera = true
	orig[.Add] = cpu.hook(ADD, proc() {
		run(.Add, ADD)
		cpu.state.r[2] += extra
	}) or_return
	orig[.Loop] = cpu.hook(LOOP, proc() {run(.Loop, LOOP)}) or_return
	orig[.Change] = cpu.hook(CHANGE, proc() {run(.Change, CHANGE)}) or_return
	orig[.Twice] = cpu.hook_overlay(TWICE, SLOT, OVL_A, proc() {
		run(.Twice, TWICE)
		cpu.state.r[2] += 5
	}) or_return
	host.vblank_hook = vblank
	return true
}

run :: proc(h: Hook, addr: u32) {
	calls[h] += 1
	before := cpu.learned_hits
	orig[h]()
	how := 2 if !cpu.hook_is_unseen(addr) || cpu.learned_hits != before else 1
	if said[h] != how {
		said[h] = how
		fmt.eprintfln("webport: %v through %s", h, "converted code" if how == 2 else "the interpreter")
	}
}

vblank :: proc() {
	n := cpu.lw(STATUS)
	if n == 0 || n == last {return}
	last = n
	good := true
	expect :: proc(good: ^bool, what: string, k: u32, want: u32, or: u32) {
		got := cpu.lw(STATUS + 4 * k)
		if got == want || got == or {return}
		good^ = false
		bad += 1
		if bad <= 20 {fmt.eprintfln("webport: FAIL %s: %d, not %d (frame %d)", what, got, want, last)}
	}
	expect(&good, "add", 1, n + 7 + extra, n + 7 + extra)
	expect(&good, "tail", 2, 2 * n + 1 + extra, 2 * n + 1 + extra)
	expect(&good, "loop", 3, n + 15, n + 15)
	expect(&good, "change", 4, 2 * n, 2 * n)
	expect(&good, "patched", 5, n, n + 100)
	expect(&good, "the overlay's function", 6, 2 * n + 5, 2 * n + 5)
	expect(&good, "the other overlay's", 7, 3 * n, 3 * n)
	if n == REPORT {fmt.eprintfln("webport: the patch %s", "holds" if cpu.lw(STATUS + 20) == n else "does not hold")}
	// Once a frame each, add twice: a loop back to its own first word is
	// not a call.
	if calls != ([Hook]int{.Add = int(2 * n), .Loop = int(n), .Change = int(n), .Twice = int(n)}) && bad < 20 {
		bad += 1
		good = false
		fmt.eprintfln("webport: FAIL calls %v at frame %d", calls, n)
	}
	cpu.sw(STATUS + 64, 1 if bad == 0 else 0)
	if good && bad == 0 {frames += 1}
	if n % REPORT == 0 && bad == 0 {fmt.eprintln("webport: ok", frames)}
	if end != 0 && n >= end {os.exit(0)}
}
