#+build wasm32
package ps2_gs

import "base:intrinsics"
import "ps:core"

foreign import ps_band "system:ps_band"

@(default_calling_convention = "c")
foreign ps_band {
	// Give a consumer the stream's control block at ctl (docs/gs-stream.md):
	// it sets ctl.consumer to 1 before or after this returns true. false when
	// the host has none. nil: only whether there is one now. In ps_band, the
	// module every host of a wasm build already gives (web/band.js).
	@(link_name = "gs_attach")
	gss_host_attach :: proc(ctl: ^Gss_Ctl) -> b32 ---
}

// Words in the ring, 8 MiB.
@(private)
GSS_RING :: 1 << 21

// Whether the host has a consumer now, for a run that began on the software
// GS (PS_GSGPU=later).
gss_live_ready :: proc() -> bool {return bool(gss_host_attach(nil))}

// Streams to the host's consumer from now on, the software GS drawing
// nothing: at the start, or later between two frames, its band workers
// stopped then. False, with nothing changed, when the host has none. bands:
// the workers the software GS starts with if the consumer is lost later.
gss_live_start :: proc(bands: int) -> bool {
	gss_make()
	if core.host_allocator.procedure != nil {context.allocator = core.host_allocator}
	c := new(Gss_Ctl)
	ring := make([]u32, GSS_RING)
	c^ = {
		magic      = GSS_MAGIC,
		version    = 1,
		ring       = u32(uintptr(raw_data(ring))),
		ring_words = GSS_RING,
		vram       = u32(uintptr(&vram)),
		vram_words = VRAM_WORDS,
		producer   = 1,
		self       = u32(uintptr(c)),
	}
	gss.ctl, gss.ring, gss.bands = c, ring, bands
	if !gss_host_attach(c) {
		gss.ctl, gss.ring = nil, nil
		delete(ring)
		free(c)
		return false
	}
	for _ in 0 ..< GSS_PATIENCE {
		if intrinsics.atomic_load(&c.consumer) != 0 {break}
		gss_sleep(&c.consumer, 0)
	}
	if intrinsics.atomic_load(&c.consumer) != 1 {
		// It may still wake up and look: the block and the ring stay.
		intrinsics.atomic_store(&c.producer, 0)
		gss.ctl, gss.ring = nil, nil
		return false
	}
	band_set(1)
	gss_go()
	return true
}
