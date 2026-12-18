package vu

// Width-2 vertex-major batches of VU1 loops (card 188), the plan side:
// wide2_plan proves a loop with branches inside it can run two laps at
// once, and wide2_emit (native.odin) compiles the plan.
//
// The loop's lap is a common part, from the loop's first pair (head) to
// its first branch (b0) and that branch's delay slot, then a region: the
// paths from b0's two successors, each ending at a branch back to head
// (its delay slot included). Lane 0 runs lap n, lane 1 lap n + 1. The
// common part's halves run in two passes over both lanes: pass A (uppers
// both lanes at once, lowers lane 0 then lane 1, pair by pair) and pass B,
// which holds the halves that need lane 0's whole lap first: those that
// read a value the lap before wrote (carried), clip, or a B output. Between
// them the shift sets lane 1's carried values to lane 0's and lane 0's to
// its entry values. The region's uppers, equal on every path, run in pass
// A; its lowers and all branches run last, lane 0's path then lane 1's
// (pass R), with each lane's own branches.
//
// Comps: each lane of each VF field (4 n + lane, lane 0 x), ACC's at
// 4 * 34, Q (W2_Q), and each VI (W2_VI + r). Clip is followed apart.

W2_LEN :: 64 // pairs in the common part and any one path, together
W2_PATHS :: 256 // paths a window may hold
W2_CHECKS :: 4 // base pairs the entry checks for overlap at run time
W2_ACCS :: 160 // memory accesses followed
W2_Q :: 144
W2_VI :: 148
W2_COMPS :: W2_VI + 16

// The pass that runs a half: None for a NOP.
Wide2_Class :: enum u8 {None, A, B, R}

// A path of the region: the pairs it runs in order, delay slots included,
// its branch back to head, and the branches it takes, b0's and the back
// branch's included.
Wide2_Path :: struct {
	pcs:   [W2_LEN]u16,
	n:     int,
	back:  int,
	taken: int,
}

// An overlap check at entry: memory at base VI x (WIDE_CONST: 0) plus
// xlo ..= xhi must not meet base y's, quadwords mod 1024.
Wide2_Check :: struct {
	x, y:               i8,
	xlo, xhi, ylo, yhi: i32,
}

Wide2_Plan :: struct {
	head, b0, common:    int, // common: pairs head ..= b0 + 1
	paths:               [dynamic]Wide2_Path, // temp allocator
	cls:                 [W2_LEN][2]Wide2_Class, // the common part's halves: [0] upper, [1] lower
	adj:                 [W2_LEN]i32, // a pass-B lower's offset change: its base is an induction
	remap:               u64, // the fields a lap writes, Q as W_QFIELD
	shift:               [36]u8, // per field, the lanes the shift moves
	shift_q:             bool,
	hoist:               int, // the common LQ lane 0 runs first, into lane 1, or -1
	hoist_adj:           i32,
	ind:                 u16, // the inductions: VIs the common part steps by delta
	delta:               [16]i16,
	region_vi:           u16, // VIs only the region writes, read carried: lane 0's copied to lane 1
	div:                 int, // the Q op's offset from head, or -1
	checks:              [W2_CHECKS]Wide2_Check,
	n_checks:            int,
	max_taken:           int,
	flags_a, flags_b:    bool, // MAC and status writers in pass A, in pass B
	flags_last_b:        bool, // the lap's last such writer is in pass B
	vih_clear:           bool,
	tail:                bool, // no region: b0 branches back to head
}

@(private = "file")
W2_Comps :: [3]u64

@(private = "file")
c_set :: proc(s: ^W2_Comps, c: int) {s[c >> 6] |= u64(1) << u64(c & 63)}

@(private = "file")
c_has :: proc(s: W2_Comps, c: int) -> bool {return s[c >> 6] & (u64(1) << u64(c & 63)) != 0}

@(private = "file")
c_any :: proc(a, b: W2_Comps) -> bool {return a[0] & b[0] != 0 || a[1] & b[1] != 0 || a[2] & b[2] != 0}

// One half as the plan follows it.
@(private = "file")
Wide2_Half :: struct {
	reads, writes: W2_Comps,
	k, pos:        int, // the pair; its place in the lap, 2 per pair
	upper:         bool,
	fc, clip:      bool, // reads clip (FC ops); CLIP
	q_issue:       bool,
	flags:         bool, // writes MAC and status
	mem:           Wide_Mem,
	nop:           bool,
}

@(private = "file")
vi_bit :: proc(r: u32) -> u16 {return u16(1) << (r & 15)}

// The VIs lower op lw reads and writes, vi0 left out.
@(private = "file")
wide2_vi_use :: proc(lw: u32) -> (reads, writes: u16) {
	is, it, id := (lw >> 11) & 15, (lw >> 16) & 15, (lw >> 6) & 15
	key := ((lw >> 4) & 0x7c) | (lw & 3)
	switch lw >> 25 {
	case 0x00: reads = vi_bit(is) // LQ
	case 0x01: reads = vi_bit(it) // SQ
	case 0x04: reads, writes = vi_bit(is), vi_bit(it) // ILW
	case 0x05: reads = vi_bit(is) | vi_bit(it) // ISW
	case 0x08, 0x09: reads, writes = vi_bit(is), vi_bit(it) // IADDIU, ISUBIU
	case 0x10, 0x12, 0x13: writes = vi_bit(1) // FCEQ, FCAND, FCOR
	case 0x1c: writes = vi_bit(it) // FCGET
	case 0x28, 0x29: reads = vi_bit(is) | vi_bit(it) // IBEQ, IBNE
	case 0x2c ..= 0x2f: reads = vi_bit(is) // IBGEZ, IBGTZ, IBLEZ, IBLTZ
	case 0x40:
		if lw & 63 < 0x3c {
			switch lw & 63 {
			case 0x32: reads, writes = vi_bit(is), vi_bit(it) // IADDI
			case 0x30, 0x31, 0x34, 0x35: reads, writes = vi_bit(is) | vi_bit(it), vi_bit(id)
			}
		} else {
			switch key {
			case 0x34, 0x36: reads, writes = vi_bit(is), vi_bit(is) // LQI, LQD
			case 0x35, 0x37: reads, writes = vi_bit(it), vi_bit(it) // SQI, SQD
			case 0x3c: writes = vi_bit(it) // MTIR
			case 0x3d: reads = vi_bit(is) // MFIR
			case 0x3e: reads, writes = vi_bit(is), vi_bit(it) // ILWR
			case 0x3f: reads = vi_bit(is) | vi_bit(it) // ISWR
			}
		}
	}
	return reads & ~u16(1), writes & ~u16(1)
}

// The halves of pair k at lap place j, in the order its mode runs them,
// with VIs followed in v. A branch's lower only reads VIs.
@(private = "file")
wide2_halves :: proc(pairs: []Pair, k, j: int, v: ^Wide_Vi) -> (h: [2]Wide2_Half, why: Wide_Refuse) {
	p := pairs[k]
	ur := wide_upper(p.uw, true) or_return
	lr: Wide_Rw
	mem: Wide_Mem
	lr.write = 0xff
	if p.branch == .None {lr, mem = wide_lower(p.lw, v, true) or_return}
	lower_first := p.mode == .Lower_First
	for &x, n in h {
		upper := (n == 0) != lower_first
		rw := ur if upper else lr
		x.k, x.pos, x.upper = k, 2 * j + n, upper
		for m, f in rw.reads {for b in 0 ..< 4 {if m & (8 >> u32(b)) != 0 {c_set(&x.reads, 4 * f + b)}}}
		if rw.write != 0xff {for b in 0 ..< 4 {if rw.lanes & (8 >> u32(b)) != 0 {c_set(&x.writes, 4 * int(rw.write) + b)}}}
		if rw.q_read {c_set(&x.reads, W2_Q)}
		if rw.q_write {c_set(&x.writes, W2_Q)}
		x.fc = rw.clip_read && !rw.clip_write
		x.clip = rw.clip_write
		if upper {
			x.flags = p.flags != .None
			x.nop = p.uw == 0x000002ff
		} else {
			x.mem = mem
			x.q_issue = q_issue(p) != 0
			r, w := wide2_vi_use(p.lw)
			for i in 1 ..< 16 {
				if r & (1 << u16(i)) != 0 {c_set(&x.reads, W2_VI + i)}
				if w & (1 << u16(i)) != 0 {c_set(&x.writes, W2_VI + i)}
			}
			x.nop = p.lw == 0x8000033c
		}
	}
	return
}

// Follows the region from pair at, adding each path that ends at a branch
// back to head to pl.paths.
@(private = "file")
wide2_walk :: proc(pl: ^Wide2_Plan, pairs: []Pair, mask: u32, delayed, enter: []bool, at: int, path: Wide2_Path) -> Wide_Refuse {
	path := path
	k := at
	for {
		if k + 1 >= len(pairs) || pl.common + path.n + 2 > W2_LEN {return .Paths}
		p := pairs[k]
		path.pcs[path.n] = u16(k)
		path.n += 1
		if p.branch == .None {
			k += 1
			continue
		}
		if p.branch != .Cond || pairs[k + 1].branch != .None {return .Inner_Branch}
		path.pcs[path.n] = u16(k + 1)
		path.n += 1
		t := int(branch_target(p.lw, u32(k) * 8, mask) / 8)
		if t == pl.head {
			if len(pl.paths) >= W2_PATHS {return .Paths}
			path.back, path.taken = k, path.taken + 1
			append(&pl.paths, path)
			return .None
		}
		if t <= k + 1 || t >= len(pairs) {return .Inner_Branch}
		if pairs[t - 1].branch != .None || delayed[t] || enter[t] {return .Inner_Branch}
		taken := path
		taken.taken += 1
		if why := wide2_walk(pl, pairs, mask, delayed, enter, t, taken); why != .None {return why}
		k += 2
	}
}

// A memory access of one lane: its base (an entry VI of lane 0, WIDE_CONST
// or WIDE_UNKNOWN) and quadword offset, its order run serially and in the
// batch.
@(private = "file")
Wide2_Acc :: struct {
	reg:          i8,
	c:            i32,
	store:        bool,
	serial, batch: u32,
}

// Whether accesses x and y, run in another order than serially, still
// meet nothing: one base, offsets apart; two bases, an entry check.
@(private = "file")
wide2_apart :: proc(pl: ^Wide2_Plan, x, y: Wide2_Acc) -> Wide_Refuse {
	if !x.store && !y.store {return .None}
	if (x.serial < y.serial) == (x.batch < y.batch) {return .None}
	if x.reg == WIDE_UNKNOWN || y.reg == WIDE_UNKNOWN {return .Store_Load}
	if x.reg == y.reg {return .Raw if (x.c - y.c) & 0x3ff == 0 else .None}
	a, b := x, y
	if a.reg > b.reg {a, b = y, x}
	for &ck in pl.checks[:pl.n_checks] {
		if ck.x != a.reg || ck.y != b.reg {continue}
		ck.xlo, ck.xhi = min(ck.xlo, a.c), max(ck.xhi, a.c)
		ck.ylo, ck.yhi = min(ck.ylo, b.c), max(ck.yhi, b.c)
		if ck.xhi - ck.xlo >= 1023 || ck.yhi - ck.ylo >= 1023 {return .Range}
		return .None
	}
	if pl.n_checks == W2_CHECKS {return .Checks}
	pl.checks[pl.n_checks] = {a.reg, b.reg, a.c, a.c, b.c, b.c}
	pl.n_checks += 1
	return .None
}

// The plan of a width-2 batch of the VU1 loop at pair head, or why there
// is none. As wide_plan's pairs, ext, delayed, enter and fix; mask the
// program's pc mask. Runs where wide_plan refuses a loop.
@(private)
wide2_plan :: proc(pairs: []Pair, ext: []bool, head: int, mask: u32, delayed, enter: []bool, fix: []Fix) -> (pl: Wide2_Plan, why: Wide_Refuse) {
	pl.head, pl.hoist, pl.div = head, -1, -1
	pl.vih_clear = delayed[head] || enter[head]
	pl.paths = make([dynamic]Wide2_Path, 0, 8, context.temp_allocator)
	b0 := head
	for b0 < len(pairs) && b0 - head < W2_LEN && pairs[b0].branch == .None {b0 += 1}
	if b0 + 2 >= len(pairs) || b0 - head + 2 > W2_LEN || pairs[b0].branch != .Cond {return pl, .Paths}
	if pairs[b0 + 1].branch != .None {return pl, .Inner_Branch}
	pl.b0, pl.common = b0, b0 + 2 - head
	t0 := int(branch_target(pairs[b0].lw, u32(b0) * 8, mask) / 8)
	if t0 == head {
		// No region: b0 is the back branch, the one path of no pairs.
		pl.tail = true
		append(&pl.paths, Wide2_Path{back = b0, taken = 1})
	} else {
		if t0 <= b0 + 1 || t0 >= len(pairs) {return pl, .Paths}
		if pairs[t0 - 1].branch != .None || delayed[t0] || enter[t0] {return pl, .Inner_Branch}
		wide2_walk(&pl, pairs, mask, delayed, enter, b0 + 2, {back = -1}) or_return
		wide2_walk(&pl, pairs, mask, delayed, enter, t0, {back = -1, taken = 1}) or_return
	}
	for path in pl.paths {pl.max_taken = max(pl.max_taken, path.taken)}

	// Each pair as the batch can run it.
	check :: proc(pairs: []Pair, ext, delayed, enter: []bool, fix: []Fix, head, k: int) -> Wide_Refuse {
		p := pairs[k]
		if ext != nil && !ext[k] {return .Ext}
		if p.ebit || p.ibit || leave_pair(pairs, k) {return .E_Bit}
		if p.mode != .Serial && p.mode != .Lower_First {return .Mode}
		if p.lap != .None {return .Lap}
		if p.lazy {return .Flag_Old}
		f := fix[k]
		if f.saved != {} || f.save != {} {return .Fixed}
		if k != head && enter[k] {return .Vih}
		if p.branch != .None && delayed[k] && !f.fixed {return .Delayed}
		if p_issue(p) != 0 || p_waits(p) {return .Waits}
		for g in Flag {if g != .Clip && p.reads[g] != 0 {return .Flag_Read}}
		for g in Flag {if g != .Clip && p.out[g] & ~DEPTH_NOW != 0 {return .Flag_Old}}
		return .None
	}
	for k in head ..< b0 + 2 {check(pairs, ext, delayed, enter, fix, head, k) or_return}
	for path in pl.paths {for j in 0 ..< path.n {check(pairs, ext, delayed, enter, fix, head, int(path.pcs[j])) or_return}}
	{
		r, _ := wide2_vi_use(pairs[b0].lw)
		_, w := wide2_vi_use(pairs[b0 + 1].lw)
		if r & w != 0 {return pl, .Delayed}
	}

	// The common part, then path 0's region uppers: the lap's halves that
	// run in passes A and B.
	v: Wide_Vi
	for r in 1 ..< 16 {v.sym[r] = {i8(r), 0}}
	lap := make([dynamic]Wide2_Half, 0, 2 * W2_LEN, context.temp_allocator)
	for k in head ..< b0 + 2 {
		h := wide2_halves(pairs, k, k - head, &v) or_return
		append(&lap, h[0], h[1])
	}
	common_vi := v
	n_common := len(lap)
	common_w: W2_Comps
	for x in lap {for i in 0 ..< 3 {common_w[i] |= x.writes[i]}}
	// Inductions: VIs the common part writes as their entry value plus a constant.
	for r in 1 ..< 16 {
		if common_vi.written & (1 << u16(r)) == 0 {continue}
		s := common_vi.sym[r]
		if s.reg == i8(r) {
			pl.ind |= 1 << u16(r)
			pl.delta[r] = s.c
		}
	}

	// The region, path by path: uppers equal on all, lowers' comps.
	region_w, region_r, uppers_rw: W2_Comps // region lowers' writes and reads; region uppers' reads and writes
	region_lw: W2_Comps // the comps region lowers write, uppers' left out
	accs := make([dynamic]Wide2_Acc, 0, W2_ACCS, context.temp_allocator)
	region_accs := make([dynamic]Wide2_Acc, 0, W2_ACCS, context.temp_allocator)
	ups0: [W2_LEN]u32
	n_ups0 := 0
	for path, pi in pl.paths {
		pv := common_vi
		ups: [W2_LEN]u32
		n_ups := 0
		seen_w: W2_Comps // written so far in this path's region
		for j in 0 ..< path.n {
			k := int(path.pcs[j])
			h := wide2_halves(pairs, k, pl.common + j, &pv) or_return
			for x in h {
				if x.upper {
					if !x.nop {
						ups[n_ups] = pairs[k].uw
						n_ups += 1
					}
					if pi == 0 {append(&lap, x)}
					for i in 0 ..< 3 {uppers_rw[i] |= x.reads[i] | x.writes[i]}
					if x.clip && j != path.n - 1 {return pl, .Clip}
					continue
				}
				if x.q_issue {return pl, .Waits}
				for i in 0 ..< 3 {
					region_r[i] |= x.reads[i]
					region_lw[i] |= x.writes[i]
				}
				// A region-only VI read before the path writes it: carried from lane 0.
				for r in 1 ..< 16 {
					c := W2_VI + r
					if c_has(x.reads, c) && !c_has(seen_w, c) && !c_has(common_w, c) {pl.region_vi |= 1 << u16(r)}
				}
				for i in 0 ..< 3 {seen_w[i] |= x.writes[i]}
				if x.mem.kind != .None {
					if len(region_accs) == W2_ACCS {return pl, .Stores}
					append(&region_accs, Wide2_Acc{x.mem.at.reg, i32(x.mem.at.c) + x.mem.off, x.mem.kind != .Load, 0, 0})
				}
			}
		}
		if pi == 0 {
			ups0, n_ups0 = ups, n_ups
		} else if n_ups != n_ups0 || ups != ups0 {
			return pl, .Region
		}
		// One CLIP, on the last pair; none, and no clip read, with no region.
		if path.n == 0 {
			for x in lap {if x.clip || x.fc {return pl, .Clip}}
			continue
		}
		last := int(path.pcs[path.n - 1])
		if pairs[last].uw & 0x7ff != 0x1ff {return pl, .Clip}
	}
	for i in 0 ..< 3 {region_w[i] = region_lw[i]}
	for r in 1 ..< 16 {if !c_has(region_w, W2_VI + r) {pl.region_vi &= ~(u16(1) << u16(r))}}
	// No CLIP in the common part.
	for x in lap[:n_common] {if x.clip {return pl, .Clip}}
	// Region lowers and region uppers touch no comp one of them writes.
	{
		uw: W2_Comps
		for x in lap[n_common:] {for i in 0 ..< 3 {uw[i] |= x.writes[i]}}
		vf_mask := W2_Comps{~u64(0), ~u64(0), (u64(1) << u64(W2_VI - 128)) - 1}
		lw_vf := W2_Comps{region_lw[0] & vf_mask[0], region_lw[1] & vf_mask[1], region_lw[2] & vf_mask[2]}
		if c_any(lw_vf, uppers_rw) || c_any(uw, region_r) {return pl, .Region}
	}
	// Region lowers write no VF, ACC or Q comp the common part leaves, and no induction.
	for c in 0 ..< W2_VI {if c_has(region_w, c) && !c_has(common_w, c) {return pl, .Region}}
	for r in 1 ..< 16 {if pl.ind & (1 << u16(r)) != 0 && c_has(region_w, W2_VI + r) {return pl, .Region}}

	// The lap's writes; then which comps the lap reads carried.
	lap_w: W2_Comps
	for x in lap {for i in 0 ..< 3 {lap_w[i] |= x.writes[i]}}
	first_w: [W2_COMPS]int
	for &f in first_w {f = max(int)}
	for x in lap {for c in 0 ..< W2_COMPS {if c_has(x.writes, c) && first_w[c] == max(int) {first_w[c] = x.pos}}}
	carried :: proc(x: Wide2_Half, c: int, lap_w: W2_Comps, first_w: ^[W2_COMPS]int) -> bool {
		return c_has(x.reads, c) && c_has(lap_w, c) && first_w[c] >= x.pos
	}
	// No carried read of a comp the region's lowers write; VIs carried
	// only as inductions.
	for x in lap {
		for c in 0 ..< W2_COMPS {
			if !c_has(x.reads, c) {continue}
			if c_has(region_w, c) && first_w[c] >= x.pos {return pl, .Vf_Carried if c < W2_VI else .Vi_Carried}
			if c >= W2_VI && carried(x, c, lap_w, &first_w) && pl.ind & (1 << u16(c - W2_VI)) == 0 {return pl, .Vi_Carried}
		}
	}
	// Region-only VIs read carried: passes A and B must not read them.
	for r in 1 ..< 16 {
		if pl.region_vi & (1 << u16(r)) == 0 {continue}
		for x in lap {if c_has(x.reads, W2_VI + r) {return pl, .Vi_Carried}}
	}

	// The hoist: a field one common LQ alone writes, read carried by uppers alone.
	{
		lq := -1
		for x, xi in lap[:n_common] {
			if x.upper || x.mem.kind != .Load || pairs[x.k].lw >> 25 != 0x00 {continue}
			ok, wanted := true, false
			for c in 0 ..< W2_Q {
				if !c_has(x.writes, c) {continue}
				for y, yi in lap {
					if yi != xi && c_has(y.writes, c) {ok = false}
					if carried(y, c, lap_w, &first_w) {
						if !y.upper || yi >= n_common {ok = false}
						wanted = true
					}
				}
				if c_has(region_w, c) || c_has(region_r, c) {ok = false}
			}
			base := x.mem.at.reg
			if base != WIDE_CONST && (base < 0 || (pl.ind & (1 << u16(base)) == 0 && common_vi.written & (1 << u16(base)) != 0)) {ok = false}
			if ok && wanted {
				if lq >= 0 {
					lq = -2
					break
				}
				lq = xi
			}
		}
		if lq >= 0 {
			x := lap[lq]
			pl.hoist = x.k
			base := x.mem.at.reg
			d := i32(pl.delta[base]) if base >= 1 && base < 16 else 0
			pl.hoist_adj = i32(x.mem.at.c) - d
			if x.mem.off + pl.hoist_adj < -1024 || x.mem.off + pl.hoist_adj > 1023 {pl.hoist = -1}
		}
	}
	hoisted: W2_Comps
	if pl.hoist >= 0 {for x in lap[:n_common] {if x.k == pl.hoist && !x.upper {hoisted = x.writes}}}

	// Classes, in lap order: B for a carried read (but of the hoist), a
	// read of a B output, or a clip read.
	cls_w: [W2_COMPS]Wide2_Class
	cls := make([]Wide2_Class, len(lap), context.temp_allocator)
	for x, xi in lap {
		b := x.fc
		for c in 0 ..< W2_COMPS {
			if !c_has(x.reads, c) {continue}
			if cls_w[c] == .B {b = true}
			if c < W2_VI && carried(x, c, lap_w, &first_w) && !c_has(hoisted, c) {b = true}
		}
		// b0's lower runs in pass R.
		if !x.upper && x.k == b0 {
			cls[xi] = .R
			continue
		}
		cls[xi] = .B if b else .A
		if xi >= n_common && b {return pl, .Region}
		for c in 0 ..< W2_COMPS {if c_has(x.writes, c) {cls_w[c] = cls[xi]}}
	}
	if pl.hoist >= 0 {for x, xi in lap[:n_common] {if x.k == pl.hoist && !x.upper && cls[xi] != .A {return pl, .Shift}}}
	// Per comp: A and B writers, B reads, A's last write.
	a_w, b_w: W2_Comps
	last_a: [W2_COMPS]int
	for &l in last_a {l = -1}
	for x, xi in lap {
		for c in 0 ..< W2_COMPS {
			if !c_has(x.writes, c) {continue}
			switch cls[xi] {
			case .A:
				c_set(&a_w, c)
				last_a[c] = x.pos
			case .B: c_set(&b_w, c)
			case .None, .R:
			}
		}
	}
	if c_any(a_w, b_w) {return pl, .Class}
	for x, xi in lap {
		for c in 0 ..< W2_COMPS {
			if !c_has(x.reads, c) {continue}
			car := carried(x, c, lap_w, &first_w)
			if car && c_has(b_w, c) {return pl, .Class}
			if cls[xi] != .B {continue}
			if c_has(hoisted, c) {return pl, .Shift}
			if !car && last_a[c] > x.pos && (c < W2_VI || pl.ind & (1 << u16(c - W2_VI)) == 0) {return pl, .Class}
			if car && c_has(a_w, c) && c < W2_VI {
				if c == W2_Q {pl.shift_q = true} else {pl.shift[c / 4] |= u8(8 >> u32(c & 3))}
			}
		}
	}
	// A shifted comp: pass B reads it only carried; region lowers not at all.
	is_shifted :: proc(pl: ^Wide2_Plan, c: int) -> bool {
		if c == W2_Q {return pl.shift_q}
		return c < W2_Q && pl.shift[c / 4] & (8 >> u32(c & 3)) != 0
	}
	for x, xi in lap {
		if cls[xi] != .B {continue}
		for c in 0 ..< W2_COMPS {if c_has(x.reads, c) && is_shifted(&pl, c) && !carried(x, c, lap_w, &first_w) {return pl, .Shift}}
	}
	for c in 0 ..< W2_VI {if c_has(region_r, c) && is_shifted(&pl, c) {return pl, .Shift}}

	// VIs in pass B: an induction only as a load or store base, its offset
	// moved from the lap's end value to its value there.
	for x, xi in lap[:n_common] {
		if x.upper || cls[xi] != .B {continue}
		j := x.k - head
		for r in 1 ..< 16 {
			if pl.ind & (1 << u16(r)) == 0 {continue}
			if c_has(x.writes, W2_VI + r) {return pl, .Count}
			if !c_has(x.reads, W2_VI + r) {continue}
			lw := pairs[x.k].lw
			based := x.mem.kind != .None && int(x.mem.base) == r && (lw >> 25 <= 0x05)
			if !based || x.mem.at.reg != i8(r) || (lw >> 25 == 0x05 && (lw >> 16) & 15 == u32(r)) {return pl, .Count}
			pl.adj[j] = i32(x.mem.at.c) - i32(pl.delta[r])
			if x.mem.off + pl.adj[j] < -1024 || x.mem.off + pl.adj[j] > 1023 {return pl, .Range}
		}
	}
	for x, xi in lap[:n_common] {pl.cls[x.k - head][0 if x.upper else 1] = .None if x.nop else cls[xi]}

	// The back branches compare inductions, unwritten VIs or vi0, so the
	// entry knows lane 0's outcome.
	for path in pl.paths {
		r, _ := wide2_vi_use(pairs[path.back].lw)
		for i in 1 ..< 16 {
			if r & (1 << u16(i)) == 0 {continue}
			if pl.ind & (1 << u16(i)) == 0 && (common_vi.written & (1 << u16(i)) != 0 || c_has(region_w, W2_VI + i)) {return pl, .Count}
		}
	}

	// Q and clip on each path: one Q op, in the common part's pass A; no
	// stall; Q lands once, after it, and before any read of it after it;
	// clip read three pairs or more after head.
	for x, xi in lap[:n_common] {
		if !x.q_issue {continue}
		if pl.div >= 0 || cls[xi] != .A {return pl, .Waits}
		pl.div = x.k - head
	}
	for path in pl.paths {
		w := WAITS_NONE
		div_seen := false
		due := 0
		for j in 0 ..< pl.common + path.n {
			k := head + j if j < pl.common else int(path.pcs[j - pl.common])
			p := pairs[k]
			mid, stalls := stall_waits(p, w)
			if stalls != 1 {return pl, .Waits}
			if q_due(p, w) {
				if !div_seen || mid.q >> (Q_FLAGS + 1) != 0 {return pl, .Waits}
				due += 1
			}
			if div_seen && upper_reads_q(p.uw) && mid.q != 1 {return pl, .Waits}
			if q_issue(p) != 0 {div_seen = true}
			w = waits_after(p, w)
			if j < 3 {
				lw := p.lw >> 25
				if lw == 0x10 || lw == 0x12 || lw == 0x13 || lw == 0x1c {return pl, .Clip}
			}
		}
		if div_seen && (due != 1 || w.q != 1) {return pl, .Waits}
	}

	// MAC and status writers by pass.
	for x, xi in lap {
		if !x.flags {continue}
		pl.flags_a ||= cls[xi] == .A
		pl.flags_b ||= cls[xi] == .B
		pl.flags_last_b = cls[xi] == .B
	}

	// Memory: the common part's accesses of both lanes, and the hoist,
	// against each other; the region's of lane 0 against the common part's
	// of lane 1. Lane 1's base is lane 0's plus delta for an induction, the
	// same for a VI no lap writes, else unknown.
	written := common_vi.written
	for r in 1 ..< 16 {if c_has(region_w, W2_VI + r) {written |= 1 << u16(r)}}
	lane_reg :: proc(pl: ^Wide2_Plan, reg: i8, lane: int, written: u16) -> (i8, i32) {
		if lane == 0 || reg == WIDE_CONST || reg < 0 {return reg, 0}
		if pl.ind & (1 << u16(reg)) != 0 {return reg, i32(pl.delta[reg])}
		if written & (1 << u16(reg)) == 0 {return reg, 0}
		return WIDE_UNKNOWN, 0
	}
	for x, xi in lap[:n_common] {
		if x.upper || x.mem.kind == .None {continue}
		j := u32(x.k - head)
		for lane in 0 ..< 2 {
			if len(accs) + 2 > W2_ACCS {return pl, .Stores}
			reg, d := lane_reg(&pl, x.mem.at.reg, lane, written)
			c := i32(x.mem.at.c) + x.mem.off + d
			pass := u32(1) if cls[xi] == .A else 2
			append(&accs, Wide2_Acc{reg, c, x.mem.kind != .Load, u32(lane) << 16 | j, pass << 24 | j << 8 | u32(lane)})
			if x.k == pl.hoist && lane == 0 {append(&accs, Wide2_Acc{reg, c, false, j, 0})}
		}
	}
	for x, xi in accs {for y in accs[xi + 1:] {wide2_apart(&pl, x, y) or_return}}
	for y in region_accs {
		y := y
		y.serial, y.batch = 0, 3 << 24
		for x in accs {
			if x.serial >> 16 != 1 {continue}
			wide2_apart(&pl, x, y) or_return
		}
	}

	// The fields the lap writes, in VU_WIDE.
	for c in 0 ..< W2_Q {if c_has(lap_w, c) || c_has(region_w, c) {pl.remap |= u64(1) << u64(c / 4)}}
	if c_has(lap_w, W2_Q) {pl.remap |= u64(1) << W_QFIELD}
	return pl, .None
}
