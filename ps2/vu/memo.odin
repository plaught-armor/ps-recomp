package ps2_vu

// VU1 run memo (card 210). Many VU1 runs a frame are tiny programs that
// read a few quadwords of data memory, store one or two and kick one GIF
// packet, the same each frame (sotc's 0020, 0080, 0090 and 0648: about
// 5600 runs a vblank in free roam). For such a run the memo keeps what the
// run did last vblank, at the same start pc and the same ordinal among
// that pc's runs this vblank, and when every input matches it does the
// same again without running the program: the stores, the kick through
// the normal GIF path, the registers it wrote, its cycles and where it
// stopped.
//
// What a run reads. A slot is made only for a run whose inputs are data
// memory and VIF1's TOP and ITOP alone (register-free): every VF lane, VI
// and other register the run reads it wrote first in the same run (VF0 and
// VI0 are constants). It is found by a shadow run in the interpreter that
// follows each pair's reads and writes (memo_pair): a read of a register
// the run has not written makes the run ineligible, so do an upper op
// other than NOP, ITOF, FTOI and ABS (they all read status, as the sticky
// bits merge), the I bit, and every lower op that reads or writes a flag,
// Q, P, R or I. The quadwords it loads before storing all of them are its
// live-in memory, at most MEMO_IN, with their values at the run's start.
// A quadword only the GIF reads is not an input: the replay kicks the
// packet from memory as it is then, as the run would.
//
// Why a replay is the run. The program is the same (same micro memory
// hash), it starts from a drained pipeline (no Q or P pending, no kick
// latched; vu_flags_seed as every start), and every value it reads is a
// live-in that matched or a value it made from those: so it takes the
// same path, makes the same values, stores the same quadwords at the same
// cycle offsets from its start and kicks the same address at the same
// offset. The GIF's view of the packet depends only on those offsets
// (vu1_kick_store: which stored quadwords it had already read), recorded
// per store as kept. Its cycles, TPC and the stale status bits it leaves
// are the compiled run's, recorded from the real run. Register fields it
// does not write keep their values, which the shadow run checks for every
// field (an op the decoder missed shows as a changed field it did not
// list: the run is ineligible).
//
// The shadow and the real run. A record runs the interpreter with
// tracking from the start state, puts registers and memory back, then runs
// the program as memo-off does (compiled) and keeps that run's results.
// The two must agree on every stored quadword, the registers the shadow
// wrote, TPC, the kick address and which stores the GIF had read: if not,
// the pc is never memoized for this micro memory. A slot's results are
// therefore memo-off's: a replay leaves VU1, its memory, PATH1 and
// vu1.cycle (which times VIF1 and the DMA holds, dma.odin hold_at) as
// memo-off would. Not restored: vih (reset at every start, read by no one
// between runs) and the VU1_STATS program run counts.
//
// PS_VU1_MEMO=0 turns it off; =2 checks every hit against a real run
// (memo_verify: the whole VU1 state, memory and latched kick after each)
// and reports differences. It is off
// under VUCHECK, which compares every run both ways. A VU capture
// (VU_CAPTURE, on in play as miss to convert programs mid-run) is taken at
// the start, before the memo (vu1_start); a replayed run takes the path
// its recording's real run took, so it reaches no pc that run did not.
// wasm runs the same code.

import "core:fmt"
import "core:hash/xxhash"
import cmem "core:mem"
import "ps:core"
import mem "../mem"

MEMO_IN :: 8 // live-in quadwords
MEMO_STORES :: 8
MEMO_REGS :: 16 // VF lanes and VIs written
MEMO_ORDS :: 4096 // runs of one pc a vblank with a slot
@(private = "file")
QUADS :: VU1_MEM / 16
@(private = "file")
F_VI :: 128 // field index: VF lanes 0..127 (r * 4 + lane), VI 128..143
@(private = "file")
FIELDS :: 144

@(private = "file")
Memo_Store :: struct {
	q:     u16,
	lanes: u8,
	kept:  bool, // the GIF had read q before the store (vu1_kick_store)
	x:     [4]u32,
}

@(private = "file")
Memo_Slot :: struct {
	hash:      u64, // micro memory hash; 0 empty
	nin, nst:  u8,
	nreg:      u8,
	kick:      bool,
	kick_at:   u8, // the kick comes before store kick_at
	kick_addr: u16,
	kick_dc:   u32, // vu1_kick_cycle less the run's start cycle
	top_read:  bool,
	itop_read: bool,
	top, itop: u32,
	in_q:      [MEMO_IN]u16,
	in_x:      [MEMO_IN][4]u32,
	st:        [MEMO_STORES]Memo_Store,
	reg_f:     [MEMO_REGS]u8,
	reg_x:     [MEMO_REGS]u32,
	delta:     u32, // vu1.cycle the run took
	tpc:       u32,
	stale:     u32, // vu1_status_stale bits the compiled run set
}

@(private = "file")
Memo_Pc :: struct {
	vbl:          u64, // mem.vblanks when ord counted from 0
	ord:          u32,
	hits, misses: u32,
	never:        u64, // micro hash this pc is not memoized under
	slots:        [dynamic]Memo_Slot,
}

// 0 off, 1 on, 2 on with every hit checked.
vu1_memo_mode := 1
vu1_memo_stats: struct {
	hits, misses, cold, records, ineligible, differ, verify_bad, hashes: u64,
}

@(private = "file")
memo_pcs: [len(vu1_micro) / 8]Memo_Pc
@(private = "file")
memo_hash_gen: u32
@(private = "file")
memo_hash: u64

// Shadow run state.
@(private = "package")
memo_rec: bool
@(private = "file")
memo_bad: bool
@(private = "file")
memo_written: [FIELDS]bool
@(private = "file")
memo_vi_first: [16]u32 // the pair (memo_npair) that first wrote each VI
@(private = "file")
memo_npair: u32
@(private = "file")
memo_q: [QUADS]u8 // per quadword: lanes stored (bits 0-3), live-in (4), undo saved (5), stored (6)
@(private = "file")
memo_undo: [QUADS]Vu1_Kept
@(private = "file")
memo_nundo: int
@(private = "file")
memo_sh: Memo_Slot // what the shadow run saw
@(private = "file")
memo_kicked: bool
@(private = "file")
memo_kick_cycle: u32

// VU1_STATS's memo line, at exit.
vu1_memo_print :: proc() {
	st := vu1_memo_stats
	fmt.eprintfln("vu1 memo: %d hits, %d misses, %d cold, %d records, %d ineligible, %d differ, %d verify bad, %d hashes",
		st.hits, st.misses, st.cold, st.records, st.ineligible, st.differ, st.verify_bad, st.hashes)
}

vu1_memo_options :: proc() {
	switch core.env("VU1_MEMO") {
	case "0": vu1_memo_mode = 0
	case "2": vu1_memo_mode = 2
	}
}

// The micro memory's hash, taken again only when its generation changes.
@(private = "file")
memo_micro_hash :: proc() -> u64 {
	if memo_hash_gen != vu1_micro_gen {
		memo_hash_gen = vu1_micro_gen
		memo_hash = xxhash.XXH3_64_default(vu1_micro[:]) | 1
		vu1_memo_stats.hashes += 1
	}
	return memo_hash
}

// Run the VU1 program at addr through the memo (vu1_start, mode on).
vu1_memo_run :: proc(addr: u32) {
	pc := addr & u32(len(vu1_micro) - 1) &~ 7
	p := &memo_pcs[pc / 8]
	h := memo_micro_hash()
	if p.never == h || vu1.pend != 0 || vu1.kick != 0 {
		vu1_exec(addr, true)
		return
	}
	if p.vbl != mem.vblanks {p.vbl, p.ord = mem.vblanks, 0}
	ord := p.ord
	p.ord += 1
	if ord >= MEMO_ORDS {
		vu1_exec(addr, true)
		return
	}
	if int(ord) >= len(p.slots) {resize(&p.slots, int(ord) + 1)}
	s := &p.slots[ord]
	if s.hash != h {
		vu1_memo_stats.cold += 1
		memo_record(p, s, addr, h)
		return
	}
	if !memo_match(s) {
		vu1_memo_stats.misses += 1
		p.misses += 1
		// A pc whose inputs keep changing pays a shadow run each time.
		if p.misses >= 256 && p.hits < p.misses {p.never = h}
		memo_record(p, s, addr, h)
		return
	}
	vu1_memo_stats.hits += 1
	p.hits += 1
	if vu1_memo_mode == 2 && !memo_verify(s, addr) {
		p.never = h
		vu1_memo_stats.verify_bad += 1
		if vu1_memo_stats.verify_bad <= 10 {fmt.eprintfln("vu1 memo: hit at %04x ordinal %d differs from the run", pc, ord)}
	} else if vu1_memo_mode != 2 {
		memo_replay(s)
	}
	vu1_kick_flush()
}

// PS_VU1_MEMO=2 on a hit: the replay, then the real run from the same
// start, both with the kick still latched. The two must leave the same VU1
// (vih and the wide scratch aside: see the header), data memory, status
// staleness and latched kick, quadwords the GIF kept included. The real
// run's state is left; the caller sends its kick.
@(private = "file")
memo_verify :: proc(s: ^Memo_Slot, addr: u32) -> bool #no_bounds_check {
	@(static) mem0, mem1: [VU1_MEM]u8
	@(static) old1: [VU1_MEM / 16]Vu1_Kept
	vu_flags_seed(&vu1)
	v0, stale0, ka0, kc0 := vu1, vu1_status_stale, vu1_kick_addr, vu1_kick_cycle
	mem0 = vu1_mem
	memo_replay(s)
	p := vu1
	mem1 = vu1_mem
	pstale, pka, pkc, pn := vu1_status_stale, vu1_kick_addr, vu1_kick_cycle, vu1_kick_n
	copy(old1[:pn], vu1_kick_old[:pn])
	// Undo the replay.
	for k in vu1_kick_old[:pn] {vu1_kick_kept[k.q] = false}
	vu1_kick_n = 0
	vu1, vu1_status_stale, vu1_kick_addr, vu1_kick_cycle = v0, stale0, ka0, kc0
	vu1_mem = mem0
	vu1_run(addr, true)
	p.vih, p.wide = vu1.vih, vu1.wide
	same := cmem.compare_ptrs(&p, &vu1, size_of(Vu)) == 0 && mem1 == vu1_mem
	same = same && pstale == vu1_status_stale && pn == vu1_kick_n
	if p.kick != 0 {same = same && pka == vu1_kick_addr && pkc == vu1_kick_cycle}
	for k in 0 ..< min(pn, vu1_kick_n) {
		if old1[k] != vu1_kick_old[k] {same = false}
	}
	return same
}

@(private = "file")
memo_match :: proc(s: ^Memo_Slot) -> bool #no_bounds_check {
	for k in 0 ..< int(s.nin) {
		if (^[4]u32)(&vu1_mem[u32(s.in_q[k]) * 16])^ != s.in_x[k] {return false}
	}
	if s.top_read && vifs[1].top != s.top {return false}
	if s.itop_read && vifs[1].itop != s.itop {return false}
	return true
}

// Do what the slot's run did (see the header for why it is the same).
@(private = "file")
memo_replay :: proc(s: ^Memo_Slot) #no_bounds_check {
	vu_flags_seed(&vu1)
	vu1.vih = {}
	c0 := vu1.cycle
	for k in 0 ..< int(s.nst) {
		if s.kick && int(s.kick_at) == k {memo_replay_kick(s, c0)}
		st := &s.st[k]
		m := (^[4]u32)(&vu1_mem[u32(st.q) * 16])
		if st.kept {
			vu1_kick_kept[st.q] = true
			vu1_kick_old[vu1_kick_n] = {u32(st.q), m^}
			vu1_kick_n += 1
		}
		for j in 0 ..< 4 {if st.lanes & (8 >> u8(j)) != 0 {m[j] = st.x[j]}}
	}
	if s.kick && int(s.kick_at) == int(s.nst) {memo_replay_kick(s, c0)}
	for k in 0 ..< int(s.nreg) {
		f := int(s.reg_f[k])
		if f < F_VI {vu1.vf[f >> 2].u[f & 3] = s.reg_x[k]} else {vu1.vi[f - F_VI] = u16(s.reg_x[k])}
	}
	vu1.cycle += s.delta
	vu1.tpc = s.tpc
	vu1_status_stale |= s.stale
}

// The kick latched as the run latched it, at its cycle (snap-saved, so
// kept as memo-off leaves it though nothing reads it after the flush).
@(private = "file")
memo_replay_kick :: proc(s: ^Memo_Slot, c0: u32) {
	vu1_xgkick(s.kick_addr)
	vu1_kick_cycle = c0 + s.kick_dc
}

// The register fields a shadow run must leave alone unless it wrote them.
@(private = "file")
memo_same_regs :: proc(a, b: ^Vu, written: ^[FIELDS]bool, status_mask: u32) -> bool {
	for r in 0 ..< 32 {
		for j in 0 ..< 4 {
			if !written[r * 4 + j] && a.vf[r].u[j] != b.vf[r].u[j] {return false}
		}
	}
	for r in 0 ..< 16 {
		if !written[F_VI + r] && a.vi[r] != b.vi[r] {return false}
	}
	return a.acc.u == b.acc.u && a.q == b.q && a.p == b.p && a.i == b.i && a.r == b.r && a.clip == b.clip &&
		(a.status ~ b.status) & status_mask == 0 && a.mac == b.mac && a.old_mac == b.old_mac &&
		(a.old_status[0] ~ b.old_status[0]) & status_mask == 0 && (a.old_status[1] ~ b.old_status[1]) & status_mask == 0 &&
		(a.old_status[2] ~ b.old_status[2]) & status_mask == 0 && a.old_clip == b.old_clip &&
		a.q_next == b.q_next && a.p_next == b.p_next && a.q_flags == b.q_flags && a.pend == b.pend &&
		a.q_at == b.q_at && a.p_at == b.p_at && a.fbrst == b.fbrst && a.cmsar == b.cmsar &&
		a.mac_lazy == b.mac_lazy && a.mac_raw.u == b.mac_raw.u
}

// The field's value in v.
@(private = "file")
memo_field :: proc(v: ^Vu, f: int) -> u32 {
	return f < F_VI ? v.vf[f >> 2].u[f & 3] : u32(v.vi[f - F_VI])
}

// Shadow run, then the real (compiled) run; keep the real run's results in
// s when the run is eligible and both agree. The real run's kick is sent.
@(private = "file")
memo_record :: proc(p: ^Memo_Pc, s: ^Memo_Slot, addr: u32, h: u64) #no_bounds_check {
	vu1_memo_stats.records += 1
	s.hash = 0
	vu_flags_seed(&vu1) // as micro_exec starts; done again there, unchanged
	v0 := vu1
	stale0 := vu1_status_stale
	// Shadow run: the interpreter, tracked. Status reads in it are not
	// reported (they make the run ineligible anyway).
	memo_bad, memo_kicked = false, false
	memo_written = {}
	memo_vi_first = {}
	memo_npair = 0
	memo_q = {}
	memo_nundo = 0
	memo_sh = {}
	vu1_status_stale = 0
	memo_rec = true
	spc, ended, _ := micro_exec(&vu1, &vu1_table, &vu1_micro_gen, vu1_pairs[:], addr, false, false)
	memo_rec = false
	vu_drain(&vu1)
	if !ended {memo_bad = true}
	if !memo_bad && !memo_same_regs(&vu1, &v0, &memo_written, VU_STATUS_ALL) {memo_bad = true}
	sh_vu := vu1
	for k in 0 ..< int(memo_sh.nst) {
		memo_sh.st[k].x = (^[4]u32)(&vu1_mem[u32(memo_sh.st[k].q) * 16])^
	}
	for k := memo_nundo - 1; k >= 0; k -= 1 {
		u := memo_undo[k]
		(^[4]u32)(&vu1_mem[u.q * 16])^ = u.x
	}
	// Live-in values are the start values, now back in memory.
	for k in 0 ..< int(memo_sh.nin) {memo_sh.in_x[k] = (^[4]u32)(&vu1_mem[u32(memo_sh.in_q[k]) * 16])^}
	vu1 = v0
	// The real run, as memo-off runs it.
	vu1_status_stale = 0
	vu1_run(addr, true)
	stale := vu1_status_stale
	vu1_status_stale = stale0 | stale
	ok := !memo_bad && memo_agree(&sh_vu, spc, &v0, stale)
	if ok {memo_fill(s, &v0, h, stale)} else {
		vu1_memo_stats.ineligible += 1
		p.never = h
	}
	vu1_kick_flush()
}

// The real run, its kick still latched, against the shadow run.
@(private = "file")
memo_agree :: proc(sh: ^Vu, spc: u32, v0: ^Vu, stale: u32) -> bool #no_bounds_check {
	same := true
	if vu1.tpc != spc || (vu1.kick != 0) != memo_kicked {same = false}
	if memo_kicked && vu1_kick_addr != memo_sh.kick_addr {same = false}
	kept := 0
	for k in 0 ..< int(memo_sh.nst) {
		st := &memo_sh.st[k]
		m := (^[4]u32)(&vu1_mem[u32(st.q) * 16])^
		for j in 0 ..< 4 {if st.lanes & (8 >> u8(j)) != 0 && m[j] != st.x[j] {same = false}}
		if st.kept {
			kept += 1
			if !vu1_kick_kept[st.q] {same = false}
		}
	}
	if memo_kicked && kept != vu1_kick_n {same = false}
	for f in 0 ..< FIELDS {
		if memo_written[f] && memo_field(&vu1, f) != memo_field(sh, f) {same = false}
	}
	if !memo_same_regs(&vu1, v0, &memo_written, VU_STATUS_ALL &~ stale) {same = false}
	if !same {vu1_memo_stats.differ += 1}
	return same
}

@(private = "file")
memo_fill :: proc(s: ^Memo_Slot, v0: ^Vu, h: u64, stale: u32) #no_bounds_check {
	s^ = memo_sh // its stores' values are the shadow's, which memo_agree found the real run's
	n := 0
	for f in 0 ..< FIELDS {
		if !memo_written[f] {continue}
		if n == MEMO_REGS {return} // too many: s.hash stays 0
		s.reg_f[n], s.reg_x[n] = u8(f), memo_field(&vu1, f)
		n += 1
	}
	s.nreg = u8(n)
	s.delta = vu1.cycle - v0.cycle
	s.tpc = vu1.tpc
	s.stale = stale
	if s.kick {s.kick_dc = vu1_kick_cycle - v0.cycle}
	s.hash = h
}

// --- Shadow tracking (memo_rec): called from the interpreter. ---

// A load of quadword n (vu_load_q).
memo_load :: proc(n: u16) #no_bounds_check {
	q := u32(n) % QUADS
	if memo_q[q] & 0x0f == 0x0f || memo_q[q] & 0x10 != 0 {return} // all lanes stored first, or live-in already
	if memo_sh.nin == MEMO_IN {
		memo_bad = true
		return
	}
	memo_q[q] |= 0x10
	memo_sh.in_q[memo_sh.nin] = u16(q)
	memo_sh.nin += 1
}

// A store of the dest lanes to quadword n (vu_store_q), before it is made.
memo_store :: proc(n: u16, dest: u32) #no_bounds_check {
	q := u32(n) % QUADS
	if memo_q[q] & 0x20 == 0 {
		memo_q[q] |= 0x20
		memo_undo[memo_nundo] = {q, (^[4]u32)(&vu1_mem[q * 16])^}
		memo_nundo += 1
	}
	// One store a quadword, so a kept quadword's packet value is its value
	// at the run's start.
	if memo_q[q] & 0x40 != 0 || memo_sh.nst == MEMO_STORES {
		memo_bad = true
		return
	}
	memo_q[q] |= u8(dest & 15) | 0x40
	kept := false
	if memo_kicked {
		read := min((vu1.cycle - memo_kick_cycle) / 2, QUADS)
		kept = (q - u32(memo_sh.kick_addr)) % QUADS < read
	}
	memo_sh.st[memo_sh.nst] = {q = u16(q), lanes = u8(dest & 15), kept = kept}
	memo_sh.nst += 1
}

// An XGKICK (vu1_xgkick): noted, not latched, so nothing is sent.
memo_kick :: proc(addr: u16) {
	if memo_kicked {
		memo_bad = true
		return
	}
	memo_kicked = true
	memo_kick_cycle = vu1.cycle
	memo_sh.kick, memo_sh.kick_at, memo_sh.kick_addr = true, memo_sh.nst, addr
}

// The VF lanes, VIs and VIF values one pair reads and writes, before it
// runs (vu_interp, after vu_resolve). A read of a register the run has not
// written, or an op outside the set below, makes the run ineligible
// (memo_bad). Reads are checked before the pair's writes count, as the
// pair reads its operands before it writes.
memo_pair :: proc(uw, lw: u32) #no_bounds_check {
	memo_npair += 1
	// I bit (the lower word is I), and the D and T bits (a debug break).
	if uw & (1 << 31 | 1 << 28 | 1 << 27) != 0 {
		memo_bad = true
		return
	}
	wvf: [2][2]u32 // register, lanes
	nvf := 0
	wvi: [2]u32
	nvi := 0
	// Upper: only NOP, ITOF, FTOI and ABS, which read no flag or ACC.
	if uw & 63 < 0x3c {
		memo_bad = true
		return
	}
	udest := (uw >> 21) & 15
	switch ((uw >> 4) & 0x7c) | (uw & 3) {
	case 0x2f: // NOP
	case 0x10 ..= 0x17, 0x1d: // ITOF, FTOI, ABS: ft = f(fs), lane by lane
		memo_rd_vf((uw >> 11) & 31, udest)
		wvf[nvf] = {(uw >> 16) & 31, udest}
		nvf += 1
	case:
		memo_bad = true
		return
	}
	dest := (lw >> 21) & 15
	ft, fs := (lw >> 16) & 31, (lw >> 11) & 31
	it, is := ft & 15, fs & 15
	switch lw >> 25 {
	case 0x00: // LQ
		memo_rd_vi(is)
		wvf[nvf] = {ft, dest}
		nvf += 1
	case 0x01: // SQ
		memo_rd_vf(fs, dest)
		memo_rd_vi(it)
	case 0x04, 0x08, 0x09: // ILW, IADDIU, ISUBIU
		memo_rd_vi(is)
		wvi[nvi] = it
		nvi += 1
	case 0x05: // ISW
		memo_rd_vi(is)
		memo_rd_vi(it)
	case 0x20: // B
	case 0x21: // BAL
		wvi[nvi] = it
		nvi += 1
	case 0x24: // JR
		memo_rd_br(is)
	case 0x25: // JALR
		memo_rd_br(is)
		wvi[nvi] = it
		nvi += 1
	case 0x28, 0x29: // IBEQ, IBNE
		memo_rd_br(it)
		memo_rd_br(is)
	case 0x2c ..= 0x2f: // IBLTZ, IBGTZ, IBLEZ, IBGEZ
		memo_rd_br(is)
	case 0x40:
		if lw & 63 < 0x3c {
			switch lw & 63 {
			case 0x30, 0x31, 0x34, 0x35: // IADD, ISUB, IAND, IOR
				memo_rd_vi(is)
				memo_rd_vi(it)
				wvi[nvi] = (lw >> 6) & 15
				nvi += 1
			case 0x32: // IADDI
				memo_rd_vi(is)
				wvi[nvi] = it
				nvi += 1
			case:
				memo_bad = true
			}
			break
		}
		switch ((lw >> 4) & 0x7c) | (lw & 3) {
		case 0x30: // MOVE
			memo_rd_vf(fs, dest)
			wvf[nvf] = {ft, dest}
			nvf += 1
		case 0x31: // MR32: lanes rotate
			memo_rd_vf(fs, 15)
			wvf[nvf] = {ft, dest}
			nvf += 1
		case 0x34, 0x36: // LQI, LQD
			memo_rd_vi(is)
			wvi[nvi] = is
			nvi += 1
			wvf[nvf] = {ft, dest}
			nvf += 1
		case 0x35, 0x37: // SQI, SQD
			memo_rd_vf(fs, dest)
			memo_rd_vi(it)
			wvi[nvi] = it
			nvi += 1
		case 0x3b, 0x7b: // WAITQ, WAITP: nothing pends (no DIV or EFU ran)
		case 0x3c: // MTIR: one lane of fs
			memo_rd_vf(fs, 8 >> ((lw >> 21) & 3))
			wvi[nvi] = it
			nvi += 1
		case 0x3d: // MFIR
			memo_rd_vi(is)
			wvf[nvf] = {ft, dest}
			nvf += 1
		case 0x3e: // ILWR
			memo_rd_vi(is)
			wvi[nvi] = it
			nvi += 1
		case 0x3f: // ISWR
			memo_rd_vi(is)
			memo_rd_vi(it)
		case 0x68: // XTOP
			if !memo_sh.top_read {memo_sh.top_read, memo_sh.top = true, vifs[1].top}
			wvi[nvi] = it
			nvi += 1
		case 0x69: // XITOP
			if !memo_sh.itop_read {memo_sh.itop_read, memo_sh.itop = true, vifs[1].itop}
			wvi[nvi] = it
			nvi += 1
		case 0x6c: // XGKICK
			memo_rd_vi(is)
		case:
			memo_bad = true // DIV, SQRT, RSQRT, the R ops, MFP, the EFU
		}
	case:
		memo_bad = true // the flag ops, and any other
	}
	for k in 0 ..< nvf {
		r, lanes := wvf[k][0], wvf[k][1]
		if r == 0 {continue}
		for j in u32(0) ..< 4 {if lanes & (8 >> j) != 0 {memo_written[r * 4 + j] = true}}
	}
	for k in 0 ..< nvi {
		r := wvi[k] & 15
		if r == 0 || memo_written[F_VI + r] {continue}
		memo_written[F_VI + r] = true
		memo_vi_first[r] = memo_npair
	}
}

// A read of VF r's lanes: each must have been written by the run.
@(private = "file")
memo_rd_vf :: proc(r, lanes: u32) #no_bounds_check {
	if r == 0 {return}
	for j in u32(0) ..< 4 {
		if lanes & (8 >> j) != 0 && !memo_written[(r & 31) * 4 + j] {memo_bad = true}
	}
}

@(private = "file")
memo_rd_vi :: proc(r: u32) #no_bounds_check {
	if r & 15 != 0 && !memo_written[F_VI + (r & 15)] {memo_bad = true}
}

// A branch's VI read: vi_branch may give the value from before a write up
// to four pairs back (v.vih), so the run's first write of r must be older
// than that, or the branch could see r's value at the start.
@(private = "file")
memo_rd_br :: proc(r: u32) #no_bounds_check {
	memo_rd_vi(r)
	if r & 15 != 0 && memo_npair - memo_vi_first[r & 15] <= 4 {memo_bad = true}
}
