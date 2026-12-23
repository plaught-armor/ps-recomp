// The plain interpreter (psx/cpu/plain.odin), as the console's CPU does it:
// the instruction after a load still sees the register's old value; a
// program's own handler at the exception vector gets an overflow and an
// unaligned load with their Cause, EPC and BadVaddr, one of them in a
// branch's delay slot, and goes on with rfe; a BIOS call is a jump to 0xa0;
// and calls nested 100000 deep, more than a host stack holds, are left by a
// jump back to the first caller.
package main

import "core:fmt"
import "core:os"
import _ "ps:psx"
import cpu "ps:psx/cpu"

CODE :: u32(0x80010000)
DATA :: u32(0x80020000)
SEEN :: u32(0x80021000) // the handler's: Cause, EPC, BadVaddr of each

at: u32

put :: proc(words: ..u32) {
	for w in words {
		cpu.w32(at, w)
		at += 4
	}
}

i :: proc(op, rs, rt: u32, imm: i32) -> u32 {return op << 26 | rs << 21 | rt << 16 | u32(imm) & 0xffff}
r :: proc(fn, rs, rt, rd: u32) -> u32 {return rs << 21 | rt << 16 | rd << 11 | fn}
jal :: proc(a: u32) -> u32 {return 3 << 26 | a >> 2 & 0x3ffffff}

T0, T1, T2, T3, S0, S1, K0, K1, SP, RA :: 8, 9, 10, 11, 16, 17, 26, 27, 29, 31
NOP :: 0

check :: proc(what: string, got, want: u32) {
	if got != want {
		fmt.eprintfln("FAIL psx_plain: %s = %#x, want %#x", what, got, want)
		os.exit(1)
	}
}

run :: proc() {
	cpu.next_event = max(u64) // no video here
	cpu.plain_call(CODE)
}

main :: proc() {
	cpu.plain.on = true
	cpu.state.r[SP] = 0x801ff000
	cpu.w32(DATA, 0x1234)

	at = CODE
	put(
		i(15, 0, T3, 0x8002), // lui t3
		i(9, 0, T0, 7),
		i(35, T3, T0, 0), // lw t0, 0(t3)
		r(0x21, T0, 0, T1), // t1 = t0, still 7
		r(0x21, T0, 0, T2),
		r(8, RA, 0, 0), // jr ra
		NOP,
	)
	run()
	check("a load's delay slot", cpu.state.r[T1], 7)
	check("the one after it", cpu.state.r[T2], 0x1234)

	// Handler: stores the three at s1, s1 += 12, returns past the
	// instruction, or to s0 when it was in a delay slot.
	handler := CODE + 0x1000
	at = handler
	put(
		0x401b6800, // mfc0 k1, Cause
		0x401a7000, // mfc0 k0, EPC
		i(43, S1, K1, 0),
		i(43, S1, K0, 4),
		0x40094000, // mfc0 t1, BadVaddr
		NOP,
		i(43, S1, T1, 8),
		i(1, K1, 0, 3), // bltz k1, delay slot
		i(9, S1, S1, 12),
		r(8, K0, 0, 0), // jr k0
		0x42000010, // rfe
		r(8, S0, 0, 0),
		0x42000010,
	)
	at = 0x80000080
	put(2 << 26 | handler >> 2 & 0x3ffffff, NOP, NOP, NOP)
	cpu.state.r[S1] = SEEN
	cpu.state.r[S0] = CODE + 0x30
	cpu.state.r[T3] = 0x7fffffff
	cpu.state.r[T0] = 1
	at = CODE
	put(
		4 << 26 | 11, // b CODE+0x30
		i(8, T3, T0, 1), // addi t0, t3, 1 overflows in its slot
	)
	at = CODE + 0x30
	put(
		i(9, 0, S0, 0), // s0 = 0
		i(15, 0, S0, 0x8001),
		i(9, S0, S0, 0x50),
		i(15, 0, T3, 0x8002),
		4 << 26 | 3, // b +3
		i(35, T3, T2, 2), // lw t2, 2(t3) in its slot
		NOP,
		NOP,
	)
	at = CODE + 0x50
	put(
		// strlen(DATA + 0x100) through A(1Bh)
		i(9, RA, S0, 0),
		i(9, T3, 4, 0x100),
		i(9, 0, T2, 0xa0),
		r(9, T2, 0, RA), // jalr t2
		i(9, 0, T1, 0x1b),
		r(8, S0, 0, 0),
		NOP,
	)
	for c, n in ([]u8{'c', 'l', 'i', 'f', 'f', 0}) {cpu.w8(DATA + 0x100 + u32(n), c)}
	run()
	check("the overflow's Cause", cpu.r32(SEEN) & 0x8000007c, 0x80000000 | 12 << 2)
	check("its EPC, the branch", cpu.r32(SEEN + 4), CODE)
	check("its register, unchanged", cpu.state.r[T0], 1)
	check("the address error's Cause", cpu.r32(SEEN + 12) & 0x8000007c, 0x80000000 | 4 << 2)
	check("its EPC", cpu.r32(SEEN + 16), CODE + 0x40)
	check("its BadVaddr", cpu.r32(SEEN + 20), DATA + 2)
	check("strlen", cpu.state.r[2], 5)

	// f(n): n -= 1; if n != 0 f(n); else jump to the first caller's link.
	at = CODE
	put(
		i(9, RA, S0, 0),
		i(15, 0, T0, 1),
		i(13, T0, T0, 0x86a0), // 100000
		i(9, T0, T0, -1),
		jal(CODE + 0x0c),
		NOP,
	)
	at = CODE + 0x0c
	put(
		i(9, T0, T0, -1),
		i(5, T0, 0, 3), // bne t0, 0, +3
		NOP,
		r(8, S0, 0, 0),
		NOP,
		jal(CODE + 0x0c),
		NOP,
	)
	run()
	check("the depth left", cpu.state.r[T0], 0)
	fmt.println("ok psx_plain")
}
