// The converted code the speed page (web/speed) times: guest programs run
// through this project's own recompiler, built for wasi_wasm32 with the
// runtime they need, so a phone runs what a game's converted code is.
//
// Two EE programs in C (guest/game.c: a game's logic, and FPU and VU0 maths)
// and one VU1 program (VERTEX: transform, light, clip flags, perspective,
// fixed point, a GIF packet a batch, XGKICK). main puts them in the emulated
// machine, runs each interpreted, converts them to wasm32 there and then
// (r5900.learned_blob, rvu.native_program), links that as the play page does
// (web/native.js) and runs the same laps again: registers, memory, cycle
// counts and packets must match the interpreter's, and the checksums the
// constants below. It prints one line of JSON. The exports then run laps for
// the page to time.
//
// Drawing is not in it: the VU1 packets reach the GIF and the GS's vertex
// queue as XYZ3, which starts no primitive.
//
//   web/speed/build.sh <out dir>        the page
//   node tests/speed/run.mjs <out dir>  the check alone, Node 24 or newer
package main

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:slice"
import "core:strconv"
import "core:strings"
import "ps:core"
import "ps:ps2"
import cpu "ps:ps2/cpu"
import "ps:ps2/mem"
import "ps:ps2/vu"
import "ps:recomp/native"
import "ps:recomp/r5900"
import rvu "ps:recomp/vu"

// ---- the EE programs ----

BASE :: u32(0x00100000)
SP :: u32(0x001ff000)
RA :: u32(0x001fff00)
SEED :: u32(0x5eed0b17)

@(rodata)
GAME := #load("guest/game.words", []u32)
GAME_FUNCS :: #load("guest/game.txt", string)

Ee :: enum u32 {
	Logic,
	Maths,
}

@(rodata)
EE_NAME := [Ee]string{.Logic = "logic", .Maths = "maths"}

// What CHECK_LAPS laps from SEED return, on every machine.
CHECK_LAPS :: 3
@(rodata)
EE_WANT := [Ee]u32{.Logic = 0x7eb66929, .Maths = 0x38b1ca34}

entry: [Ee]u32

// Call a guest program from the host: a0 the seed (0: go on), a1 the laps.
ee_run :: proc(p: Ee, seed, laps: u32) -> (hash: u32, insns: u64) {
	cpu.state.r = {}
	cpu.reg(&cpu.state.r, 29).d[0], cpu.reg(&cpu.state.r, 31).d[0] = u64(SP), u64(RA)
	cpu.reg(&cpu.state.r, 4).d[0], cpu.reg(&cpu.state.r, 5).d[0] = cpu.sx32(seed), cpu.sx32(laps)
	at := cpu.state.cycles
	cpu.call(entry[p])
	return u32(cpu.reg(&cpu.state.r, 2).d[0]), cpu.state.cycles - at
}

// ---- the VU1 program ----

VERTS :: 80 // a batch: one XGKICK
IN :: 16 // quadwords: position, normal, texture coordinates each
OUT :: 300 // the GIF tag, then ST, RGBAQ, XYZ3 each
VU_CHECK :: 4 // batches compared
VU_WANT :: u32(0xe7daabcb)

X, Y, Z, W, XYZ, XYZW :: u32(8), u32(4), u32(2), u32(1), u32(14), u32(15)
UNOP :: u32(0x000002ff)
LNOP :: u32(0x8000033c)
E_BIT :: u32(1 << 30)

up :: proc "contextless" (fn, dest, fd, fs, ft: u32) -> u32 {return dest << 21 | ft << 16 | fs << 11 | fd << 6 | fn}
ua :: proc "contextless" (sp, dest, fs, ft: u32) -> u32 {return dest << 21 | ft << 16 | fs << 11 | (sp >> 2) << 6 | 0x3c | sp & 3}
lo :: proc "contextless" (sp, dest, ft, fs: u32) -> u32 {return 0x40 << 25 | dest << 21 | ft << 16 | fs << 11 | (sp >> 2) << 6 | 0x3c | sp & 3}
li :: proc "contextless" (op, dest, ft, fs, imm: u32) -> u32 {return op << 25 | dest << 21 | ft << 16 | fs << 11 | imm & 0x7ff}

// Upper ops by number: bc forms take the component in ft of the next field.
ADDA_BC, MADDA_BC, MULA_BC :: u32(0), u32(8), u32(24)
MADD_BC, MAX_BC, MINI_BC :: u32(8), u32(16), u32(20)
MULQ, MADD, MULA, CLIP, FTOI0, FTOI4 :: u32(28), u32(41), u32(42), u32(31), u32(20), u32(21)

// VF: 1-4 the matrix's columns, 5-7 the lights' directions by component,
// 8-10 their colours, 11 the ambient, 12 scale, 13 offset, 14 255 in w.
// VI: 2 in, 3 out, 4 count, 5 the packet.
vertex_program :: proc() -> []u32 {
	p := make([dynamic]u32)
	pair :: proc(p: ^[dynamic]u32, l, u: u32) {append(p, l, u)}
	iaddiu :: proc(it, is, imm: u32) -> u32 {return li(0x08, imm >> 11, it, is, imm)}
	lq :: proc(vf, is, off: u32) -> u32 {return li(0x00, XYZW, vf, is, off)}
	sq :: proc(dest, vf, it, off: u32) -> u32 {return li(0x01, dest, it, vf, off)}
	pair(&p, iaddiu(2, 0, IN), UNOP)
	pair(&p, iaddiu(3, 0, OUT + 1), UNOP)
	pair(&p, iaddiu(4, 0, VERTS), UNOP)
	pair(&p, iaddiu(5, 0, OUT), UNOP)
	for k in u32(0) ..< 14 {pair(&p, lq(k + 1, 0, k), UNOP)}
	pair(&p, lq(15, 0, 14), UNOP) // the GIF tag
	pair(&p, sq(XYZW, 15, 5, 0), UNOP)
	loop := len(p) / 2
	pair(&p, lo(0x34, XYZW, 16, 2), UNOP) //                      LQI pos
	pair(&p, lo(0x34, XYZW, 17, 2), ua(MULA_BC + 0, XYZW, 1, 16)) // the vertex through the matrix
	pair(&p, lo(0x34, XYZW, 18, 2), ua(MADDA_BC + 1, XYZW, 2, 16))
	pair(&p, LNOP, ua(MADDA_BC + 2, XYZW, 3, 16))
	pair(&p, LNOP, up(MADD_BC + 3, XYZW, 19, 4, 16))
	pair(&p, LNOP, ua(MULA_BC + 0, XYZW, 5, 17)) // N . each light
	pair(&p, lo(0x38, XYZW, 19, 0), ua(MADDA_BC + 1, XYZW, 6, 17)) // DIV Q, vf0w, vf19w
	pair(&p, LNOP, up(MADD_BC + 2, XYZW, 20, 7, 17))
	pair(&p, LNOP, ua(CLIP, XYZ, 19, 19))
	pair(&p, LNOP, up(MAX_BC + 0, XYZW, 20, 20, 0)) // none below 0
	pair(&p, LNOP, ua(MULA_BC + 0, XYZW, 8, 20)) // the lights' colours
	pair(&p, LNOP, ua(MADDA_BC + 1, XYZW, 9, 20))
	pair(&p, LNOP, ua(MADDA_BC + 2, XYZW, 10, 20))
	pair(&p, 0x12 << 25 | 0x3ffff, up(MADD_BC + 3, XYZW, 21, 11, 0)) // FCAND: this vertex's clip and the two before
	pair(&p, iaddiu(1, 1, 0x7fff), up(MULQ, XYZ, 19, 19, 0)) // bit 15 with any set
	pair(&p, LNOP, up(MULQ, XYZ, 18, 18, 0)) // S/w, T/w, 1/w
	pair(&p, LNOP, ua(MULA_BC + 3, XYZ, 13, 0)) // to the screen
	pair(&p, sq(XYZW, 18, 3, 0), up(MADD, XYZ, 19, 19, 12))
	pair(&p, LNOP, up(MINI_BC + 3, XYZW, 21, 21, 14))
	pair(&p, li(0x05, W, 1, 3, 2), ua(FTOI4, XYZ, 19, 19)) // ISW.w the no-draw bit
	pair(&p, 0x40 << 25 | 4 << 16 | 4 << 11 | 31 << 6 | 0x32, ua(FTOI0, XYZW, 21, 21)) // IADDI vi4 -1
	pair(&p, sq(XYZ, 19, 3, 2), UNOP)
	pair(&p, iaddiu(3, 3, 3), UNOP)
	pair(&p, sq(XYZW, 21, 3, 0x7fe), UNOP) // -2: past the IADDIU
	at := len(p) / 2
	pair(&p, li(0x29, 0, 4, 0, u32(loop - at - 1)), UNOP) // IBNE vi4, vi0
	pair(&p, LNOP, UNOP)
	loop_pairs = len(p) / 2 - loop
	pair(&p, lo(0x6c, 0, 0, 5), UNOP) // XGKICK
	pair(&p, LNOP, UNOP | E_BIT)
	pair(&p, LNOP, UNOP)
	return p[:]
}

loop_pairs: int
vertex: []u32

vq :: proc(at: u32, v: [4]f32) {(cast(^[4]f32)&vu.vu1_mem[16 * at])^ = v}

vu_scene :: proc() {
	slice.zero(vu.vu1_mem[:])
	vu_lap = 0
	vu.vu1.clip = 0 // a strip's first two vertices see the clips before it
	// Three lights' directions, by component, and their colours; w is 0.
	vq(4, {0.57, -0.40, 0.00, 0}); vq(5, {0.57, 0.82, -1.00, 0}); vq(6, {0.57, 0.41, 0.10, 0})
	vq(7, {90, 80, 60, 0}); vq(8, {40, 50, 90, 0}); vq(9, {30, 10, 5, 0}); vq(10, {24, 28, 32, 128})
	vq(11, {320, -224, 32767, 0}); vq(12, {2048, 2048, 32768, 0}); vq(13, {0, 0, 0, 255})
	tag := cast(^[2]u64)&vu.vu1_mem[16 * 14]
	prim := u64(4 | 1 << 3 | 1 << 4) // a strip, shaded and textured
	tag^ = {VERTS | 1 << 15 | 1 << 46 | prim << 47 | 3 << 60, 0xd12}
	for k in 0 ..< u32(VERTS) {
		// A strip bent round a drum, some of it past the screen's edges.
		t := f32(k) * 0.19
		s, c := vu_sin(t), vu_sin(t + 1.5707964)
		vq(IN + 3 * k, {1.6 * c, k & 1 == 0 ? -1.2 : 1.2, 1.6 * s, 1})
		vq(IN + 3 * k + 1, {c, 0, s, 0})
		vq(IN + 3 * k + 2, {t * 0.25, f32(k & 1), 1, 0})
	}
}

// A sine from + and * alone, so every machine makes the same scene.
vu_sin :: proc(t: f32) -> f32 {
	x := t
	for x > 3.1415927 {x -= 6.2831855}
	q := x * x
	return x * (1 - q * (0.16666667 - q * (0.008333333 - q * (0.00019841270 - q * 0.0000027557319))))
}

vu_lap: u32

// Batches of the VU1 program, each with its own matrix; the checksum is of
// the last one's packet.
vu_run :: proc(batches: u32) {
	for _ in 0 ..< batches {
		a := f32(vu_lap & 255) * 0.0245
		s, c := vu_sin(a), vu_sin(a + 1.5707964)
		// Turned round Y, moved 4 back, then a lens; by columns.
		vq(0, {1.3 * c, 0, 1.02 * s, s}); vq(1, {0, 1.8, 0, 0}); vq(2, {-1.3 * s, 0, 1.02 * c, c}); vq(3, {0, 0, 3.8, 4})
		vu_lap += 1
		vu.vu1_start(0)
	}
}

vu_hash :: proc() -> u32 {return hash.crc32(vu.vu1_mem[16 * OUT:][:16 * (1 + 3 * VERTS)])}

// ---- the run ----

failed: int
note: strings.Builder

check :: proc(ok: bool, what: string) {
	if ok {return}
	failed += 1
	fmt.eprintln("FAIL speed:", what)
}

main :: proc() {
	when ODIN_ARCH != .wasm32 {
		fmt.eprintln("tests/speed is built for wasi_wasm32 (web/speed/build.sh)")
	} else {
		ps2.init()
		cpu.state.next_event = max(u64)
		copy(([^]u32)(&mem.ram[BASE])[:len(GAME)], GAME)
		runs: [dynamic]r5900.Learned
		text := string(GAME_FUNCS)
		for line in strings.split_lines_iterator(&text) {
			f := strings.fields(line)
			if len(f) != 3 {continue}
			at, _ := strconv.parse_u64(f[0], 16)
			size, _ := strconv.parse_u64(f[1], 16)
			lo := u32(at)
			append(&runs, r5900.Learned{lo, lo, GAME[(lo - BASE) / 4:][:size / 4]})
			for name, p in EE_NAME {if f[2] == name {entry[p] = lo}}
		}

		want: [Ee]struct {
			hash:  u32,
			insns: u64,
		}
		for p in Ee {
			want[p].hash, want[p].insns = ee_run(p, SEED, CHECK_LAPS)
			check(want[p].hash == EE_WANT[p], fmt.tprintf("%s interpreted: %08x, want %08x", EE_NAME[p], want[p].hash, EE_WANT[p]))
		}
		vertex = vertex_program()
		copy(([^]u32)(&vu.vu1.micro[0])[:len(vertex)], vertex)
		vu.vu1_micro_touch()
		vu_scene()
		vu_run(VU_CHECK)
		vu_want := vu_hash()
		check(vu_want == VU_WANT, fmt.tprintf("vertex interpreted: %08x, want %08x", vu_want, VU_WANT))

		blob, skipped := r5900.learned_blob(runs[:], .Wasm32)
		check(skipped == 0, fmt.tprintf("%d functions not converted", skipped))
		check(ps2.load_learned_blob(blob, "speed"), "link the EE code")

		a := r5900.native_asm(.Wasm32)
		ranges := [1]native.Blob_Range{{0, vertex}}
		slow: map[string]int
		off := rvu.native_program(&a, vertex, nil, nil, .VU1, 0, &slow)
		check(len(slow) == 0, fmt.tprintf("the vertex program calls the interpreter: %v", slow))
		spans := [1]native.Blob_Span{{.Vu1, 0, u32(off), ranges[:]}}
		vu_blob := native.make_blob(&a, nil, nil, spans[:])
		code, err := core.native_load(vu_blob, ps2.native_imports(), warm = .First)
		check(err == "", fmt.tprintf("link the VU1 code: %s", err))
		if err == "" {
			vu.vu_register_native(1, {{0, vertex}}, cast(vu.Vu_Native)rawptr(code.base + uintptr(code.spans[0].off)), 0)
		}

		calls := cpu.learned_calls
		for p in Ee {
			got, insns := ee_run(p, SEED, CHECK_LAPS)
			check(got == want[p].hash, fmt.tprintf("%s converted: %08x, interpreted %08x", EE_NAME[p], got, want[p].hash))
			check(insns == want[p].insns, fmt.tprintf("%s converted: %d instructions, interpreted %d", EE_NAME[p], insns, want[p].insns))
		}
		check(cpu.learned_calls > calls, "the converted EE code did not run")
		vu_scene()
		vu_run(VU_CHECK)
		check(vu_hash() == vu_want, fmt.tprintf("vertex converted: %08x, interpreted %08x", vu_hash(), vu_want))
		fmt.printfln(`{{"ok":%v,"logic":"%08x","maths":"%08x","vertex":"%08x","logicInsns":%d,"mathsInsns":%d,"pairsPerVertex":%d,"eeWasm":%d,"vuWasm":%d}}`,
			failed == 0, want[.Logic].hash, want[.Maths].hash, vu_want, want[.Logic].insns / CHECK_LAPS, want[.Maths].insns / CHECK_LAPS, loop_pairs, len(blob), len(vu_blob))
		free_all(context.temp_allocator)
	}
}

// Laps of an EE program from where the last ones left it: the guest
// instructions they ran.
@(export)
speed_ee :: proc "c" (p: u32, laps: u32) -> f64 {
	context = runtime.default_context()
	_, insns := ee_run(Ee(p), 0, laps)
	return f64(insns)
}

// Batches of the VU1 program: the vertices they made.
@(export)
speed_vu :: proc "c" (batches: u32) -> f64 {
	context = runtime.default_context()
	vu_run(batches)
	return f64(batches * VERTS)
}

// The checksums again, from the start, after the timed laps: 0 when each is
// still right, else a bit for each that is not (logic, maths, vertex).
@(export)
speed_check :: proc "c" () -> (wrong: u32) {
	context = runtime.default_context()
	for p in Ee {
		if got, _ := ee_run(p, SEED, CHECK_LAPS); got != EE_WANT[p] {wrong |= 1 << u32(p)}
	}
	vu_scene()
	vu_run(VU_CHECK)
	return vu_hash() == VU_WANT ? wrong : wrong | 4
}
