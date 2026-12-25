#+build !wasm32
// The GS back end on its own thread (GPU renderer, native only; on by
// default, PS_GST=0 keeps it on the EE thread).
//
// The front (gs_write on the EE thread) writes (reg, value) pairs, IMAGE
// data copies, CSR resets and temp-arena frees into a single-producer
// single-consumer ring; the back thread stores the register, bumps ctx_gen
// and runs state.write / state.transfer in the same order the in-thread
// path would. The front publishes its head only every GST_BATCH slots and
// at a join, so the back thread reads slot lines the front wrote long ago
// and the two cores do not trade the lines entry by entry. The front waits
// for the ring to drain (gst_join) before anything that reads back-end
// state: a local-to-host readback, the vblank's scanout and present (but for
// the compute GS's, which can go on without: gsc_ahead), snapshots, compat
// probes, and quit.
//
// Ownership while the thread runs. Back thread: state.regs, ctx_gen, xfer,
// skip_*, screen, scan_fresh, the hw renderer and its caches (hw_cluts,
// hw.dec_map), its own heap allocator and temp arena, and state.q when the
// GIF hands it PACKED data whole (gs_bulk). Front (EE thread): state.siglbl,
// mem.gsregs, gst.ph/ptail and gst_stats. The front reads back-end state only
// after a join.
//
// PACKED data goes over as its qwords, copied in one piece, and the back
// thread decodes the register writes: one copy where a push per register
// cost about 37 cycles each on the EE thread.
package ps2_gs

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:sync"
import "core:thread"
import "core:time"
import "ps:core"

GST_SLOTS :: 1 << 19 // 16-byte slots: 8 MiB
GST_MASK :: GST_SLOTS - 1
GST_BATCH :: 8192 // the front publishes its head at least this often
GST_PUB :: 4096 // the back thread publishes its tail at least this often

// Spins before a waiting front sleeps. The back thread sleeps at once on an
// empty ring: a 2000-spin wait there measured +4% task-clock on jak and no
// faster.
GST_WAIT_SPIN :: 2000

Gst_Kind :: enum u8 {
	Write,
	Transfer, // a: kind | len << 32; the payload fills the next slots
	Skip, // to the ring's end
	Reset, // display_reset
	Temp, // free the back thread's temp arena
	Packed, // a: kind | reg << 16 | (nreg & 15) << 20 | n << 32, b: REGS; n qwords follow
	Q_Reset, // a GIFtag: Q = 1.0
	Frame, // the GS stream's consumer runs what is there, a frame's end
	Flip, // b: a DISPFB written (hurry_flip)
	Scanout, // a vblank the EE's thread did not wait at (gsc_ahead_frame): its Scan_Regs fill the next SCANOUT_SLOTS
}

@(private = "file")
SCANOUT_SLOTS :: (size_of(Scan_Regs) + 15) / 16

GST_SPAN :: 4096 // the most qwords in one Packed entry

Gst_Join :: enum {
	Readback,
	Vblank,
	Snap,
	Probe,
	Quit,
	Big_Transfer,
	Room, // the ring was full
}

@(private)
Gst_Slot :: struct {
	a, b: u64,
}

gst_on: bool

// Each line below is written by one side only.
@(private)
gst: struct {
	ring:     []Gst_Slot,
	th:       ^thread.Thread,
	ph:       u64, // the front's next slot
	ptail:    u64, // the front's last read of tail
	pub:      u64, // the front's last published head
	_:        [64]u8,
	head:     u64, // front: published head
	pwaiting: u32, // front: waits on done
	_:        [52]u8,
	tail:     u64, // back: consumed up to here
	sleeping: u32, // back: asleep or going to sleep on wake
	_:        [52]u8,
	wake:     sync.Futex, // front bumps it to wake the back thread
	_:        [60]u8,
	done:     sync.Futex, // back bumps it to wake a waiting front
	_:        [60]u8,
}

// Counters, all on the front (PS_GST_STATS=1 prints them at quit).
gst_stats: struct {
	writes, xfers, xfer_bytes, resets, flushes, wakes, spans, span_qwords: u64,
	joins:                                             [Gst_Join]u64,
	waited:                                            [Gst_Join]u64, // joins that found work left
	wait_ns:                                           [Gst_Join]u64,
}

// Start the back thread. A snapshot's save or load drains the ring first.
gst_start :: proc() -> bool {
	gst.ring = make([]Gst_Slot, GST_SLOTS, runtime.heap_allocator())
	gst.th = thread.create_and_start(gst_run)
	gst_on = gst.th != nil
	if gst_on {append(&core.snap_quiesce, proc() {gst_join(.Snap)})}
	return gst_on
}

// Publish the head; wake the back thread if it sleeps (it only sleeps on an
// empty ring). The seq_cst store and load pair with the back thread's
// sleeping store and head load, so one of the two sees the other.
@(private)
gst_flush :: proc() {
	gst_stats.flushes += 1
	gst.pub = gst.ph
	intrinsics.atomic_store(&gst.head, gst.ph)
	if intrinsics.atomic_load(&gst.sleeping) != 0 {
		if _, ok := intrinsics.atomic_compare_exchange_strong(&gst.sleeping, 1, 0); ok {
			gst_stats.wakes += 1
			intrinsics.atomic_add(&gst.wake, 1)
			sync.futex_signal(&gst.wake)
		}
	}
}

@(private)
gst_push :: #force_inline proc(a, b: u64) #no_bounds_check {
	h := gst.ph
	if h - gst.ptail >= GST_SLOTS {gst_room(1)}
	gst.ring[h & GST_MASK] = {a, b}
	gst.ph = h + 1
	if h + 1 - gst.pub >= GST_BATCH {gst_flush()}
}

gst_write :: proc(reg: u8, v: u64) {
	gst_stats.writes += 1
	gst_push(u64(reg), v)
}

gst_reset :: proc() {
	gst_stats.resets += 1
	gst_push(u64(Gst_Kind.Reset) << 8, 0)
}

gst_temp :: proc() {
	gst_push(u64(Gst_Kind.Temp) << 8, 0)
	gst_flush()
}

@(private)
gst_flip :: proc(v: u64) {
	gst_push(u64(Gst_Kind.Flip) << 8, v)
}

// The compute GS ends its batch, records and submits: work for this thread, not
// the EE's, which has a whole frame of its own to do next.
@(private)
gst_frame :: proc() {
	gst_push(u64(Gst_Kind.Frame) << 8, 0)
	gst_flush()
}

// A vblank's scanout, for the back thread to do where it stands in the order
// of things.
@(private)
gst_scanout :: proc(r: ^Scan_Regs) #no_bounds_check {
	h := gst_span(SCANOUT_SLOTS + 1)
	gst.ring[h & GST_MASK] = {u64(Gst_Kind.Scanout) << 8, 0}
	(^Scan_Regs)(&gst.ring[(h + 1) & GST_MASK])^ = r^
	gst.ph = h + SCANOUT_SLOTS + 1
	gst_flush()
}

gst_transfer :: proc(data: []u8) #no_bounds_check {
	gst_stats.xfers += 1
	gst_stats.xfer_bytes += u64(len(data))
	n := u64((len(data) + 15) / 16) + 1
	if n > GST_SLOTS / 4 {
		gst_join(.Big_Transfer)
		if state.transfer != nil {state.transfer(data)}
		return
	}
	h := gst_span(n)
	gst.ring[h & GST_MASK] = {u64(Gst_Kind.Transfer) << 8 | u64(len(data)) << 32, 0}
	dst := ([^]u8)(&gst.ring[(h + 1) & GST_MASK])
	intrinsics.mem_copy_non_overlapping(dst, raw_data(data), len(data))
	gst.ph = h + n
	if gst.ph - gst.pub >= GST_BATCH {gst_flush()}
}

gst_q_reset :: proc() {
	gst_push(u64(Gst_Kind.Q_Reset) << 8, 0)
}

// PACKED qwords for the back thread to decode (gs_packed), in entries of at
// most GST_SPAN qwords.
gst_packed :: proc(regs: u64, nreg, reg: u32, data: []u8) #no_bounds_check {
	reg, data := reg, data
	for len(data) >= 16 {
		n := min(len(data) / 16, GST_SPAN)
		gst_stats.spans += 1
		gst_stats.span_qwords += u64(n)
		h := gst_span(u64(n) + 1)
		gst.ring[h & GST_MASK] = {u64(Gst_Kind.Packed) << 8 | u64(reg) << 16 | u64(nreg & 15) << 20 | u64(n) << 32, regs}
		dst := ([^]u8)(&gst.ring[(h + 1) & GST_MASK])
		intrinsics.mem_copy_non_overlapping(dst, raw_data(data), 16 * n)
		gst.ph = h + u64(n) + 1
		if gst.ph - gst.pub >= GST_BATCH {gst_flush()}
		reg = (reg + u32(n)) % nreg
		data = data[16 * n:]
	}
}

// Room for n slots in one piece from the returned head: a Skip pads the
// ring's end when they would wrap.
@(private)
gst_span :: proc(n: u64) -> u64 {
	h := gst.ph
	if (h & GST_MASK) + n > GST_SLOTS {
		skip := GST_SLOTS - (h & GST_MASK)
		gst_room(skip)
		gst.ring[h & GST_MASK] = {u64(Gst_Kind.Skip) << 8, skip}
		h += skip
		gst.ph = h
	}
	gst_room(n)
	return h
}

// Wait until the ring holds room for n more slots past gst.ph.
@(private)
gst_room :: proc(n: u64) {
	if gst.ph + n - gst.ptail <= GST_SLOTS {return}
	gst.ptail = intrinsics.atomic_load_explicit(&gst.tail, .Acquire)
	if gst.ph + n - gst.ptail <= GST_SLOTS {return}
	gst_flush()
	gst_wait(gst.ph + n - GST_SLOTS, .Room)
}

// Wait for the back end to finish everything pushed so far.
gst_join :: proc(why: Gst_Join) {
	gst_stats.joins[why] += 1
	if !gst_on {return}
	if gst.ph != gst.pub {gst_flush()}
	gst_wait(gst.ph, why)
}

// Wait until the back thread's tail reaches t.
@(private)
gst_wait :: proc(t: u64, why: Gst_Join) {
	if intrinsics.atomic_load_explicit(&gst.tail, .Acquire) >= t {
		gst.ptail = intrinsics.atomic_load_explicit(&gst.tail, .Acquire)
		return
	}
	t0 := time.tick_now()
	gst_stats.waited[why] += 1
	for spin := 0; spin < GST_WAIT_SPIN; spin += 1 {
		intrinsics.cpu_relax()
		if intrinsics.atomic_load_explicit(&gst.tail, .Acquire) >= t {break}
	}
	if intrinsics.atomic_load_explicit(&gst.tail, .Acquire) < t {
		intrinsics.atomic_store_explicit(&gst.pwaiting, 1, .Seq_Cst) // seq_cst: pairs with gst_publish
		for {
			v := intrinsics.atomic_load(&gst.done)
			if intrinsics.atomic_load_explicit(&gst.tail, .Seq_Cst) >= t {break}
			sync.futex_wait(&gst.done, u32(v))
		}
		intrinsics.atomic_store_explicit(&gst.pwaiting, 0, .Seq_Cst)
	}
	gst.ptail = intrinsics.atomic_load_explicit(&gst.tail, .Seq_Cst)
	gst_stats.wait_ns[why] += u64(time.tick_since(t0))
	if gpu_census.on {gpu_census.gst_ns += u64(time.tick_since(t0))}
}

@(private)
gst_publish :: #force_inline proc(t: u64) {
	intrinsics.atomic_store_explicit(&gst.tail, t, .Seq_Cst)
	if intrinsics.atomic_load_explicit(&gst.pwaiting, .Seq_Cst) != 0 {
		intrinsics.atomic_add(&gst.done, 1)
		sync.futex_signal(&gst.done)
	}
}

@(private)
gst_run :: proc() {
	// The back end's maps and buffers grow on this thread: give it a heap
	// allocator of its own, never the EE thread's emu allocator.
	context.allocator = runtime.heap_allocator()
	core.perf_thread()
	defer core.perf_thread_end()
	t := u64(0)
	for {
		h := intrinsics.atomic_load_explicit(&gst.head, .Acquire)
		if t == h {
			w := intrinsics.atomic_load(&gst.wake)
			intrinsics.atomic_store(&gst.sleeping, 1) // seq_cst: pairs with gst_flush
			if intrinsics.atomic_load(&gst.head) == t {sync.futex_wait(&gst.wake, u32(w))}
			intrinsics.atomic_store(&gst.sleeping, 0)
			continue
		}
		last := t
		for t != h {
			s := gst.ring[t & GST_MASK]
			switch Gst_Kind(u8(s.a >> 8)) {
			case .Write:
				gs_write_back(u8(s.a), s.b)
				t += 1
			case .Transfer:
				n := s.a >> 32
				src := ([^]u8)(&gst.ring[(t + 1) & GST_MASK])
				if state.transfer != nil {state.transfer(src[:n])}
				t += (n + 15) / 16 + 1
			case .Skip:
				t += s.b
			case .Reset:
				display_reset_back()
				t += 1
			case .Temp:
				free_all(context.temp_allocator)
				t += 1
			case .Packed:
				n := s.a >> 32
				gst_unpack(u32(s.a >> 16) & 15, u32(s.a >> 20) & 15, s.b, ([^]Gst_Slot)(&gst.ring[(t + 1) & GST_MASK])[:n])
				t += n + 1
			case .Q_Reset:
				state.q = 1
				t += 1
			case .Frame:
				gss.consume()
				t += 1
			case .Flip:
				hurry_flip_back(s.b)
				t += 1
			case .Scanout:
				r := (^Scan_Regs)(&gst.ring[(t + 1) & GST_MASK])^
				scanout_now(&r)
				gsc_ahead_ended()
				t += SCANOUT_SLOTS + 1
			}
			if t - last >= GST_PUB {
				gst_publish(t)
				last = t
			}
		}
		gst_publish(t)
	}
}

// A Packed entry's register writes, as gif_run decodes them in-thread.
@(private)
gst_unpack :: proc(reg, nreg: u32, regs: u64, src: []Gst_Slot) #no_bounds_check {
	nreg, reg := nreg, reg
	if nreg == 0 {nreg = 16}
	nib: [16]u8 = ---
	for k in 0 ..< nreg {nib[k] = u8(regs >> (4 * k)) & 0xf}
	for s in src {
		if r, v, ok := gs_packed_decode(nib[reg], s.a, s.b); ok && int(r) < len(state.regs) {gs_write_back(r, v)}
		reg += 1
		if reg == nreg {reg = 0}
	}
}

gst_print :: proc() {
	s := &gst_stats
	fmt.eprintfln(
		"gst: on %v writes %d spans %d span_qwords %d xfers %d xfer_bytes %d resets %d flushes %d wakes %d",
		gst_on,
		s.writes,
		s.spans,
		s.span_qwords,
		s.xfers,
		s.xfer_bytes,
		s.resets,
		s.flushes,
		s.wakes,
	)
	for j in Gst_Join {
		fmt.eprintfln("gst: join %v %d waited %d wait_ms %.3f", j, s.joins[j], s.waited[j], f64(s.wait_ns[j]) / 1e6)
	}
}
