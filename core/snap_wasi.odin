package core

import "base:intrinsics"

// `n` bytes of zeroed memory, page aligned as the other targets' mappings
// are: the emulated heap's buddy allocator needs its alignment from the
// start of the block. Pages new to the module, not the heap's: they are zero
// already, and one nothing touches (most of the emulated heap) then takes no
// real memory, where the heap's would be cleared, and so touched, first. A
// phone's browser ends a page for what it touches. The heap's allocator
// takes pages that do not follow its own.
@(private)
snap_map :: proc(n: int) -> []u8 {
	WASM_PAGE :: 64 << 10
	was := intrinsics.wasm_memory_grow(0, uintptr((n + WASM_PAGE - 1) / WASM_PAGE))
	assert(was >= 0, "snapshot memory")
	return ([^]u8)(uintptr(was) * WASM_PAGE)[:n]
}

// Linux gives the heap's free pages back after a state load; here a no-op.
@(private)
heap_trim :: proc() {}
