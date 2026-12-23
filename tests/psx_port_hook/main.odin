// A port's hooks on functions no recompiled code stands for (psx/cpu
// hook.odin), on an interpreter of the test's, plain and with
// -define:PS_FLAT=true:
//
//   - without hook_unseen both hooks refuse an address in no table, as a
//     native port's must;
//   - an executable's function: its hook runs on a call, its original is
//     the interpreter; a word of zero is refused;
//   - an overlay's: its hook runs only while its id is at the slot, two
//     overlays' at one address each run their own, a second hook on one
//     chains to the first, before the overlay was ever in and after;
//   - code changed under the overlay's id (its first words) runs unhooked;
//   - a mod's hooks (cpu.mod_install) on both functions go around the
//     port's, installed before the overlay was ever called.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "ps:core"
import cpu "ps:psx/cpu"

EXE :: 0x80010000
NONE :: 0x80010100 // no code
SLOT :: 0x80100000
OVL :: 0x80100100
OVL_M :: 0x80100200 // the one a mod hooks too
A :: 0x3c010001
B :: 0x3c010002
M_BEFORE :: 0x80180000
M_AFTER :: 0x80180010

CODE := [4]u32{0x27bdffe8, 0xafbf0010, 0xafb00014, 0}

failed: int
log: [dynamic]string
orig: [5]cpu.Func_Proc

check :: proc(ok: bool, what: string, loc := #caller_location) {
	if ok {return}
	fmt.eprintfln("FAIL psx_port_hook: %s (line %d)", what, loc.line)
	failed += 1
}

put :: proc(addr, w: u32) {(^u32le)(&cpu.ram[addr & 0x1fffff])^ = u32le(w)}

call :: proc(addr: u32, want: string, loc := #caller_location) {
	clear(&log)
	cpu.state.r[29], cpu.state.r[31] = 0x801ffe00, 0x80001234
	cpu.call(addr)
	got := strings.join(log[:], " ", context.temp_allocator)
	check(got == want, fmt.tprintf("call %08x: got %q, want %q", addr, got, want), loc)
}

main :: proc() {
	cpu.interp_run = proc(start: u32) {append(&log, fmt.aprintf("i%x", start & 0xfffff))}
	for a in ([3]u32{EXE, OVL, OVL_M}) {for w, i in CODE {put(a + u32(i) * 4, w)}}
	put(SLOT, 0)

	exe :: proc() {append(&log, "exe"); orig[0]()}
	a1 :: proc() {append(&log, "a1"); orig[1]()}
	a2 :: proc() {append(&log, "a2"); orig[2]()}
	b1 :: proc() {append(&log, "b1"); orig[3]()}
	m1 :: proc() {append(&log, "m1"); orig[4]()}
	ok: bool
	_, ok = cpu.hook(EXE, exe); check(!ok, "hook refused with hook_unseen off")
	_, ok = cpu.hook_overlay(OVL, SLOT, A, a1); check(!ok, "hook_overlay refused with hook_unseen off")

	cpu.hook_unseen = true
	_, ok = cpu.hook(NONE, exe); check(!ok, "no code there")
	orig[0], ok = cpu.hook(EXE, exe); check(ok, "hook")
	orig[1], ok = cpu.hook_overlay(OVL, SLOT, A, a1); check(ok, "hook_overlay A")
	orig[3], ok = cpu.hook_overlay(OVL, SLOT, B, b1); check(ok, "hook_overlay B")
	orig[4], ok = cpu.hook_overlay(OVL_M, SLOT, A, m1); check(ok, "hook_overlay under a mod")

	call(EXE, "exe i10000")
	call(OVL, "i100")
	put(SLOT, A); call(OVL, "a1 i100")
	put(SLOT, B); call(OVL, "b1 i100")
	put(SLOT, A); call(OVL, "a1 i100")
	orig[2], ok = cpu.hook_overlay(OVL, SLOT, A, a2); check(ok, "a second hook on A")
	call(OVL, "a2 a1 i100")
	put(OVL + 4, 0x1234); call(OVL, "i100")
	put(OVL + 4, CODE[1]); call(OVL, "a2 a1 i100")

	cpu.register_funcs({
		{M_BEFORE, proc() {append(&log, "m<")}},
		{M_AFTER, proc() {append(&log, "m>")}},
	})
	cpu.mod_sp = 0x801f0000
	mods := []core.Mod_Manifest{{id = "m"}}
	before := []core.Mod_Fn{{fn = M_BEFORE}}
	after := []core.Mod_Fn{{fn = M_AFTER}}
	chains := []core.Mod_Chain{
		{key = {addr = EXE, sig = CODE}, before = before, after = after},
		{key = {addr = OVL_M, slot = SLOT, id = A, sig = CODE}, before = before, after = after},
	}
	check(cpu.mod_install(mods, chains) == "", "mod_install")
	call(EXE, "m< exe i10000 m>")
	call(OVL_M, "m< m1 i200 m>")
	put(SLOT, B); call(OVL_M, "i200")

	if failed > 0 {os.exit(1)}
	fmt.println("psx_port_hook: ok")
}
