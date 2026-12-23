package r5900_isa

// The slot of cpu.Cpu's register file that holds GPR n. Native code reaches
// the state's first 14 slots with a one-byte displacement (recomp/r5900
// native.odin STATE_SLOT), so they hold the GPRs that the recompiled code
// of NT, GT4 and Jak, summed, accesses most: v0-t1 (r2-r9), sp, s0, ra,
// s1-s3. The others take the slots those six left. Each pair swaps, so the
// table is its own inverse: the GPR in slot k is GPR_SLOT[k].
//
// One table for every game: state files, the interpreter, the kernel and
// all native code agree on it. A change to it changes the state layout
// (cpu.Gpr_File) and every blob (core NATIVE_VERSION).
GPR_SLOT :: [32]u8 {
	29, 16, 2, 3, 4, 5, 6, 7, 8, 9, 31, 17, 18, 19, 14, 15,
	1, 11, 12, 13, 20, 21, 22, 23, 24, 25, 26, 27, 28, 0, 30, 10,
}

// GPR_SLOT in memory, for an index known only at run time (a constant
// array indexed so is copied first).
@(rodata)
gpr_slot := GPR_SLOT

#assert(GPR_SLOT[GPR_SLOT[29]] == 29 && GPR_SLOT[GPR_SLOT[10]] == 10)

// FCR31's bits a CTC1 stores (the condition, and the cause and sticky flags),
// and those that always read as one. Measured: ps2autotests cpu/ee_fpu/fcr.
FCR31_WRITE :: 0x0083c078
FCR31_ONES :: 0x01000001
