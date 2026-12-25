# Tests

From the repository root:

```sh
odin run tests/core -collection:ps=.
odin run tests/coldsort -collection:ps=.
odin run tests/native -collection:ps=.
odin run tests/blob_arch -collection:ps=.
odin run tests/ee_native -collection:ps=.
odin run tests/ee_native -collection:ps=. -- exact
odin run tests/wasm_sigs -collection:ps=.
odin run tests/wasm_ctx_only -collection:ps=.
odin run tests/vu_capture_delta -collection:ps=.
odin run tests/ee_spin -collection:ps=.
odin run tests/ee_spin_call -collection:ps=.
odin run tests/ee_spin_flat -collection:ps=. -define:PS_FLAT=true
odin run tests/fpu -collection:ps=.
odin run tests/ee_mmi -collection:ps=.
odin run tests/lower -collection:ps=.
odin run tests/convert_left -collection:ps=.
odin run tests/discover -collection:ps=.
odin run tests/vu -collection:ps=.
odin run tests/gs -collection:ps=.
odin run tests/gs_tex -collection:ps=.
odin run tests/ipu -collection:ps=.
odin run tests/gs_pixel -collection:ps=.
odin run tests/gs_span -collection:ps=.
odin run tests/gs_swizzle -collection:ps=.
odin run tests/gs_clut -collection:ps=.
odin run tests/gs_decode -collection:ps=.
odin run tests/gs_scanout -collection:ps=.
odin run tests/gs_upload -collection:ps=.
odin run tests/gs_stream -collection:ps=.
odin build tests/gs_stream -collection:ps=. -target:wasi_wasm32 -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table --growable-table --shared-memory --import-memory --export-memory --max-memory=4294967296" -out:gs_stream.wasm
node tests/gs_stream/run.mjs gs_stream.wasm
odin run tests/gs_hw -collection:ps=.
odin run tests/gs_texpack -collection:ps=.
odin run tests/vu_macro -collection:ps=.
odin run tests/vu_micro -collection:ps=.
odin run tests/vu_native -collection:ps=. -o:speed
odin run tests/vu_exact -collection:ps=. -o:speed
odin run tests/vu_rz -collection:ps=. -o:speed   # x86-64 only
odin run tests/vu_round -collection:ps=. -o:speed
odin build tests/vu_round -collection:ps=. -o:speed -target:wasi_wasm32 -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table --growable-table --shared-memory --import-memory --export-memory --max-memory=4294967296" -out:vu_round.wasm
node tests/vu_bench/run.mjs vu_round.wasm
odin build tests/vu_native -collection:ps=. -o:speed -target:wasi_wasm32 -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table --growable-table --shared-memory --import-memory --export-memory --max-memory=4294967296" -out:vu_native.wasm
node tests/vu_bench/run.mjs vu_native.wasm
odin run tests/ee_loops -collection:ps=. -o:speed
odin build tests/ee_loops -collection:ps=. -target:wasi_wasm32 -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table --growable-table --shared-memory --import-memory --export-memory --max-memory=4294967296" -out:ee_loops.wasm
node tests/vu_bench/run.mjs ee_loops.wasm
odin run tests/vu_text -collection:ps=.
odin run tests/ee_emit -collection:ps=.
odin run tests/spu -collection:ps=.
odin run tests/psx_fallback -collection:ps=.
odin run tests/psx_fallback -collection:ps=. -define:FALLBACK_COUNT=true
odin run tests/psx_codewatch -collection:ps=.
odin run tests/psx_codewatch -collection:ps=. -define:FALLBACK_COUNT=true
odin run tests/psx_learned -collection:ps=.
odin run tests/psx_flat_learn -collection:ps=. -define:PS_FLAT=true
odin run tests/iop_learned -collection:ps=.
odin run tests/ee_learned -collection:ps=.
odin run tests/psx_unaligned -collection:ps=.
odin run tests/psx_gte -collection:ps=.
odin run tests/psx_cover -collection:ps=.
odin run tests/psx_timer -collection:ps=.
odin run tests/psx_cdrom -collection:ps=.
odin run tests/psx_cdrom_audio -collection:ps=.
odin run tests/psx_mdec -collection:ps=.
odin run tests/psx_pads -collection:ps=.
odin run tests/psx_plain -collection:ps=.
odin run tests/psx_pass_irq -collection:ps=.
odin run tests/psx_access_cycles -collection:ps=.
odin run tests/psx_access_cycles -collection:ps=. -define:PS_FLAT=true
odin build tests/psx_access_cycles -collection:ps=. -target:wasi_wasm32 -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table --growable-table --shared-memory --import-memory --export-memory --max-memory=4294967296" -out:psx_access_cycles.wasm
node tests/psx_access_cycles/run.mjs psx_access_cycles.wasm
odin run tests/ee_access_cycles -collection:ps=.
odin build tests/ee_access_cycles -collection:ps=. -target:wasi_wasm32 -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table --growable-table --shared-memory --import-memory --export-memory --max-memory=4294967296" -out:ee_access_cycles.wasm
node tests/ee_access_cycles/run.mjs ee_access_cycles.wasm
odin run tests/psx_gpu_upload -collection:ps=.
odin run tests/psx_raster_move -collection:ps=.
odin run tests/psx_wide_grab -collection:ps=.
odin run tests/psx_wide_margin -collection:ps=.
odin run tests/ps2_kernel -collection:ps=.
odin run tests/ee_flush -collection:ps=.
odin run tests/ps2_iop -collection:ps=.
odin run tests/iop_thread_grow -collection:ps=.
odin run tests/iop_thread_grow -collection:ps=. -define:PS_FLAT=true
odin run tests/rollback -collection:ps=. -define:PS_FLAT=true
odin run tests/state_flat -collection:ps=. -define:PS_FLAT=true
odin run tests/dma_hold -collection:ps=. -define:PS_FLAT=true
odin run tests/ps2_interp -collection:ps=.
odin run tests/ps2_interp -collection:ps=. -define:FALLBACK_COUNT=true
odin run tests/ee_syscall_handler -collection:ps=.
odin run tests/ee_syscall_handler -collection:ps=. -define:PS_FLAT=true
odin run tests/ee_count -collection:ps=.
odin run tests/ee_count -collection:ps=. -define:PS_FLAT=true
odin run tests/ee_unwind -collection:ps=.
odin run tests/ee_unwind -collection:ps=. -define:PS_FLAT=true
odin run tests/ee_unwind -collection:ps=. -- learn
odin run tests/ee_unwind -collection:ps=. -- getpc
odin run tests/ee_unwind -collection:ps=. -define:PS_FLAT=true -- getpc
odin run tests/ee_unwind -collection:ps=. -- frames
odin run tests/ee_unwind -collection:ps=. -define:PS_FLAT=true -- frames
odin run tests/ee_unwind -collection:ps=. -- away
odin run tests/ee_unwind -collection:ps=. -define:PS_FLAT=true -- away
odin run tests/ee_unwind -collection:ps=. -- cap
odin run tests/ee_unwind -collection:ps=. -define:PS_FLAT=true -- cap
odin run tests/ee_unwind -collection:ps=. -- native
odin run tests/ee_unwind -collection:ps=. -- stale
odin run tests/ee_unwind -collection:ps=. -- learned
odin run tests/ee_unwind -collection:ps=. -- catch
odin run tests/ee_unwind -collection:ps=. -- goto
odin run tests/psx_bios -collection:ps=.
odin run tests/psx_bios_libc -collection:ps=.
odin run tests/disc -collection:ps=.
odin run tests/host_frames -collection:ps=.
odin run tests/data -collection:ps=.
odin run tests/mod -collection:ps=.
odin run tests/psx_mod -collection:ps=.
odin run tests/psx_mod -collection:ps=. -define:PS_FLAT=true
odin run tests/psx_port_hook -collection:ps=.
odin run tests/psx_port_hook -collection:ps=. -define:PS_FLAT=true
odin run tests/psx_mod_region -collection:ps=.
odin run tests/psx_mod_region -collection:ps=. -define:PS_FLAT=true
odin run tests/psx_mod_native -collection:ps=.
odin run tests/psx_mod_native -collection:ps=. -define:PS_FLAT=true
odin run tests/ps2_mod -collection:ps=.
odin run tests/ps2_mod -collection:ps=. -define:PS_FLAT=true
odin build tests/ps2_mod -collection:ps=. -target:wasi_wasm32 -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table --growable-table --shared-memory --import-memory --export-memory --max-memory=4294967296" -out:ps2_mod.wasm
node tests/ps2_mod/run.mjs ps2_mod.wasm
odin build tests/ee_flat_learn -collection:ps=. -target:wasi_wasm32 -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table --growable-table --shared-memory --import-memory --export-memory --max-memory=4294967296" -out:ee_flat_learn.wasm
node tests/ee_flat_learn/run.mjs ee_flat_learn.wasm
odin run tests/ps2_mod_elf -collection:ps=.
odin run tests/ps2_mod_elf -collection:ps=. -- interp
odin run tests/ps2_mod_elf -collection:ps=. -- native
odin run tests/ps2_mod_elf -collection:ps=. -define:PS_FLAT=true
odin run tests/mod_api -collection:ps=.
odin run tests/read_dir -collection:ps=.
odin build tests/read_dir -collection:ps=. -target:wasi_wasm32 -out:read_dir.wasm
node tests/read_dir/run.mjs read_dir.wasm
odin run tests/psx_interp -collection:ps=.
odin run tests/psx_jr -collection:ps=.
odin run tests/psx_jr -collection:ps=. -define:PS_FLAT=true
odin run tests/psx_rfe -collection:ps=.
odin run tests/psx_rfe -collection:ps=. -define:PS_FLAT=true
odin run tests/psx_flat_switch -collection:ps=.
odin run tests/psx_flat_switch -collection:ps=. -define:PS_FLAT=true
odin run tests/compat -collection:ps=.
odin run tests/learn -collection:ps=.
odin run tests/ee_jump_miss -collection:ps=.
odin run tests/psx_jump_miss -collection:ps=.
odin run tests/psx_local_link -collection:ps=.
odin run tests/psx_local_link -collection:ps=. -define:PS_FLAT=true
odin run tests/psx_task_switch -collection:ps=.
odin run tests/psx_task_switch -collection:ps=. -define:PS_FLAT=true
odin build tests/psx_task_switch -collection:ps=. -target:wasi_wasm32 -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table --growable-table --shared-memory --import-memory --export-memory --max-memory=4294967296" -out:psx_task_switch.wasm
node tests/psx_task_switch/run.mjs psx_task_switch.wasm
odin run tests/gamedata -collection:ps=.
odin run tests/gs_band -collection:ps=. -define:PS_BAND_SPIN=0 -- 2 8
odin run tests/gs_band -collection:ps=. -define:PS_BAND_SPIN=0 -- 4 4e
odin run tests/play -collection:ps=. -define:COMMIT=test
```

`.github/workflows/ci.yml` holds the list CI would run (it is switched
off, see [CI](#ci)); a new test goes there and here.

`python3 tests/run.py` runs the block above in parallel: half the CPUs'
worth of lines at once (`-j N`), the longest first by the last run's
times, each with its own binary and `TMPDIR`. It prints a line per test
as it ends, then names each failing one, and exits 1 if any failed.
`--since REF` runs only the tests whose packages import, at any depth,
a package changed since `REF`; `--only TEXT` keeps only the lines holding
`TEXT`; `--no-wasm` drops the `node` lines; `--list` prints the lines
chosen. One runner per worktree at a
time: `vu_macro`, `vu_micro` and `ee_emit` write their generated cases
into the tree, and keep the cases' build there for the next run (see
`gencases` below). A line carries `-o:speed` where the optimised build saves
more run time than it costs (`vu_native`, `vu_rz`); the rest keep Odin's
`-o:minimal`, whose build is seconds shorter. The generated cases of
`vu_macro`, `vu_micro` and `ee_emit` build `-o:speed` (gencases' cache
pays that build once per change to what they are built from). `gs_band`
runs with `-define:PS_BAND_SPIN=0`, the web's value: its workers sleep at
once instead of spinning, which takes the same time and about 15% less CPU
from the jobs beside it.

## What each test covers

| Test | What |
|---|---|
| `core` | Coroutines, snapshots, rollback, file writes, PS2 ELF loading, the mod set in input records and replays, netplay HELLO checks, a full emulated heap ending the process (a child run) |
| `native` | The machine-code emitter |
| `wasm_asm` | Random control flow through the wasm32 encoder: the modules it emits against an interpretation of the same programs (`main.odin` gives the two commands; Node 24 or newer) |
| `ee_native` | EE instructions through the native backend against the interpreter |
| `wasm_sigs` | Every runtime procedure native code imports (`ps2.native_imports`, `psx_native.imports`) has a signature in `r5900.EE_SIGS` or `r3000.R3000_SIGS`, the signatures wasm32 code calls them with, each agrees with its procedure (Odin convention, argument count, a result or none, every argument and result fits one i32), and no signature lacks an import |
| `wasm_ctx_only` | A wasm32 function's type is (ctx) or (pc, ctx) by the `Asm.ctx_only` it began with, not the flag when it is laid out (the next func_begin or finish) |
| `wasm_native` | `web/native.js` placing and releasing a wasm32 blob's functions in the function table (`node tests/wasm_native/run.mjs`, Node 24 or newer) |
| `vu_capture_delta` | A mid-run VU conversion's capture delta (ps2/vu `capture_delta`) gives the converter the programs of the whole capture less those already converted; a delta from inside a record or past a bad record is refused |
| `ee_spin` | The EE spin skip on synthetic loops: on and off end the same, cycles included; a pure spin, a same-value store, an INTC_STAT poll and two threads at one priority handing the EE back and forth with RotateThreadReadyQueue are skipped, and end the same when the other thread rotates at two sites in turn; a counter, a GIF_STAT poll and a timer poll are not |
| `ee_spin_call` | The spin skip on native loops calling a leaf through `cpu.call` each pass: a learned leaf with a plain return and a registered one are skipped; an interpreted leaf, a learned one whose `jr $ra` goes to another address, and one called through `cpu.host_call` are not. Each runs with the skip on and off and both must end the same |
| `ee_spin_flat` | The spin skip under FLAT (build with `-define:PS_FLAT=true`), where a call is no side effect and the probe compares the shadow stacks: a loop calling a function that only returns is skipped; one whose function counts in memory is not, nor one whose passes match in cpu.state but leave the innermost return address on the shadow stack other each pass (more than cpu.UNWIND_MAX calls open). Each runs with the skip on and off and both must end the same |
| `ee_spin_wasm` | The spin skip under FLAT on `wasi_wasm32`: a wait loop interpreted, as a learned function, and as one calling another (`run.mjs` gives the build command; Node 24 or newer) |
| `fpu` | EE FPU vectors |
| `lower` | r5900 and r3000 branch lowering |
| `convert_left` | Both recompilers on hand-made programs, for every blob arch: two functions of `jr $ra` back to back are entries of one function each, and the option `native_skip` leaves exactly the functions it names to the interpreter. `node tests/wasi/convert_left.mjs` is the page's half, by hand: a function that cannot be compiled is left, and the rest of the game converted |
| `discover` | Functions with no prologue that tables of methods in a writable code section point at: thunks, leaves and jumps on through a register, stubs in a row included, are entries; code after a `b` or a `j` inside a function, code that calls or uses `$sp`, data after a `jr` with stray fields or a jump in a delay slot, a jump table's cases (tables of functions next to each other in one run included) and a pair of words are not |
| `names` | `recomp --names`' pieces: the difflib port's ratio, matching blocks and opcodes equal Python difflib's, a body's relocated fields masked and its calls kept, canonical names, SDK versions from PsIIlib strings |
| `gs_hw` | The Vulkan GS against the software GS, bit for bit, at scales 1 to 3, run twice each: sprites that sample the buffers they draw: the frame as CT32 (decoded, and too big to decode at scale 3), as PSMT8 through a CLUT, in region repeat, on the top pages wrapping to page 0, sampled past its buffer's width, and the depth buffer as a texture; and a decoded texture sampled again after PSMT8 rows uploaded over it at an odd width, and after one page of it uploaded again; and two sprites on one state, the second sampling what the first drew. Without a Vulkan device it prints `gs_hw: skip, no Vulkan device` and exits 0, which is a skip, not a pass |
| `gs_band` | Banded software drawing on 1, 2, 4 and 8 workers against drawing in order, bit for bit, on random streams that reach each hazard that makes a join |
| `gsgpu` | The WebGPU GS (`web/gs-gpu.js`) against recorded GS streams (`.gss`), every word of local memory and every picture, in Chromium with Playwright on SwiftShader; not in the block above, since it needs a browser and takes seconds a file. `node tests/gsgpu/run.mjs <.gss or folder>...`; `--specialize off`, `sync` (the default) or `async` picks the pipelines, `--soft` the integer f32 arithmetic, `--tile 16`, `--cell 8` and `--no-late` the ways of drawing `web/gs-gpu.js` lists, `--worker` goes through `web/gs-gpu-worker.js` and its ring, `--bench <frames>` times `web/gs-gpu-bench.js`. `edge.mjs <folder>` writes streams of the cases it draws in ways of their own, their results from `tests/gs_stream/gs.mjs`; `cpu.mjs` times the recording alone. `check.mjs` puts faults into the shaders that the page's own check (`web/gs-gpu-check.js`) must find. `play.mjs <page dir> <disc.iso> <out dir>` plays a disc on the play page with the software GS and with the WebGPU GS and compares `PS_SHOT`'s pictures word for word; it fails when the pictures are black or the GPU did not draw them. SwiftShader needs up to half a minute a frame, so its `play.wasm` is built with `-define:PS_GSS_PATIENCE=600` |
| `gsc` | The compute GS on Vulkan (`ps2/gs/gsc.odin`) against recorded GS streams (`.gss`, `.gss.gz`), every word of local memory and every picture. Not in the block above, since it needs the recordings: `gs_stream write <dir>`, `gsgpu/edge.mjs <dir>`. `odin build tests/gsc -collection:ps=.`, then `gsc <.gss or folder>...`; `--specialize off`, `sync` (the default) or `async` picks the pipelines, `--soft` the integer f32 arithmetic, `--cpu` times the recording alone. Any Vulkan 1.1 device does; without one, Mesa's lavapipe (`VK_ICD_FILENAMES`), and `VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation` checks its use |
| `gs_stream` | The GS stream (docs/gs-stream.md) on random scenes of every primitive, format and test: a player that sees only the records leaves the software GS's memory and pictures, played from a recording and live, with every readback's bytes the same. Built for wasm32, `run.mjs` drains the ring on another thread with a consumer in JavaScript (`gs.mjs`), then loses it, and the software GS must draw on; then it runs once more on a host with no consumer |
| `gs_texpack` | The texture pack's checks: every PS2 alpha from 0 to 0x80 survives a dump and a pack load; only file names in the pack's form (a texture format, a power-of-2 size up to 1024, a patch inside its texture) are read, any other is refused |
| `vu` | VU0 microprograms from the EE, macro flags |
| `vu_macro` | The EE recompiler's VU0 macro code against the interpreter |
| `ee_emit` | The EE recompiler's inline MMI, multiply-add and FPU code against the interpreter |
| `vu_micro` | Whole VU microprograms through the VU recompiler against the interpreter |
| `vu_native` | VU microprograms through the native backend against the interpreter |
| `vu_exact` | Every VU arithmetic op the native backend compiles, with every dest mask and broadcast, in a VU1 program and as an EE macro instruction, and the EE FPU's ops, against the interpreter bit for bit: every pair and triple of edge values, then random operands near ties and both ends of the range. It prints a hash of each op's results, so that an arm64 build under an emulator can leave the interpreter out (`VU_EXACT_INTERP=0`) and be compared with an x86-64 run; `VU_EXACT_RUNS` sets how many random ones |
| `vu_programs` | Not a test: the VU microprograms `vu`, `vu_macro`, `vu_micro` and `vu_native` share |
| `rng` | Not a test: the default random stream, buffered, for `ee_emit`, `vu_macro` and `vu_native` |
| `gencases` | Not a test: builds and runs the cases `vu_macro`, `vu_micro` and `ee_emit` generate, reusing the last build while nothing it is built from changed |
| `capture` | Not a test: a child process's output through temp files, for the tests that run themselves or a tool; `os.process_exec` can drop a child's last output under load |
| `vu_rz` | x86-64 only: SSE addps, mulps and the MADD/MSUB guard under MXCSR round toward zero, as recomp/vu's round_zero spans emit them, against ps2_add and ps2_mul |
| `vu_round` | ADD, SUB, MUL, MADD and MSUB as the native backend emits them against ps2_add and ps2_mul, 100 million results from operands drawn near each rounding rule, on the host and built for `wasi_wasm32`; `prove.py` (z3) proves the wasm32 sequences for every operand pair |
| `vu_bench` | Not a test: ns a vertex of four VU1 loops (transform, light, clip flags, GIF packing), and of the second unrolled 20 and 40 times, through the native backend, on the host, in V8 (`node tests/vu_bench/run.mjs`), in Chromium (`page.mjs`, with Playwright) and in JavaScriptCore, the engine Safari has (`jsc -m tests/vu_bench/run.mjs`); it fails when a loop's result is not the interpreter's |
| `ee_loops` | Random EE functions with loops (2,000, or the argument) through the native backend against ps2.exec_insn: registers, memory and cycles; `ee_native` runs one instruction a function and never sees registers held across a loop. Then ns an iteration of five loops (CRC, sort, 64-bit hash, a matrix on the FPU, a quadword copy), on the host, in V8 and in JavaScriptCore as `vu_bench` |
| `vu_text` | `.vutext`'s programs as the conversion finds them: a bundle of MPGs that cannot be placed from micro address 0 is left out and the scan goes on; a conversion whose VU half fails (a bad capture, a bad `.vutext`) still writes the EE blob, and the VU programs alone fail |
| `speed` | The speed page (`web/speed`, below) in Chromium with Playwright on SwiftShader, served without headers in a sandboxed frame; not in the block above, since it needs a browser and minutes. `node tests/speed/page.mjs <page dir> <shots dir> [--frames n] [--scenes a,b]`: each scene's picture is the software GS's, the copied text is the text shown, a fault put into a shader is said first with its wrong pixels, and without WebGPU the page says so. `webkit.py` looks at the last in WebKitGTK |
| `spu` | SPU2 voices through the port API, sound RAM in snapshots |
| `ps2_kernel` | EE kernel threads, ExecPS2, SetVSyncFlag, EnableCache and DisableCache, FlushCache's text check |
| `ee_flush` | The call table as RAM has it (wasm32's FlushCache check), on a synthetic table: a changed first word of any of a function's entries clears all of that function's entries and no other's, the word back brings them back, the result depends on RAM alone, and the held table is written while dispatch is off |
| `blob_arch` | A native code header is valid only with this build's arch: arch 0 and wasm32's (4) are refused on a native build, every machine-code arch on a wasm build, and native_load refuses another arch before it maps anything |
| `ps2_iop` | The IOP CPU and the IOP modules run on it, and the raw memory card image behind the HLE card driver |
| `dma_hold` | Under FLAT (the test saves inline): a VIF1 chain end and a GS FINISH the VU1-time hold keeps pending survive a save and load and come due at their saved EE cycles; `PS_HOLD_VU1=0` unhooks the hold |
| `rollback` | Under FLAT (the build only runs that way): a rewind to a commit gives the save state taken at it, byte for byte, after the emulated heap's top block is freed and its bytes written over, and with a block made in heap pages no scan had read, over a freed one's bytes |
| `iop_thread_grow` | An IOP start that grows the thread array while it runs is removed once it returns, in the coroutine model and under FLAT: the same thread count |
| `ps2_interp` | Whole EE functions in the interpreter |
| `ee_syscall_handler` | A SetSyscall handler switched away from (an alarm wakes a thread of higher priority) and sleeping, in the coroutine model and under FLAT: the same log and cycles |
| `ee_unwind` | A `jr $ra` to an outer call's return address with that call's sp (a longjmp), in the coroutine model and under FLAT: it unwinds there 2 calls down and at the search's last call (`UNWIND_MAX`), and returns as before for a plain return, one call past the search, and past a SetSyscall handler's host call; to an address no call returns to with that sp it jumps (from under that host call it returns as before), the calls left open, and a coroutine's later `jr $ra` to an outer call unwinds there. `learn`: under LEARN the run that jumps ends there, written `.Open`, so no record holds the code it jumped to. `getpc`: a bgezal, jal or jalr to its own return address is no call. `frames`: two calls with one return address and other sps; a `jr $ra` there with the outer one's sp unwinds to it, as a return needs the address and the sp both. `away`: calls that jump back instead of returning leave at most `UNWIND_MAX` + 1 open. `cap`: endless recursion is a fatal at the chain's cap (`INTERP_DEPTH_MAX`, `FLAT_DEPTH_MAX` under FLAT). `native` (not FLAT): the default cases with native code compiled for the calls between the runs: an unwind and a jump across native code's calls leave it at once, a jump from a handler past the kernel's call (call_handler) returns as before, and (x64 SysV) an unwind past two native frames gives each one's caller its callee-saved registers back. `stale` (not FLAT): a jump that would leave more than `NATIVE_STALE_MAX` gaps of native code open returns as before, once logged. `learned` (not FLAT): C is learned code, whose own `jr $ra` unwinds and jumps as the interpreted C's does (`ps2.learned_jr`). `goto` (not FLAT): a function that reads Count around a loop a vblank falls in, interpreted, then with its words up to a call learned, then with the code after that call learned too: each gives the same four Count values, the vblank at the same cycle and turn of the loop, and no unwind, as learned code charges each instruction before one that can read the counter and goes on past its recorded words in the function's own run (`ps2.learned_goto`) |
| `ee_jump_miss` | A disc-blob EE function's computed jump to a target in itself that is no label runs on to that function's own return, once (`run.mjs` gives the `wasi_wasm32` build command) |
| `psx_cover` | Which R3000 encodings each PS1 backend does inline |
| `psx_fallback` | The PS1 ways out of recompiled code and their counts |
| `psx_codewatch` | Recompiled PS1 code demoted when a write changes it, promoted again when it is back |
| `psx_learned` | Learned PS1 runs compiled, run native only while RAM holds their code; a `j` out of one goes on at the label its callee's `jr $ra` jumps to when that lies in its own code, and returns when it does not; on wasm32 a run or function that may switch threads, or loops with no way out, is left to the interpreter, as is a function such a loop calls that calls through a register |
| `psx_flat_learn` | LEARN under FLAT (FLAT builds only): a run on the shadow stack when its flat run stops stays open across the stop and is written once when it returns, covering the words fetched on both sides, a store another thread made into it meanwhile marking it `.Smc`; a run from code a standalone blob left to the interpreter (an entry, or inside a range) not written; a run that never returns is written `.Open` at the report |
| `ee_flat_learn` | LEARN for the EE under FLAT, built for `wasi_wasm32` (`run.mjs`, Node 24 or newer, the learned functions as a wasm32 blob): an interpreted call's runs are written as they return; a call to learned code opens no run; learned code's jump to code no native code holds opens one there; a jump into learned code where no block starts is interpreted and opens none, in a function of one block too; an entry whose records the compiler left to the interpreter opens none while RAM holds one record's code, and is checked again once the epoch moves (another overlay's code there is not refused); a transfer whose delay slot is a BREAK or SYSCALL (the divide-by-zero trap `beql a1, zero; break 7`) runs learned as interpreted, on both paths, with the same v0, cycles and BREAK pc, and opens none; learned code's call to learned code is made in place by the in-line call routine only while RAM holds the callee's words, falling to the runner when they are stored over; a loop storing more often than the store log holds is checked all through, compiled when clean and left to the interpreter when it stores into its own code; a stale `.Smc_Unknown` record an earlier build wrote is compacted away, so its entry is recorded again, clean, and compiled, while a `.Smc` one stays left to the interpreter; an interpreted call into learned code where it has no block notes a run there, so the next compile holds code that starts there, while a jump there still notes none; a run whose callee returns into learned code where it has no block goes on interpreted and is written closed with all its words, where the lookup there once cut it |
| `iop_learned` | Learned IOP runs native only while IOP RAM holds their code, through host writes and snapshot loads |
| `ee_learned` | Learned EE runs native, where no function is registered, only while RAM holds their code, through host and DMA writes and snapshot loads, one version per code at an entry; a data store to another function's armed page compares none of its words, one to its own page compares them again, and so does any store once the write count starts over; runs stored into or too large are not compiled; a run with a SYSCALL in a delay slot is compiled for wasm32 too; a `jr $ra` whose delay slot writes `$ra` returns where the interpreter's does |
| `psx_unaligned` | Fused PS1 unaligned words |
| `psx_gte` | GTE register moves as native code |
| `psx_timer` | Root counter timing |
| `psx_cdrom` | CD-ROM second response timing: each command's comes its full measured delay after the first is acknowledged (GetID, Stop, Pause from psx-spx; Init, ReadTOC, Standby, seeks from PCSX-Redux, seeks growing with distance); Pause's comes at once when the drive is paused, late while it reads, and later at single speed than at double |
| `psx_cdrom_audio` | Sound the drive plays by itself, from an image made in the test: XA audio goes on past data sectors no program takes, and a CD-DA track plays its own samples with reports and ends with INT4 |
| `psx_mdec` | The MDEC: a block ends at its last coefficient with no end code, and the data port gives a colour macroblock's four blocks one after the other where DMA1 gives its rows |
| `psx_pads` | The controller ports through SIO0: a DualShock put in analog mode, its motors mapped, a second player on port 2, and a multitap polled all at once and a socket at a time; the left stick presses the d-pad in digital mode, and in analog mode only in a port |
| `psx_plain` | The plain interpreter (`PS_PLAIN`): the load delay slot, a program's own exception handler for an overflow and an unaligned load, both in delay slots, a BIOS call by a jump, and calls nested 100000 deep left by a jump |
| `psx_pass_irq` | An interrupt pending as a frozen-time pass begins waits until the pass is over |
| `psx_access_cycles` | The cycles a PS1 load or store off RAM, an mtc0 to SR and a syscall see, interpreted and learned alike, in the coroutine model, under FLAT and built for `wasi_wasm32` (`run.mjs`, Node 24 or newer, the learned function as wasm32 code): every instruction before it and its own, right after a label the block before falls into, in a delay slot, and as a load and the instruction after it |
| `ee_count` | A write to EE COP0 Count is what `mfc0` and GetCop0 read from then on, plus the cycles since, across a thread switch, the wrap, an interrupt handler, one nested in it and a thread's exit, in the coroutine model and under FLAT |
| `ee_access_cycles` | The cycles an EE COP0 Count read sees (a write of Count sets what it counts from), interpreted and learned alike, on the host and built for `wasi_wasm32` (`run.mjs`, Node 24 or newer, the learned function as wasm32 code, whose cycles are charged in batches): every instruction before it and its own, right after a label the block before falls into, after instructions whose cycles wait for a flush, after a call to interpreted code returns, in a delay slot, in a branch-likely's and in one that is a branch's target; and the cycles the whole call takes |
| `psx_gpu_upload` | VRAM uploads a run at a time, as a pixel at a time: row wrap, a dropped half word, mask bits |
| `psx_raster_move` | VRAM copies in a walk of queued draws: one onto their texels, out of their pixels or onto them draws them first, one onto a 4-bit draw's CLUT row keeps the row, one onto more rows than it keeps draws them, one apart goes ahead; VRAM and the hi-res target as when drawn first |
| `psx_wide_grab` | In the wide picture, a copy from the frame buffer being drawn into texture memory takes the columns past the console's from the wide buffer's margins |
| `psx_wide_margin` | In the wide picture, a polygon the game keeps to the margins (`packet_margin`) draws beside the console's columns only: not in VRAM, nor over the wide buffers' console columns |
| `psx_bios` | BIOS events, counters and IRQs, the executable loaders |
| `psx_bios_libc` | The BIOS C library |
| `psx_interp` | The PS1 interpreter's jumps into the BIOS |
| `psx_jr` | The PS1 `jr`, interpreted and under FLAT: a plain jump, only one to the run's return address returns; a `jr $ra` to its own label goes on there, one to an outer call's return with its $sp returns from both, with another $sp it jumps; a jump to a function of host code that returns to a link inside the run goes on there, an interrupt inside it or not, to one outside ends the run |
| `psx_rfe` | A jump to a call that never returns on the console, interpreted and under FLAT: a handler's `jr` to B(17h) ReturnFromException with the link of its last call in $ra, at the vector or through a function that makes the call, ends the handler |
| `psx_jump_miss` | The same as `ee_jump_miss`, for the PS1; and a native loop through a routine whose link is no label runs each pass and returns through its own epilogue |
| `psx_local_link` | A native function that calls a routine in its own code and loops through it by a branch into its body goes on at the call's link at the routine's second `jr $ra`, and returns through its own epilogue, native and FLAT |
| `psx_task_switch` | A game's own task switch (a routine that saves one task's `$ra` and `$sp`, loads another's and ends on `jr $ra`) goes on in the task it switched to, for 2 and 3 tasks: interpreted, the routine native under interpreted callers, all native (host coroutines), under FLAT (each task on call records of its own, the routine native too), and built for `wasi_wasm32` (`run.mjs`, the routine as learned wasm32 code) |
| `psx_flat_switch` | Guest-code PS1 thread switches (ChangeTh, syscall 3, epc restart, slot reuse, preempt, a preempt in a jr's delay slot, a preempt in native code), in the coroutine model and under FLAT; both take that last one before the native code goes on, also from the thread it went to, to a third; FLAT puts off one back to a thread held so to when the native code returns with interrupts on, drops an owed switch the PCB took back, makes an owed one before a ChangeTh or syscall 3 made meanwhile, lets a thread held below others go on after they return, takes eight nested guest calls above each hold, is fatal for a held thread closed or started over and for an entry's return with a thread held, and names the native code a fatal switch in a nested run lay under |
| `disc` | Disc images, cue sheets and ISO9660, malformed ones included; disc ids; the IOP's file lookups on an image |
| `host_frames` | Each host, headless, exits at FRAMES |
| `data` | The user data directory and its cached native code |
| `mod` | Mod manifests (mod.tsv), the order mods load in, and hook chains: before hooks in load order, after hooks in reverse, at most one replace; the hooked set's hash, the same in the runtime and the recompiler, pinned; settings: `settings.tsv` values (range-checked, unknown lines skipped), the run's hash (the set's while every value is its default), `run_settings`, `mod_setting_save` and `mod_values_write` |
| `psx_mod` | Mod hook chains installed in the PS1 dispatch tables: executable and overlay functions, recompiled and interpreted, nested hooks, frozen time, install errors; `mod_call_original` runs the innermost replacement's original without hooks, each thread's own across a BIOS thread switch, and is fatal from a hook or with no replacement; under FLAT, a stop inside the original, the replacement, or an original the replacement called resumes into the after hooks |
| `psx_port_hook` | A port's hooks where no code was recompiled (its web build): refused in a native port, an executable's and overlays' functions hooked over the interpreter, two overlays at one address, a hook on a hook, changed code left alone, and a mod's hooks around the port's |
| `psx_mod_region` | The PS1 mod region and loader: mod ELF and overlap errors, a mod loaded from `mods/` running its hook from the region on its stack, RAM untouched, the region put back by a checkpoint pass, not learned, and a stack overflow fatal; the mod set noted before the input record opens, as its second line |
| `psx_mod_native` | PS1 mod functions as native code: `.symtab` functions, the mod set hash, a mod function's calls run native from a blob with the interpreted result, through a checkpoint pass, a stale blob refused and interpreted, a store into mod code fatal; under FLAT, interpreted |
| `ps2_mod` | EE mod hooks on a guest program, in the recursive model and under FLAT: before and after hooks on the mod stack with every register put back, the after hooks seeing the entry arguments; a replacement calling its original; the chain reached by a call, a tail `j` and `jr`, recompiled code's call table, and host code, but not by a function's jump to its own entry; no chain with the kernel's `text_off` or other code at the key; key refusals (slot, program, address, code), a second load and a hooked set the recompiled code was not built for refused; `mod_call_original` fatal with no replacement, from a before hook and from inside an original; built for `wasi_wasm32` (`run.mjs`, Node 24 or newer), the unhooked functions as a wasm32 blob whose tail jumps reach the chain |
| `ps2_mod_elf` | An EE mod built from C by `mods/build.sh` (n32), read from its directory (`mods_read`) and loaded on a hand-assembled game, recursive (with and without a recompiled original) and under FLAT: the committed API is `--mod-api`'s for the game and, with clang and lld of the major version `clang.txt` names, the committed `mod.elf` is `mod.c`'s build; hooks and a replacement seeing, passing on and returning 64-bit values; a replacement calling its original with 8 arguments and a game function with 9 (the ninth on the stack); a before hook and a replacement changing all 128 bits of `s0` and clobbering `$f21` and `$f31`, which the game sees as it left them after; `mod_f2i` truncating a negative float |
| `read_dir` | `core.read_dir`, the listing code that runs on the web uses, on the host and built for `wasi_wasm32` (`run.mjs`, Node 24 or newer): every entry once with its type, no `.` or `..`, past `fd_readdir`'s first buffer, an empty and a missing directory; on wasi the toolchain's own listing asserts on the first entry |
| `mod_api` | The PS1 mod API (`recomp --mod-api`) against committed `mod_api.h` and `mod.ld`, in any row order: names, aliases and left-out rows, error rows and a short overlay, the region constants and `mod_call_original`'s address; with clang, ld.lld, llvm-nm and sh, `mods/build.sh` builds a mod whose hooks read back with the right keys and a replacement that calls `mod_call_original` at its address, with no `jal` or `j` out of the image except in controls built without `long_call`, and refuses overlapping images by name; a mod's `MOD_SETTING`s read back in order from `.mod_settings`, each loaded at its default, and `core.mod_values_write` puts values in their records in the region; `game/game.odin` against its committed copy and, with odin and llc too, an Odin mod (`odin/hook.odin`) whose before, after and replace hooks read back with the right keys, call the game through `jalr` and `mod_call_original`, with its settings read back, and a global set by Odin's startup code (`odin/late.odin`) failing the build by name; builds fail for a mod defining a game function's name or `mod_call_original`, an unplaced section, an image past the region, a setting whose default is outside its range, and a bad `--origin`. The EE's on a hand-made ELF against committed `ee/mod_api.h` and `ee/mod.ld`: the functions recomp finds, plain calls, keyed by the id the kernel gives the same ELF, unchanged by a `words` patch, a native blob built with `mod_hooks` naming its hooked set by import slot, and the region constants; with llvm-objdump too, `build.sh` builds an EE mod whose hooks read back with those keys and whose calls into the game and `mod_call_original` are plain `jal`, and fails a mod with a 64-bit multiply, a double or `(int)f`; with llvm-mc, `build.sh`'s float operations are exactly the decoder's |
| `compat` | Each host's compat line, and stubbed calls, under COMPAT; the mod set in the build column |
| `gamedata` | The game data file a run writes follows its schema |
| `play` | `play` on small synthetic PS1 discs, converted and interpreted, and its compat mode on PS1 and PS2 discs, a second executable loaded and a PS2 program switch included; the launcher, its picture checked by point and a non-ASCII title cell by cell against the font; its list grouped, named and sorted from a fixed set of file names |
| `discimg` | The small disc images `disc` and `play` use |

## Compatibility runs

`play --compat` runs each disc once. A run records the code it
interpreted (`learn/psx.bin` in the disc's folder for a PS1 disc; for a
PS2 disc its I/O processor code and its EE code, `learn/ps2.bin`), as
every run does by default; a later run, compat or not, compiles those
records and runs that code natively, a PS1 game's and the EE's only while
memory holds the code it was compiled from. The `learned` column
says whether a run had learned code, so a cold run (no records yet) and a
warm one are told apart. Set `PS_LEARN=0` for a run with no learned code that records
nothing.

Each child plays on blank cards: the parent empties the disc's
`compat-cards` folder before it starts, so a save from an earlier run (a
cold run's, say) cannot send a warm run down another route.
`PS_COMPAT_CARDS=keep` runs on the disc's `cards` as play does, for a
save and reload check; the `cards` column says `fresh`, `kept` or
`kept-empty`. One run of a disc at a time is assumed: a parent runs its
discs in turn, but two parents in one `PS_DATA` share `compat-cards`.

A PS2 child probes input while quiet (core/compat.odin,
ps2/host/probe.odin): every `PS_COMPAT_PROBE` vblanks of samples with no
IRX load and no interpreter entry pc first seen (default 3600; `0` is
off), it saves state, runs 90 vblanks with nothing pressed and then with
each of Start, Cross, Circle, Up, Down and the left stick pushed up held
for 60, loads the state back after each, and counts the bytes of EE RAM
each input left different. Every input at 64 or fewer is a deaf probe;
two in a row are a `stuck` stretch in the compat line, from the first
to the last.
The branches count nothing, note no learn records, write no card or
progress file, and push no sound, so the run after a probe is the run
without one (`PS_DUMP_HASH` is the same with `PS_COMPAT_PROBE=0`). A
warm run has no new entry pcs, so it is quiet whenever it loads no IRX.

### Timing a run

Time a run warm: run it once cold first, so it records the code it
interprets, then time a second run, which compiles those records and runs
them natively. A cold run spends its time in the interpreter on code the
next run will not interpret, so a speed compared from cold runs measures
how much each side interprets, not its code. Learned code and the
interpreter see the same cycles at every access (psx/cpu/interp.odin), so
a warm run and a cold one of a PS1 disc play the same. The one exception
is a fused lwl/lwr or swl/swr pair, which learned code charges at its
first word for both halves: it shows only off RAM, on ROM (constant) or
I/O (no game reads a timer unaligned).

`PS_GPU_TS=<n>` (Vulkan GS, native only) prints the GPU time of each slot
that holds hw_frame calls n to n+2 to stderr: the total, the time per kind
(draw, CLUT, upload, decode, scan, present) and the 12 slowest groups of
commands between barriers, with their vertex counts (ps2/gs/gpu_ts.odin).
Unset, it writes no timestamps.

### Press scripts with conditions

A `PS_PRESS` entry (core/input.odin input_script_load; [compat.md](compat.md) has the
plain form) can wait on main RAM. `?<cond>~<n>` after the timing makes it
conditional, where `<cond>` is `u8`, `u16` or `u32`, a hex address in
brackets, `==` or `!=`, and a value (decimal or `0x` hex). Values are
little-endian, a `u16` or `u32` address must be aligned, and an address is
taken `& 0x1fffffff`, so `801f2a40` (PS1) and `00123450` (PS2) both name
main RAM; one outside it is a bad entry.

- `Cross@900?u8[801f2a40]==3~600`: from frame 900, press Cross at the first
  frame the byte is 3.
- `LUp@900*20?u8[801f2a40]==0~400`: at frames 900, 920, 940, ... press LUp
  while the byte is not 0; at the first of those frames it is 0, end
  without a press. `*<n>` must be more than the hold.
- `@900?u8[801e0010]!=0~3000`: no names, only wait.

The condition is checked once a frame, as the frame is counted (PS2:
presented frames, PS1: presents), with RAM as it stands then, so a run
replays exactly and snapshots and rollback keep the script's state.

When a conditional entry ends at frame t, every entry after it in the text
moves t - (its frame) frames later. That is every later entry in text
order, whatever its frame, not only the ones timed after it: write a
route in the order it is played. A conditional entry also holds back the
entries after it in the text until it ends. A script with no condition
runs as it always did.

The `~<n>` window is inclusive: from frame 900, a wait with `~600` reads
the condition at frames 900 to 1500, 601 checks. A repeat reads it at each step and also
at the last frame, step or not, so `LUp@900*20?...~30` ends at 930 if the
condition holds there. Numbers are decimal or `0x` hex,
without `_` separators.

Conditions are a test tool: with netplay on, a script with one does not
load.

A condition not met by the last frame of its window ends the run at once
with status 1 and prints `PRESS: <entry> timed out at frame <f>
(<width>[<address>]=<value read>)`. A compat run's row has result `watch`
and that message in `fatal`.

To find the address, dump RAM around a few presses that move what the
script must watch: on PS1 `PS_DUMP=<dir> PS_DUMP_RAM=1` (with
`PS_DUMP_FROM` near the presses, as every present is 2 MB), on PS2
`PS_DUMP=<dir>` (32 MB a frame). Then `play --ramdiff <dir> <frame>
<frame> ...` prints each byte that changed between every two frames named
in a row, with its value at each, as a condition writes the address; a
frame written `=<frame>` wants the byte unchanged since the one before. A dump must be PS1 (2 MB) or PS2 (32 MB) main RAM.
For a cursor moved at frames 1000 and 1100:
`play --ramdiff dump 990 =999 1010 1110`.

### Pictures and dumps

`PS_SHOT=<vblank>,<vblank>,...` (PS2 only, read in ps2/host/platform.odin)
writes `shot_<vblank>.ppm` into the working directory at each listed
vblank, in ascending order. Shots count vblanks, as `PS_FRAMES` does, so a
shot at the last frame is the picture the compat `lit` column counts. With
the display off at that vblank no file is written and the run prints
`shot: vblank <n>, display off, none written`. A headless run without
`PS_FRAMES` exits after its last shot; with `PS_FRAMES` it runs on to that
count. The PS1 host does not read `PS_SHOT`.

`PS_STATE=<save>,<load>,<file>` (PS2) writes a state file at presented
frame `<save>` and loads it at `<load>`; `-1` skips a step.
`PS_KEYS=F5@2600,F9@3500` presses window keys at presented frames, so a
headless run tests the [state keys](controls.md#state-keys-ps2-flat-build).

A change to the Vulkan GS gets a run of a game's `PS_SHOT` set twice on
Vulkan, each in a directory of its own, then `cmp` of each pair: the GPU
is meant to give the same picture every run, so a pair that differs is a
race (the software GS differs from it by rounding, so it is no reference here).

Both consoles also save the disc's thumbnail, `thumb.ppm` in the disc's
folder, from the picture on screen when the run ends without an error,
unless the display is off then.

On PS1, pictures come from `PS_DUMP=<dir>` (core/dump.odin): from present
`PS_DUMP_FROM` (default 1), every `PS_DUMP_EVERY` presents (default 1), the
displayed area is written as `frame_<n>.ppm` and main RAM as
`ram_<n>.bin`, plus all of VRAM as `vram_<n>.ppm` on every 150th present.
On PS2, `PS_DUMP` writes the guest clock, EE RAM and IOP memory per
presented frame (`cyc`, `ram`, `iop`, `iophle`), no pictures.
`PS_DUMP_HASH=1` turns every dump into a line `<kind>\t<frame>\t<XXH3>`
in `<dir>/hashes.tsv` instead of a file, so two runs can be diffed for the
first frame they diverge; a PS1 run with it writes no pictures.

`PS_DUMP` also writes `ram_interp_<addr>.bin`, the processor's whole 2 MB
RAM, for every address the R3000 interpreter first enters (the PS1 CPU, or
the IOP on PS2; psx/cpu/cpu.odin report_once), with `PS_DUMP_HASH=1` too.
A run that interprets many functions writes many: about 545 MB in a
3600-frame PS2 run.

## What a disc calls that the HLE lacks

`tools/hle_scan` reads discs, without running them, for the calls their
own code makes into Sony code, and checks each one against what the HLE
serves. Run it from the repository root, since it reads the HLE's
sources:

```
odin run tools/hle_scan -collection:ps=. -- [-bios <ROM0>] <disc> ...
```

It looks at every ELF that starts on a word boundary in a disc's files,
and at each module of a ROMDIR image (an `IOPRP*.IMG`). A module is
Sony's or the game's as LOADFILE judges it (`iop.iop_runs`); an IOPRP
image's modules are Sony's, as the HLE stands in for them at an IOP
reset. Only the
game's modules run on the R3000, so the IOP rows are their imports of
Sony libraries: one row per library, major version and function number,
with the discs and modules that import it, `hle` (`y`, `n`, or `major`
when only another major is served), and `start`, the discs where a call
graph walk from a module's entry reaches the call. That walk follows
`jal`, `bal` and `j`, but not calls through a register, so a call it
does not reach may still run at start. The EE rows are the syscall
numbers loaded into v1 just before a `syscall`: the kernel library's
wrappers, which a program links whether or not it calls them. The PS1 rows are the
A0/B0/C0 calls of each PS-X EXE. Missing rows sort first, and then by
how many discs need them.

What is served is read from the switch statements: `hle_fn` and the
procs its cases hand `fno` to, the kernel's `switch abs(n)`, and
`bios_a`/`bios_b`/`bios_c` with `a0_from_b0`. A served case may still
refuse some arguments. Modules inside compressed archives are not seen.
`-bios` takes a retail ROM for reference only (never commit it): the
`rom` column says whether the ROM's module exports the function, and
the per-library summary gives its export count.

## Netplay on one machine

Two headless players on loopback test rollback netplay (core/net.odin)
in either build. Each peer is one process: `PS_NET_BIND` is its own
address, `PS_NET_PEER` the other's, `PS_NET_PLAYER` its slot (1 or 2).
`PS_NET_DELAY` is the input delay in frames (default 2, at most 8),
`PS_NET_HASH` the frames between desync checks (default 60). For tests,
`PS_NET_LAG` adds one-way latency in ms, `PS_NET_DROP` drops that
percent of outgoing packets and `PS_NET_ANY_BUILD=1` takes a peer that
runs another build (both peers print `net: build check off (testing)`);
`PS_PACE=<hz>` paces a headless run, and a different rate on each peer
stands in for clock drift. `PS_PACE_FROM=<vblank>` leaves a headless run
unpaced until that vblank and paces it from there. `PS_STOP_AT=<vblank>`
stops a headless run (SIGSTOP, POSIX hosts only) at that vblank, once, until
a SIGCONT. Give each peer
its own press script (`PS_PRESS`, without conditions) so the peers'
inputs differ and change.

A run with an input delay longer than the latency never predicts, so it
never rolls back: it is the reference. A run with the same delay and
scripts but more latency than the delay (or drops) predicts, rolls back
and reruns, and must reach the same machine at every frame:

```sh
net() { # <out dir> <player> <bind port> <peer port> <press> [VAR=value ...]
	out=$1 p=$2 bind=$3 peer=$4 press=$5; shift 5
	mkdir -p $out
	env PS_SW=1 PS_HEADLESS=1 PS_FRAMES=3600 PS_DUMP=$out PS_DUMP_HASH=1 \
		PS_DUMP_EVERY=60 PS_DATA=$out/data PS_NET_PLAYER=$p \
		PS_NET_BIND=127.0.0.1:$bind PS_NET_PEER=127.0.0.1:$peer \
		PS_PRESS=$press "$@" ./play path/to/game.iso 2>$out/log &
}
A=Start@300,Cross@400,Cross@430,LUp@900+60,Cross@1000,Cross@1030
B=Cross@350,Circle@700,LLeft@900+40,Cross@990,Circle@1020
net ref1 1 7000 7001 "$A" PS_NET_DELAY=8
net ref2 2 7001 7000 "$B" PS_NET_DELAY=8
wait
net rb1 1 7000 7001 "$A" PS_NET_DELAY=8 PS_NET_LAG=200 PS_PACE=60
net rb2 2 7001 7000 "$B" PS_NET_DELAY=8 PS_NET_LAG=200 PS_PACE=57
wait
grep 'net:' ref1/log rb1/log # rollbacks, frames rerun, max back, desync
last() { awk -F'\t' '{h[$1"\t"$2]=$3} END {for (k in h) print k"\t"h[k]}' $1/hashes.tsv | sort; }
for p in 1 2; do cmp <(last ref$p) <(last rb$p); done
```

The reference must report 0 rollbacks, the rollback run some rollbacks
and frames rerun, both `desync -1` with hashes compared. A rerun frame
is dumped again, so only the last line per kind and frame is compared.
`max back` is the deepest rollback in frames rewound, 1 being the
current frame's start; `RB_FRAMES` (core/rollback.odin) is the whole
ring, back to `RB_FRAMES - 1` frames before the current one. Delay 8
with `PS_NET_LAG=250` reaches it. Build `play` with
`-define:PS_FLAT=true` for the FLAT run; the reference is the same pair
in the same build.

### Netplay on wasm

play.wasm has no sockets: core/net_wasi.odin hands its datagrams to the
host's `system:ps_net` imports (`web/net.js`), through SharedArrayBuffer rings
served by a thread that is not the module's. Its build id is the first 8
bytes of the module's SHA-256.

Under Node, `tests/wasi/play.mjs` with `PS_NET_PEER` set serves the rings
with a UDP socket (`tests/wasi/netlink.mjs`), with the same `PS_NET_*`
settings as a native peer (IPv4 addresses, not names). So a wasm peer
plays a native FLAT one: run the `net` pair above with one side as
`node tests/wasi/play.mjs <page dir>/play.wasm $out path/to/game.iso 3600`
and `PS_NET_ANY_BUILD=1` on both sides. Its hashes must be those of the
native FLAT pair with the same scripts and settings.
`node tests/wasi/ring.mjs` checks the rings themselves: full, empty,
oversized and empty datagrams, order, and the counts' wrap.

In the browser, two play pages are the peers, over a WebRTC data channel
(host candidates only). `serve.py --play play.wasm <disc> --net <room>`
prints the two pages' URLs; the pages find each other through its
`/signal` endpoint, which is for development only, not a server to
expose. Each page writes `p<N>/hashes.tsv` beside the result and
`<result>.p<N>.json`. Headless Chrome and Brave hide host addresses
behind mDNS names, which two pages on one machine may fail to resolve:
run them with `--disable-features=WebRtcHideLocalIpsWithMdns`
(Firefox: `media.peerconnection.ice.obfuscate_host_addresses` false).

## The wasm C maths functions

The `wasi_wasm32` build has no C library, so `core/libm_wasi.odin` supplies
the maths functions the tree calls (`sinf`, `cosf`, `expf`, `sin`, `pow`,
`exp2`, `fmax`, `fmin`), so that results match the Linux x86-64 build bit
for bit. `sinf`, `cosf`, `expf`, `pow` and `exp2` are ported from glibc and
match it on every input; `sin` is fdlibm's and matches glibc only on the
inputs the tree passes it. `tests/libm_wasi` checks them: build it for the
host and for `wasi_wasm32`, and `tests/libm_wasi/run.mjs` runs both, the
wasm under Node on `web/wasi.js`, and compares. Run it after any change to
`core/libm_wasi.odin`; it needs Node 24 or newer.

The reference is a glibc compiled for x86-64-v3 or later (FMA), such as
CachyOS's v3 and v4 packages: the ports fuse the multiply-adds that build
fuses. A stock x86-64 glibc picks FMA variants at run time for some of
these functions only, so on it the test can report differences, in `exp2`
for one, that are not bugs in the ports. `run.mjs` refuses a host build that
does not link glibc's `libm.so.6`.

Two differences remain by design. `fmax` and `fmin` follow C on a tie of
`+0` and `-0` (`fmax` gives `+0`, `fmin` gives `-0`), where the host's
`maxpd` and `minpd` pick by operand order. Their one caller,
`texels_read` in `psx/render/gpu.odin`, converts the result to `i32`, so
the sign of a zero never reaches its output; the test leaves the pair out. And a NaN result's sign and payload are
not matched: x86 makes `0/0` negative and wasm leaves NaN signs unspecified,
so the test compares every NaN as one value.

```sh
odin build tests/libm_wasi -collection:ps=. -o:speed -out:libm_host
odin build tests/libm_wasi -collection:ps=. -o:speed -target:wasi_wasm32 -out:libm_wasi.wasm
node tests/libm_wasi/run.mjs libm_host libm_wasi.wasm
```

It covers every `f32` input of `sinf`, `cosf` and `expf` (3 x 2^32
calls, 2 to 3 minutes on 8 cores), `sin` and `pow(2, y)` on the inputs the
tree passes them, `fmax` and `fmin` as `texels_read` calls them
(`simd.reduce_max` and `simd.reduce_min` on `f64` lanes) on every pair of 16 edge values
(NaNs, signed zeros, infinities, extremes, values around integers), and `pow` and `exp2` on 1310720 random inputs. It prints
each input whose result differs (the first 10000) and their count, and
exits 1 if any does; `--only s|c|e|domain` runs one part.

## The browser player

`tests/wasi/host` is the play page's gate program: built for
`wasi_wasm32` into the page's out dir, it runs in `play.html` in place of
`play.wasm` with the same SDL imports, so it needs no disc. It draws a
fixed pattern every frame (exact in 8-bit arithmetic, so the captured
frame is the same bytes in every browser), queues a 440 Hz square wave,
prints each controller and key event, and exits after 6 seconds
(`HOST_SECONDS` in its environment changes that).
`tests/wasi/serve.py --play` serves the page in its test mode, which
presses A on a fake gamepad and the Z key once the first frame is drawn,
and writes the page's report to the result file:

```sh
web/build.sh <out dir>
odin build tests/wasi/host -target:wasi_wasm32 -o:speed -out:<out dir>/host.wasm
python3 tests/wasi/serve.py <out dir> result.json --play host.wasm
python3 tests/wasi/serve.py <out dir> result.json --play host.wasm --no-isolate --port 8766
python3 tests/wasi/serve.py <out dir> result.json --play play.wasm path/to/game.iso --seconds 30
```

The test URL's `disc` parameter may name a disc on another origin only if
that server sends CORS headers and answers the preflight for the page's
`Range` requests: an isolated page (COEP `require-corp`, from the server
or `web/sw.js`) loads nothing cross-origin without them. Open each printed
URL in the browser under test. A headless browser needs
autoplay allowed for the audio to run (Chromium:
`--autoplay-policy=no-user-gesture-required`). WebKitGTK withholds
`SharedArrayBuffer` even from an isolated page unless it runs with
`JSC_useSharedArrayBuffer=1` in the environment; without it the report has
`isolated` true and nothing else, and the page says why. For host.wasm the report
should have `isolated` true, `done.code` 0, `capture` 320x240 with the same
`sha256` in every browser, `audio.frames` over zero with `audio.rms` near
0.25, the log lines `host: pad added`, `host: button 0 down` and `up`,
`host: key Z down` and `up`, and no `errors`. The `--no-isolate` run checks
the service worker path: `controlled` true and `isolated` true after the
page's one reload. `sabUpload` says whether `texSubImage2D` took a view of
the `SharedArrayBuffer` itself (false: the page copies each texture
first). play.wasm runs a game: it is a FLAT build that interprets guest
code (wasm cannot load generated code) and starts none of the
emulator's own host threads (`core.THREADS`), so it is slower than a
desktop build but computes the same frames. Its run should have
`firstPresentMs` set and no `errors`, and, with `--env PS_FRAMES=<n>`,
`done.code` 0 once it stops at that vblank; the gate run below checks
what it computes.

A port's page ([Making a port](porting.md#on-the-web)) has a test of its own,
with a PS1 program and a port of it in `tests/webport`. It builds both,
then does in the browser what a player does: a wrong disc, an option, the
first run, the kept disc. From a tree without changes:

```sh
xvfb-run -a node tests/webport/run.mjs <work dir> chromium webkit
```

The same port as a native build checks the hooks with nothing converted
(`-define:PS_FLAT=true`) and with everything converted (without it); it
prints `webport: ok <frames>` while all is right and `webport: FAIL` if not:

```sh
sh tests/webport/disc/build.sh <work dir>/disc
odin run tests/webport/port -collection:ps=. -define:PS_FLAT=true -- <work dir>/disc/port.iso
```

For a gate run, the test mode takes the module's input from the URL and
sends its output back. Every disc file after the module is served (a
`.cue` with its track files: the module opens the `.cue`); each `--env K=V` is
set in the module's environment, so the `PS_*` settings of a native run
apply; `--no-input` leaves out the fake presses, which would change the
emulation. When the module exits, the page posts each file it wrote and
`ring.pcm` (every sample it queued for the audio device, 16-bit stereo,
before the ring drops what does not fit) to the server, which writes them
beside the result file. The report adds `done.compileMs` (the module's
compile), `done.runMs` (from the module's start to its exit),
`firstPresentMs` (from the Worker's start to the first frame the page
sees), `frames` and `files` (each file's name and size). The page copies
the served disc into the browser's storage (OPFS) first and the module
reads it from there, as with a disc picked on the page; `store` in the
report says how it was read: `kind` `opfs` with `copyMs` (the copy), or,
when the copy fails (no OPFS, a full quota), `kind` `url` with the
`error` and the browser's storage `estimate`. `--store url` skips the
copy and reads the disc by URL (`kind` `url`). With
`PS_DUMP=. PS_DUMP_HASH=1`, `hashes.tsv` lands beside the result file,
and with `PS_AUDIO_DUMP=audio.wav` the mixed audio. Both must be
byte-identical to a native FLAT run with the same settings (its
command is under "The wasm player under Node" below); `ring.pcm` is not compared, since what the ring keeps
depends on the browser's audio clock:

```sh
python3 tests/wasi/serve.py <out dir> run/result.json --play play.wasm game.cue game.bin \
	--env PS_SW=1 --env PS_FRAMES=600 --env PS_DUMP=. --env PS_DUMP_HASH=1 --env PS_DUMP_EVERY=60 \
	--env PS_AUDIO_DUMP=audio.wav --no-input --seconds 600
```

Save states made by the wasm build (FLAT) do not load on a desktop build,
nor the other way round: a snapshot records which model saved it, and a
mismatched load is fatal.

### The launcher's look

`tests/play/look.odin` draws the launcher at a window's and a phone's size with 0,
1, 7 and 60 games and compares it with small pictures kept in `tests/play/look`;
after a change that is meant, `PS_LOOK_WRITE=<directory>` writes them again. It
also checks that words are 4.5 to 1 against what is behind them, that a frame
drawn over the last is the frame drawn whole, that nothing is drawn at rest, and
takes a keyboard, a controller and a finger through every screen.
`tests/play/pad.odin` checks the touch controls' places on 13 screens held both
ways, and what a finger there does. `tests/launcher` checks that the page's module
and the native launcher draw the same bytes; it is not in the block above:

```sh
sh launcher/wasm/build.sh launcher.wasm
odin run tests/launcher -collection:ps=. -- <directory>
node tests/launcher/run.mjs launcher.wasm <directory>
```

### The phone's page

`tests/wasi/pad.mjs` checks the touch pad's layout on 16 screens (every
control in the safe area, 48 px or more, none over another or, upright, over
the picture) and its sums, under Node alone; given a `launcher.wasm`, the same
of the places the page has from it. `tests/wasi/touch.mjs` drives
the page in Chromium's touch emulation (an iPhone 15 Pro's, an iPad's and a
small Android's screen, both ways up) with host.wasm in place of play.wasm:
several fingers at once, slides, the sticks' range, what reaches the control
buffer and the module, the menu, the editor and a hidden page. Given a
homebrew disc, it also goes through the start screen: refused files, copy,
convert, play, Quit and Continue. `ONLY=<part of a device's name>` and
`PART=start` run less. `tests/wasi/touch-webkit.mjs` runs a shorter check in
WebKitGTK, through WebKitWebDriver, whose session is private and stores
nothing. None of them is a phone: Safari's own bars and gestures, silent
mode, interruptions and real touch latency need one.

```sh
node tests/wasi/pad.mjs
PLAYWRIGHT=<playwright's directory> node tests/wasi/touch.mjs <out dir> <shots dir> homebrew.iso
xvfb-run -a node tests/wasi/touch-webkit.mjs <out dir> <shots dir>
```

## ps2autotests

`python3 tests/ps2autotests/run.py` runs the 78 programs of
[ps2autotests](https://github.com/unknownbrackets/ps2autotests), whose output
was recorded on a real PS2, and compares each line. It fetches them once, at a
fixed commit, into `~/.cache/ps-recomp` (or `$PS2AUTOTESTS`); none is in this
repository. The 55 EE programs run in the player on the interpreter, on native
code with `--native`, and under Node with `--wasm play.wasm`; the 23 IOP
programs run on the IOP's interpreter (`tests/ps2autotests/main.odin`). A
program known to differ is listed in the script (`KNOWN`) with the reason.
`--diff` prints the lines that differ.

## The speed page

`web/speed` is a page that answers one question: how long does this device's
graphics chip take to draw a PS2 frame, and drawn in which way? One button,
two to three minutes on a device that keeps up, no game in it. It plays packed GS streams
(docs/gs-stream.md, `web/speed/streams.js`) on the play page's WebGPU GS,
compares the last picture and local memory with the software GS's by hash,
and times each scene in five ways that draw the same (`WAYS` in `speed.js`:
tiles of 8 or 16 pixels, lists of shapes for every 4 or 8, and without the
hiding of what later shapes cover), then the fastest one paced at 60 Hz. For
three scenes it also times shares of the work: the shapes' setup alone, that
and the tiles' loads and stores, and all but the colours. A wrong picture is said before any time, with the first wrong frame
and its pixels as `tests/gs_stream/gs.mjs` draws them. It needs no
cross-origin isolation, no service worker and nothing from other hosts:

```sh
web/speed/build.sh <out dir>
python3 -m http.server -d <out dir>
```

Nothing leaves the browser but by Copy result, which holds the browser's and
the graphics chip's names and the times.

The streams are 16 frames each of free test discs of our own, and
`web/gs-gpu-bench.js`'s made-up frame ("heavy"). To record one, run a disc
with the GS stream's reference consumer, which also has to draw the software
GS's pictures, and pack it. PS_SHOT with every frame in it keeps a headless
run from skipping draws:

```sh
PS_GSGPU=1 PS_SHOT=17,18,...,46 GSS_RECORD=ct16.gss.gz GSS_FROM=20 GSS_FRAMES=24 \
	node tests/wasi/play.mjs play.wasm out ct16.iso 47
node tests/speed/pack.mjs ct16.gss.gz web/speed/streams/ct16.gsp 16
node tests/speed/pack.mjs rtt.gss.gz web/speed/streams/rtt.gsp 16 web/speed/streams/ct16.gsp
node tests/speed/pack.mjs heavy web/speed/streams/heavy.gsp
```

## The wasm player under Node

`tests/wasi/play.mjs` runs play.wasm headless under Node 24 or newer, on
the page's shim and SDL imports (`web/wasi.js`, `web/sdl.js`), with the
software renderer, the only one a wasm build has (no `PS_SW=1` needed). It stops at a vblank (600 by default) and writes a
hash line every 60 frames to `<out dir>/hashes.tsv`. A wasi build is
always FLAT, so its reference is a native FLAT run with the same settings:

```sh
web/build.sh <page dir>
node tests/wasi/play.mjs <page dir>/play.wasm out-wasm path/to/game.iso 600
odin build play -collection:ps=. -o:speed -define:PS_FLAT=true -out:play-flat
mkdir -p out-native
PS_NATIVE=0 PS_SW=1 PS_HEADLESS=1 PS_FRAMES=600 PS_DUMP=out-native \
	PS_DUMP_HASH=1 PS_DUMP_EVERY=60 PS_DATA=out-native/data ./play-flat path/to/game.iso
cmp out-wasm/hashes.tsv out-native/hashes.tsv
```

Both runs start from an empty data directory. A `PS_*` variable set for
play.mjs is passed on to the module.

play.wasm imports its memory, shared (web/build.sh), and a test built for
wasi_wasm32 that a run.mjs runs takes the same flags, as a wasm32 native
blob imports a shared memory (recomp/native/wasm.odin). With `PS_BANDS=n`
above 1 the software GS's band workers run on a pool of n worker_threads
(`tests/wasi/bandlink.mjs`), as the page's run on Workers (web/band.js), and
with `PS_CORES=2n` PS1's raster threads run on up to n of them;
the hashes are the same at every n. With `PS_GSGPU=1` the consumer of
`tests/gs_stream` draws from the GS stream instead, slowly
(docs/gs-stream.md).

A wasm run that records its code and runs learned code, for a PS1 game
or a PS2 game's EE, compiles its new records mid-run
(play/midload_learned.odin): once they have stopped growing for 300
frames, the records no loaded blob covers, at most 480 per compile (for
the EE too: the run compiles the blob's module on its own thread), go to
another instance of the module (`play --learned <psx | ee>`),
in a Worker on the page (web/learn.js) and in a worker_thread under
play.mjs (`tests/wasi/learnlink.mjs`), and the run loads the blob it hands
back. Nothing is stored; the next run compiles its own set as before.
`node tests/wasi/learn.mjs` checks the handoff: a late blob, from a
compile before the one in flight or from the run before, is dropped, and
an empty, failed or oversized one fails. A run
with `PS_DUMP` waits for each compile, so its hashes match a run with
`PS_MIDLOAD=0`. Netplay and rollback runs never load mid-run. With
`COMMIT=test`, `PS_MIDLEARN_CHECK=1` compiles each set in the run too and
logs whether the worker's blob is the same, and `PS_MIDLEARN_STALE=1`
makes each blob stale, so it is dropped. A `COMMIT=test` build finds only
a native blob whose key names `test`.

A native PS1 run compiles the same sets in a child of the player
(`play --learned-midload`, docs/porting.md), and so does a native PS2
run for its EE. tests/play checks it on built-in discs (`midlearn`,
`midlearn_ee`): one compile, waited for, loads its record and leaves no
temporary file; with `PS_MIDLOAD_FAIL=1` the child exits 1, the run
counts the failure and goes on.

### What the page keeps

A game's save has to be there when the page's process ends within a few
frames of it. `tests/wasi/save.mjs` checks the whole way with a PS1 program
that saves through the BIOS (tests/wasi/save; it needs mipsel-linux-gnu-gcc,
genisoimage and playwright): it plays it in the real page, ends the process
0 to 4 frames after the save, opens the page again and reads what the
program loads, in a profile of its own each run. `tests/wasi/kill.mjs` ends
a writer of settings, both kinds of card image and save states at random
moments, and checks every byte of the store after each. Its head has the
command that builds the writer. It prints what a save took of the thread
the game runs on.

```sh
PLAYWRIGHT=<playwright's directory> node tests/wasi/save.mjs <page dir> out-save 10
PLAYWRIGHT=<playwright's directory> node tests/wasi/kill.mjs <page dir> 120
```

`tests/wasi/leave.mjs` leaves the phone's page in the middle of a disc four
ways (hidden, pagehide, hidden from the open menu, hidden while the state
before is written), ends the process once the run is held, and continues it
from the start screen: `node tests/wasi/leave.mjs <page dir> out-leave
<free disc that draws>...`.

`tests/wasi/try.mjs` serves a normal player and a test version of it
(`WEB_TRY`, docs/browser.md) from one plain static host, and does in each what
a player does: each step leaves every file, setting, cached file and service
worker of the other as it was, also after Remove, Forget and an update of
either. It ends without a network. `node tests/wasi/try.mjs <normal dir>
<test dir> out-try [<port dir>]`, with save.mjs's disc as out-try/save.iso.

`tests/wasi/sticks.mjs` plays a PS1 disc that holds the DualShock in analog
mode, one that leaves the pad alone and a PS2 disc: the touch pad has the
right stick, L3, R3 and ANALOG each when the app's would (psx/host/touch.odin
pad_mode_follow), the left stick walks in digital mode, ANALOG moves no part
and takes the left stick from no finger, and the player's own places stay.
`node
tests/wasi/sticks.mjs <page dir> out-sticks <locked .cue> <free .cue> <PS2
disc>`; the free disc is the PS1 homebrew without its pad set-up.

`tests/wasi/renew.mjs` plays an earlier version of a free game, then has the
site give a newer one: it takes the old one's place with the saves on its
memory card, asks first when a place in the game would be lost, and plays the
old one while the new cannot be fetched. `node tests/wasi/renew.mjs <test dir>
<old disc> out-renew`.

`tests/wasi/launcher.mjs` uses the page as the launcher draws it (launcher.wasm,
[launcher-module.md](launcher-module.md)) on a phone's screen both ways up and
in a desktop window. It writes down each call the page makes of the module, has
`tests/launcher/replay` make them of the same launcher built natively, and
compares that picture with the page's canvas, every point. It also tries
the list of buttons a screen reader gets, the tab key, the file picker, a disc
played and gone on from, every touch control, a start without a network, and a
module that is missing or breaks:

```sh
odin build tests/launcher/replay -collection:ps=. -out:replay
PLAYWRIGHT=<playwright's directory> node tests/wasi/launcher.mjs <a WEB_TRY and WEB_FREE build> ./replay out-launcher
```

The other tests of the phone's page use its HTML library, by `launcher=0`.

`tests/wasi/state.mjs` checks the states Continue goes on from: a run that
went on from one is the same machine, byte for byte on a PS1 disc, as one
that never stopped. In the page, `play.html?keep=<seconds>` keeps one that
often, and `?memory=<MiB>` starts at a smaller reservation of memory, as a
phone that refuses the usual one gets.

SIGKILL is not a power cut, and Chromium on Linux is not a phone: neither is
tested.

A headless PS2 game never presents, so its present count stays 0. To count
presents, run it with `PS_HEADLESS=0 node tests/wasi/play.mjs ...`: slower,
and the hashes are the same.

`tests/blob_arch` is pure, so it also runs as a wasi module, where it checks
the wasm32 arch:

```sh
odin build tests/blob_arch -collection:ps=. -target:wasi_wasm32 -out:blob_arch.wasm
node tests/wasi/run.mjs blob_arch.wasm out-test path/to/any/file
```

`tests/rollback` is pure too. As a wasi module it tests the wasm write
tracking (core/rollback_wasi.odin), which compares pages with their shadows:

```sh
odin build tests/rollback -collection:ps=. -target:wasi_wasm32 -out:rollback.wasm
node tests/wasi/run.mjs rollback.wasm out-test path/to/any/file
```

## The gate

`tools/gate/gate.sh BASE BRANCH [GAMES...]` gates a branch against a base
in one run. It builds both refs in fresh worktrees under `tmp/gate/<id>/`.
Phase 1 runs in parallel and unpaced. Each game of `tools/gate/games.tsv`
runs on both builds, and the gate compares their shots, the guest clock, EE RAM
and IOP RAM hashes at the game's `hash` frame, exit, guard and fatal or
unmapped lines. The `hash` frame counts presented frames, which run behind
vblanks in a game that skips frames; a run with no hash lines fails. Beside the runs go
`tests/run.py --since BASE --no-wasm`, the wasm32 checks of `ps2` and
`play`, and a headless Brave smoke (`--web`), these two when the diff
touches the engine. The smoke plays a PS2 disc for `ps2` and `recomp`,
the PS1 disc for `psx`, and both for `core`, `play` and `web`. The wasm
jobs need Node, so the gate lists the ones the diff selects in a SKIP row.
Phase 2 times the games `--time` names (a comma list of `timing` games; a
card names its target and one control), and only when phase 1 passed; with
no `--time` there is no phase 2. Each repeat is a pair, and pairs alternate
base first and branch first (ABBA). A timing run is unpaced up to 300
vblanks before its window (`PS_PACE_FROM`). The timing runs boot in phase
1's pool beside the gate runs, longest first, each stopping itself the
vblank before its paced span (`PS_STOP_AT`) and holding there. Phase 2
starts once phase 1, its side checks and the tests are done, and goes on
with the held runs one at a time, so only one window is timed at once and
nothing else runs in the slot. Phase 1 runs one game run per 2 slot cpus at
once (less the test jobs while they run), within RAM: a run counts
`--run-mib`, a held run the RSS it holds at. When either binary predates
`PS_STOP_AT`, every timing run boots and is timed one at a time in phase 2,
so both sides are timed the same way. `--time-rows FILE` reads the timing
rows of FILE (`games.tsv`'s format) in place of `games.tsv`'s. A run whose window saw other processes keep the slot's
CPUs or the whole machine busier than `--slot-other-max` or
`--machine-other-max` runs again, up to `--noise-retries` times. Each side
reports the least ms/f of its repeats, since other load only adds time, and
the mean user-space instructions per frame (`perf stat`), which vary about
0.3% between runs. The result
goes to `tmp/gate/<id>/result.md`. The base binary and each base phase 1
run that exited clean are cached under `tmp/gate/cache/<base sha>/`, keyed by
everything that sets them (toolchain, build recipe, the game's row, disc,
seed files and run env); timing never is. `--no-cache` runs them afresh, and
only the newest 4 base shas are kept. Both builds run at once.
A game whose `state` column names a presented frame starts every run, the
timing runs too, from a state a FLAT build of the base saved there
(`tmp/gate/states/<game>-<format>.state`, saved once and again only when
the state format, the row's state or press, the disc or the seed changes; the
FLAT build runs only then). A timing run's unpaced span from the state to
`PS_PACE_FROM` is a warmup row in the result, never timed. When either side
does not load the state (a refusal, a format the build does not read, no
state saved before the first shot), both sides of that game boot and the
result's `start` row says why; `--no-states` boots every game.
`--base-odin PATH` builds the base with another odin binary (an A/B of two
toolchains: run main against main); the branch and the tests keep the odin
on `PATH`. The exit code is 0 only when every
phase 1 gate passes. Disc paths and seed data come from
`tools/gate/local.tsv` (see `local.example.tsv`), which stays
uncommitted. `--help` lists the options.

## CI

CI is switched off: changes are checked and tested locally. The workflow,
when on, type-checks every package on Linux and macOS (amd64 and arm64) and
on Windows, and runs the tests on Linux (x86-64, arm64) and Windows. No job
in it runs the tests on macOS.

Before sending a change, check what it touches as the workflow does, with
vet and strict style:

```sh
odin check psx -no-entry-point -collection:ps=. -vet -strict-style
odin check recomp -collection:ps=. -vet -strict-style
odin check recomp -collection:ps=. -target:wasi_wasm32 -vet -strict-style
odin check tests/core -collection:ps=. -vet -strict-style
odin check play -collection:ps=. -vet -strict-style
odin check play -collection:ps=. -target:wasi_wasm32 -vet -strict-style
odin check play -collection:ps=. -target:darwin_arm64 -vet -strict-style
```

The runtime packages (`core`, `core/coldsort`, `core/disc`, `core/learnfile`, `psx`, `ps2`,
`ps2/host`) and `tests/discimg` take `-no-entry-point`; `recomp`, `play`
and the tests do not. Add `-target:` to check another platform, as the workflow does
for `linux_arm64`, `darwin_amd64` and `darwin_arm64`. recomp is also
checked for `wasi_wasm32`, the target of the web converter: a recomp
import of a package that needs the host (such as `core`) fails there.
The web page's scripts have no build step; `node --check` each of
`web/*.js` and `tests/wasi/*.mjs` after editing them.
