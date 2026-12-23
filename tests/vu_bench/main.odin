// How fast the native backend's VU1 loops run: four loops written for this
// (transform with a perspective divide, three-light diffuse, clip flags with
// a branch, GIF packing), each compiled by recomp/vu native_program as a
// disc's are, loaded with the runtime's imports and run over 80 vertices,
// and the light loop unrolled 20 and 40 times, for an engine that compiles
// a long function late or badly.
// Each loop's memory, registers and flags are first checked against the
// interpreter's, then it is timed: nanoseconds a vertex, the fastest of
// many rounds, the first round's (the engine still tiering up) and the bytes
// of the loop's module. The numbers are this host's, not a test: only a
// result that differs from the interpreter's fails it.
//
//   odin run tests/vu_bench -collection:ps=. -o:speed
//   odin build tests/vu_bench -collection:ps=. -o:speed -target:wasi_wasm32 \
//       -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table \
//       --growable-table --shared-memory --import-memory --export-memory \
//       --max-memory=4294967296" -out:vu_bench.wasm
//   node tests/vu_bench/run.mjs vu_bench.wasm                 (V8)
//   jsc -m tests/vu_bench/run.mjs -- vu_bench.wasm            (Safari's engine)
package main

import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:time"
import "ps:core"
import "ps:ps2"
import "ps:ps2/vu"
import "ps:recomp/native"
import "ps:recomp/r5900"
import rvu "ps:recomp/vu"
import "ps:tests/rng"
import P "ps:tests/vu_programs"

VERTS :: 80
BUDGET :: 1 << 20
REPS :: 50
LOOP_MS :: 700

@(private = "file")
Pair :: [2]u32 // lower, upper

// Upper op fn with a dest mask; bc in ft's lane is fn's low bits.
@(private = "file")
up :: proc(fn, dest, fd, fs, ft: u32) -> u32 {return dest << 21 | ft << 16 | fs << 11 | fd << 6 | fn}
usp :: P.upper_sp // (key, dest, ft, fs)
lsp :: P.lower_sp // (key, dest, ft, fs)
lop :: P.lower_op // (op, dest, ft, fs, imm)

@(private = "file")
XYZW :: 15
@(private = "file")
XYZ :: 14
N :: P.NOP_U
L :: P.NOP_L
// ACC forms' keys, and the broadcast upper ops, x's.
@(private = "file")
MULA, MADDA, MULA_V, MADDA_V, FTOI :: 0x18, 0x08, 0x2a, 0x29, 0x14
@(private = "file")
ADDb, MADDb, MAXb, MINIb, MULb :: 0x00, 0x08, 0x10, 0x14, 0x18

@(private = "file")
back :: proc(at, to: int) -> u32 {return u32(to - at - 1) & 0x7ff}

// vi1 the input, vi2 the output, vi3 the count, less one: a pair of
// decrement and branch with the branch a pair past the write.
@(private = "file")
loop_end :: proc(p: ^[dynamic]Pair, extra: ..Pair) {
	append(p, Pair{lop(0x40, 0, 3, 3, 0x1f << 6 | P.IADDI), N})
	append(p, ..extra)
	if len(extra) == 0 {append(p, Pair{L, N})}
	append(p, Pair{lop(P.IBNE, 0, 3, 0, back(len(p), 0)), N}, Pair{L, N})
	append(p, Pair{L, N | P.E_BIT}, Pair{L, N})
}

@(private = "file")
transform :: proc() -> (p: [dynamic]Pair) {
	append(&p, Pair{lsp(P.LQI, XYZW, 1, 1), N})
	append(&p, Pair{L, usp(MULA, XYZW, 1, 20)})
	append(&p, Pair{L, usp(MADDA + 1, XYZW, 1, 21)})
	append(&p, Pair{L, usp(MADDA + 2, XYZW, 1, 22)})
	append(&p, Pair{L, up(MADDb + 3, XYZW, 2, 23, 1)})
	append(&p, Pair{lsp(P.DIV, 0b1111, 2, 0), N})
	append(&p, Pair{lsp(P.WAITQ, 0, 0, 0), N})
	append(&p, Pair{L, up(P.MULq, XYZ, 2, 2, 0)})
	append(&p, Pair{L, usp(MULA + 3, XYZW, 0, 25)})
	append(&p, Pair{L, up(P.MADD, XYZ, 3, 2, 24)})
	append(&p, Pair{L, usp(FTOI + 1, XYZW, 3, 3)})
	append(&p, Pair{lsp(P.SQI, XYZW, 2, 3), N})
	loop_end(&p)
	return
}

@(private = "file")
light :: proc() -> (p: [dynamic]Pair) {
	light_body(&p)
	loop_end(&p)
	return
}

// The light loop unrolled: programs of about 290 and 570 pairs, the second
// past recomp/vu's WASM_VU_INLINE_PAIRS.
@(private = "file")
light20 :: proc() -> (p: [dynamic]Pair) {
	for _ in 0 ..< 20 {light_body(&p)}
	loop_end(&p)
	return
}
@(private = "file")
light40 :: proc() -> (p: [dynamic]Pair) {
	for _ in 0 ..< 40 {light_body(&p)}
	loop_end(&p)
	return
}

@(private = "file")
light_body :: proc(p: ^[dynamic]Pair) {
	append(p, Pair{lsp(P.LQI, XYZW, 1, 1), N}) // the normal
	append(p, Pair{L, usp(MULA, XYZW, 1, 20)}) // N . L for three lights
	append(p, Pair{L, usp(MADDA + 1, XYZW, 1, 21)})
	append(p, Pair{L, up(MADDb + 2, XYZW, 2, 22, 1)})
	append(p, Pair{L, up(MAXb, XYZ, 2, 2, 0)})
	append(p, Pair{L, usp(MULA, XYZW, 2, 26)}) // the lights' colours
	append(p, Pair{L, usp(MADDA + 1, XYZW, 2, 27)})
	append(p, Pair{L, usp(MADDA + 2, XYZW, 2, 28)})
	append(p, Pair{lsp(P.LQI, XYZW, 4, 1), up(MADDb + 3, XYZW, 3, 29, 0)}) // ambient, and the vertex colour
	append(p, Pair{L, up(P.MUL, XYZ, 3, 3, 4)})
	append(p, Pair{L, up(MINIb + 3, XYZ, 3, 3, 30)}) // 255 at most
	append(p, Pair{lsp(P.MOVE, 0b0001, 3, 4), N})
	append(p, Pair{L, usp(FTOI, XYZW, 3, 3)})
	append(p, Pair{lsp(P.SQI, XYZW, 2, 3), N})
}

@(private = "file")
clip :: proc() -> (p: [dynamic]Pair) {
	append(&p, Pair{lsp(P.LQI, XYZW, 1, 1), N})
	append(&p, Pair{L, usp(MULA, XYZW, 1, 20)})
	append(&p, Pair{L, usp(MADDA + 1, XYZW, 1, 21)})
	append(&p, Pair{L, usp(MADDA + 2, XYZW, 1, 22)})
	append(&p, Pair{lop(P.IADDIU, 0, 5, 0, 0), up(MADDb + 3, XYZW, 2, 23, 1)})
	append(&p, Pair{L, usp(P.CLIP, XYZ, 2, 2)}) // against +-w
	append(&p, Pair{L, up(P.ADD, XYZW, 6, 2, 25)}) // MAC for the FMAND
	append(&p, Pair{L, up(MULb + 3, XYZ, 7, 2, 24)})
	append(&p, Pair{L, up(ADDb + 3, XYZ, 7, 7, 25)})
	append(&p, Pair{0x12 << 25 | 0x3ffff, N}) // FCAND of the last three vertices, into vi1
	append(&p, Pair{L, N})
	append(&p, Pair{lop(P.IADDIU, 0, 6, 8, 0), N})
	append(&p, Pair{L, N})
	append(&p, Pair{P.fmand(7), N})
	append(&p, Pair{lsp(P.SQI, XYZW, 2, 7), N})
	append(&p, Pair{lsp(P.ISWR, 0b0001, 7, 2), N})
	loop_end(&p)
	return
}

@(private = "file")
pack :: proc() -> (p: [dynamic]Pair) {
	append(&p, Pair{lsp(P.LQI, XYZW, 1, 1), N}) // ST, colour, position
	append(&p, Pair{lsp(P.LQI, XYZW, 2, 1), N})
	append(&p, Pair{lsp(P.LQI, XYZW, 3, 1), N})
	append(&p, Pair{lop(P.ILW, 0b0001, 6, 1, 0x7ff), up(P.MULi, XYZW, 2, 2, 0)})
	append(&p, Pair{lsp(P.DIV, 0b1111, 3, 0), usp(MULA + 3, XYZW, 0, 25)})
	append(&p, Pair{L, up(P.MADD, XYZW, 3, 3, 24)})
	append(&p, Pair{lsp(P.MR32, XYZW, 5, 1), usp(FTOI, XYZW, 2, 2)})
	append(&p, Pair{L, usp(FTOI + 1, XYZW, 3, 3)})
	append(&p, Pair{lsp(P.WAITQ, 0, 0, 0), N})
	append(&p, Pair{lop(P.IADDIU, 0, 6, 6, 0x7ff), up(P.MULq, XYZ, 1, 1, 0)})
	append(&p, Pair{lsp(P.SQI, XYZW, 2, 1), N})
	append(&p, Pair{lsp(P.SQI, XYZW, 2, 2), N})
	append(&p, Pair{lsp(P.SQI, XYZ, 2, 3), N})
	append(&p, Pair{lop(P.ISW, 0b0001, 6, 2, 0x7ff), N})
	loop_end(&p)
	// Never reached: with an XGKICK in the program its stores test a
	// pending kick, as a game's do.
	append(&p, Pair{lsp(0x6c, 0, 0, 2), N}, Pair{L, N | P.E_BIT}, Pair{L, N})
	return
}

@(private = "file")
Loop :: struct {
	name:  string,
	words: []u32,
	code:  core.Native_Code,
	bytes: int,
	each:  u16, // vertices a pass
}

main :: proc() {
	context.random_generator = rng.generator()
	arch := native.Arch(core.NATIVE_ARCH)
	vu.vu_init()
	makers := [?]proc() -> [dynamic]Pair{transform, light, clip, pack, light20, light40}
	names := [?]string{"transform", "light", "clip", "pack", "light20", "light40"}
	each := [?]u16{1, 1, 1, 1, 20, 40} // vertices a pass
	fails := 0
	for make_loop, k in makers {
		pairs := make_loop()
		// FCAND writes vi1, the input pointer: the clip loop keeps its own
		// in vi8, so its LQI's register is renamed there.
		words := make([]u32, 2 * len(pairs))
		for p, i in pairs {words[2 * i], words[2 * i + 1] = p[0], p[1]}
		if names[k] == "clip" {words[0] = lsp(P.LQI, XYZW, 1, 8)}
		a := r5900.native_asm(arch)
		slow: map[string]int
		kept := P.status_kept(words, .VU1)
		off := rvu.native_program(&a, words, nil, {0}, .VU1, kept, &slow, timed = names[k] == "pack")
		for key, n in slow {fmt.eprintfln("FAIL vu_bench: %s calls the interpreter for %s (%d)", names[k], key, n); fails += 1}
		ranges := make([]native.Blob_Range, 1)
		ranges[0] = {0, words}
		blob := native.make_blob(&a, nil, {}, {{.Vu1, 0, u32(off), ranges}})
		code, err := core.native_load(blob, ps2.native_imports())
		if err != "" {
			fmt.eprintln("FAIL vu_bench: native_load:", err)
			os.exit(1)
		}
		if !run_loop({names[k], words, code, len(blob), each[k]}, kept) {fails += 1}
	}
	if fails > 0 {os.exit(1)}
}

@(private = "file")
run_loop :: proc(l: Loop, kept: u32) -> bool {
	v := &vu.vu1
	nr := &vu.native_run[1]
	mem := ([^]u32)(raw_data(v.mem))[:len(v.mem) / 4]
	init: vu.Vu = v^
	rand.reset(0x5eed)
	for r in 1 ..< 32 {for lane in 0 ..< 4 {init.vf[r].f[lane] = rand.float32_range(-1, 1)}}
	init.vf[0].f = {0, 0, 0, 1}
	init.vf[23].f[3] = 5 // w stays off 0
	init.vf[24].f = {320, 224, 8388607, 0}
	init.vf[25].f = {2048, 2048, 8388607, 0}
	init.vf[30].f = 255
	init.vi = {}
	init.vi[1], init.vi[2], init.vi[3] = 0, 512, VERTS / l.each
	init.vi[8] = 0
	init.vi[15] = 0x00f0
	init.i = 128
	for &w, i in mem {w = transmute(u32)(rand.float32_range(-2, 2)) if i % 4 != 3 else 0x3f800000}
	mem_init := slice.clone(mem)
	defer delete(mem_init)
	for &b in v.micro {b = 0}
	copy(([^]u32)(&v.micro[0])[:len(l.words)], l.words)
	vu.vu1_micro_touch()

	init.pend, init.mac_lazy = 0, 0
	v^ = init
	vu.vu1_start(0) // no program is registered: the interpreter
	want := v^
	mem_want := slice.clone(mem)
	defer delete(mem_want)

	run := cast(proc())rawptr(l.code.base + uintptr(l.code.spans[0].off))
	copy(mem, mem_init)
	v^ = init
	nr.pc, nr.budget = 0, BUDGET
	run()
	if u32(nr.pc) & 0x80000000 != 0 {vu.vu_drain(v)}
	vu.vu_settle(v)
	vu.vu_settle(&want)
	same := slice.equal(mem, mem_want) && v.vi == want.vi && v.acc.u == want.acc.u && v.mac == want.mac && v.clip == want.clip
	same &&= transmute(u32)v.q == transmute(u32)want.q && (v.status ~ want.status) & kept == 0
	for r in 0 ..< 32 {same &&= v.vf[r].u == want.vf[r].u}
	if !same {fmt.eprintfln("FAIL vu_bench: %s differs from the interpreter", l.name)}

	// Short rounds, the fastest kept, so another process's share of the
	// CPU falls out.
	best, first := f64(1e30), f64(0)
	for t0, r := time.tick_now(), 0; time.duration_milliseconds(time.tick_since(t0)) < LOOP_MS; r += 1 {
		t := time.tick_now()
		for _ in 0 ..< REPS {
			v.vi, v.pend = init.vi, 0
			nr.pc, nr.budget = 0, BUDGET
			run()
		}
		ns := time.duration_nanoseconds(time.tick_since(t))
		best = min(best, f64(ns) / (REPS * VERTS))
		if r == 0 {first = f64(ns) / (REPS * VERTS)}
	}
	fmt.printfln("%-10s %7.2f ns/vertex (first %d runs %7.2f), %d pairs, module %d bytes, %s", l.name, best, REPS, first,
		len(l.words) / 2, l.bytes, same ? "same as the interpreter" : "DIFFERS")
	return same
}
