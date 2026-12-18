// The x86-64 vector ISA native code is made for. The recompiler picks it
// when it converts (recomp/native make_asm) and writes it in the blob's
// header; the loader (core blob_valid, native_slots) refuses a blob made for
// another, so a blob moved to another CPU, or a run with another ISA
// setting, converts again. Every op has its SSE2 form; the wider ISAs add
// forms the emitter uses where they pay (recomp/vu).
package isa

import "core:os"
import "core:sys/info"

_ :: info // read only on amd64 (detect)

// The ISA word of a blob header: None on hosts that are not x86-64.
Isa :: enum u32 {
	None,
	SSE2,
	AVX2, // AVX and AVX2, the OS saving ymm state
	AVX512, // AVX-512 F, BW, DQ and VL, the OS saving zmm state
}

NAMES := [Isa]string {
	.None   = "none",
	.SSE2   = "sse2",
	.AVX2   = "avx2",
	.AVX512 = "avx512",
}

// core.ENV_PREFIX: this package is below core, which owns the settings.
@(private)
ENV_PREFIX :: #config(ENV_PREFIX, "PS_")

// The widest ISA this CPU and OS run (core:sys/info checks xgetbv).
detect :: proc() -> Isa {
	when ODIN_ARCH != .amd64 {
		return .None
	} else {
		f := info.cpu_features()
		if f >= {.avx512f, .avx512bw, .avx512dq, .avx512vl} {return .AVX512}
		if f >= {.avx, .avx2} {return .AVX2}
		return .SSE2
	}
}

// The ISA code is made for and run with: detect's, or the ISA setting (sse2,
// avx2 or avx512) when it names one no wider than detect's. A wider or
// unknown name is ignored: code the CPU cannot run would fault.
host :: proc() -> Isa {
	best := detect()
	if best == .None {return .None}
	force := os.get_env(ENV_PREFIX + "ISA", context.temp_allocator)
	for name, k in NAMES {
		if k != .None && name == force && k <= best {return k}
	}
	return best
}
