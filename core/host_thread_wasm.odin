#+build wasm32
package core

import "base:intrinsics"
import "base:runtime"
import "core:sync"

// A thread on wasm, which has none of its own: an idle Worker of the host's
// pool (web/band.js), which runs another instance of this module on the same
// shared memory, enters band_entry with its stack pointer at the top of stack
// and its TLS block (__wasm_init_tls) at the bottom, and sets done to 1 once
// band_entry has returned. A package-level @(thread_local) is a plain global
// on wasm, so what runs on one uses none, and nothing of the runtime's that
// one would hold (the temp allocator). The software GS's bands
// (ps2/gs/band_wasm.odin) and the PS1's raster pool
// (psx/render/pool_wasm.odin) run on them.
Host_Thread :: struct {
	run:   proc(data: rawptr),
	data:  rawptr,
	stack: []u8,
	done:  sync.Futex,
}

// Bytes of a thread's stack, and of its TLS block below the stack.
@(private = "file")
STACK :: 1 << 20
@(private = "file")
TLS :: 4096

foreign import ps_band "system:ps_band"

@(default_calling_convention = "c")
foreign ps_band {
	// Run band_entry(t) on an idle pool Worker, its stack pointer at
	// stack_top and its TLS at tls (tls_size bytes there), then store 1 at
	// done and notify it. false when no Worker is idle (or the host has no
	// pool).
	@(link_name = "spawn")
	band_host_spawn :: proc(t: ^Host_Thread, stack_top, tls, tls_size: uintptr, done: ^sync.Futex) -> b32 ---
}

// A pool Worker's entry (web/band.js).
@(export, link_name = "band_entry")
band_entry :: proc "c" (t: ^Host_Thread) {
	context = runtime.default_context()
	t.run(t.data)
}

// Start t, running run(data). t stays where it is until host_thread_reap.
host_thread_start :: proc(t: ^Host_Thread, run: proc(data: rawptr), data: rawptr) -> bool {
	t^ = {run = run, data = data, stack = make([]u8, TLS + STACK)}
	if t.stack == nil {return false}
	base := uintptr(raw_data(t.stack))
	// TLS aligned to 64, the stack's top to 16 (the wasm C ABI).
	tls := (base + 63) &~ 63
	top := (base + TLS + STACK) &~ 15
	if band_host_spawn(t, top, tls, base + TLS - tls, &t.done) {return true}
	delete(t.stack)
	return false
}

// Wait for t's run to return, and free its stack.
host_thread_reap :: proc(t: ^Host_Thread) {
	for intrinsics.atomic_load(&t.done) == 0 {sync.futex_wait(&t.done, 0)}
	delete(t.stack)
}
