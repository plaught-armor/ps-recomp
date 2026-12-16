// The spin skip's counted loops (ps2/spin.odin): a poll whose passes differ
// only in GPRs that step by the same amount each pass, as a timeout counter
// (jak's sceGsSyncPath, 0x10fff0)
//
//     loop: sltu  v0, a0, v0     # past the limit?
//           bnez  v0, timeout
//           addiu a1, a1, 1      # delay slot
//           lw    v0, CHCR       # the poll
//           andi  v0, v0, 0x100
//           bnez  v0, loop
//           move  v0, a1         # delay slot
//
// The probe saw one pass, from its arming to the same branch with no other
// branch passed, leave each GPR r at its start plus delta[r] and all else
// as it was. As for a pass that changes nothing, no store changed memory
// and nothing else is in cpu.spin_dirty: what the loop reads stays the same
// until an event (mem.spin_peek). The next pass is then decoded from RAM,
// from the branch's target through its delay slot, each GPR's value a
// function of the pass number j: b + j*s (s 0 for one that does not
// change), or a comparison's result (b, 0 or 1, at pass 0, and the first
// pass it changes at). Each value is known at pass 0, loads read at once,
// so each branch's way is known at pass 0, and the first pass it goes the
// other way: never for one on values that do not change, and from the
// counter's own compare for the timeout. The probe skips the passes before
// the first of those (and before next_event, as for any skip), moving each
// counting GPR on by those passes; the pass that leaves runs as it would
// have, so the counter ends where the serial run leaves it, on both exits.
//
// The pass must go straight through: each branch out of the loop not taken
// at pass 0, the one back to its start taken, no branch inside the pass,
// and no instruction but the few decoded here (adds and moves, logic and
// shifts on values that do not change, set-on-less-than, loads from
// addresses that do not change, and the branches; no store). A step goes
// only through adds and moves; any other use of a counting value refuses.
// The values the decoded pass leaves must match the pass seen (each GPR its
// start plus delta), a check of the decoding against the run.
package ps2

import "base:runtime"
import cpu "cpu"
import mem "mem"
import r5900 "r5900"

@(private = "file")
Val :: struct {
	cmp:  bool, // a comparison's result: b at pass 0, changing at pass flip
	b:    u64, // the value at pass 0
	s:    i64, // b + j*s at pass j (not cmp)
	flip: u64,
}

@(private = "file")
NEVER :: max(u64)

// The steps a pass may take: past this a step is refused, so every product
// j*s below stays far inside i128.
@(private = "file")
STEP_MAX :: i64(1) << 40

// The bytes of cpu.Cpu after the GPRs the probe compares: hi through cop0.
@(private = "file")
TAIL_BYTES :: int(offset_of(cpu.Cpu, r)) + cpu.STATE_BYTES - int(offset_of(cpu.Cpu, hi))

// The first j >= 0 at which x0 + j*s >= t.
@(private = "file")
first_ge :: proc(x0, s, t: i128) -> u64 {
	if x0 >= t {return 0}
	if s <= 0 {return NEVER}
	j := (t - x0 + s - 1) / s
	return j >= i128(NEVER) ? NEVER : u64(j)
}

// The first j >= 0 at which x0 + j*s < t.
@(private = "file")
first_lt :: proc(x0, s, t: i128) -> u64 {
	if x0 < t {return 0}
	if s >= 0 {return NEVER}
	j := (x0 - t) / -s + 1
	return j >= i128(NEVER) ? NEVER : u64(j)
}

// The first pass at which x0 + j*s leaves [lo, hi].
@(private = "file")
first_out :: proc(x0, s, lo, hi: i128) -> u64 {
	return min(first_ge(x0, s, hi + 1), first_lt(x0, s, lo))
}

// v's value at pass 0 as a number, signed or not, and the first pass at
// which its 64 bits wrap in that view.
@(private = "file")
view :: proc(v: Val, signed: bool) -> (x0: i128, wrap: u64) {
	if signed {
		x0 = i128(i64(v.b))
		return x0, first_out(x0, i128(v.s), i128(min(i64)), i128(max(i64)))
	}
	x0 = i128(v.b)
	return x0, first_out(x0, i128(v.s), 0, i128(max(u64)))
}

// a < c, signed or not: its value at pass 0 and the first pass it changes
// at (or either side wraps).
@(private = "file")
less :: proc(a, c: Val, signed: bool) -> Val {
	xa, wa := view(a, signed)
	xc, wc := view(c, signed)
	d0, ds := xa - xc, i128(a.s) - i128(c.s)
	r := Val{cmp = true, b = d0 < 0 ? 1 : 0}
	r.flip = d0 < 0 ? first_ge(d0, ds, 0) : first_lt(d0, ds, 0)
	r.flip = min(r.flip, wa, wc)
	if r.flip == NEVER {return {b = r.b}}
	return r
}

// a == c: its value at pass 0, and a pass at or before the first one it
// changes at.
@(private = "file")
equal :: proc(a, c: Val) -> (eq: bool, flip: u64) {
	xa, wa := view(a, true)
	xc, wc := view(c, true)
	d0, ds := xa - xc, i128(a.s) - i128(c.s)
	switch {
	case ds == 0:
		flip = NEVER
	case d0 == 0:
		flip = 1
	case d0 < 0:
		flip = first_ge(d0, ds, 0)
	case:
		flip = first_lt(d0, ds, 1)
	}
	return d0 == 0, min(flip, wa, wc)
}

// A 32-bit add's result, b the low word at pass 0: sign-extended, b + j*s
// while that stays in 32 bits; cap takes the pass it leaves them at.
@(private = "file")
add32 :: proc(b: u32, s: i64, cap: ^u64) -> Val {
	x0 := i128(i32(b))
	cap^ = min(cap^, first_out(x0, i128(s), i128(min(i32)), i128(max(i32))))
	return {b = u64(i64(i32(b))), s = s}
}

@(private = "file")
sx32 :: #force_inline proc(v: u32) -> u64 {return u64(i64(i32(v)))}

// The passes, at most n, the counted loop whose backward branch is at site
// may skip, with armed the state when the probe armed, one pass before
// cpu.state: 0 when it is not one, or its next pass leaves. With some, it
// moves each counting GPR on by them.
spin_affine :: proc(site: u32, armed: ^cpu.Cpu, n: u64) -> u64 {
	if site >= mem.RAM_SIZE - 8 || site & 3 != 0 {return 0}
	// All but the GPRs' low 64 bits as it was.
	if !runtime.memory_equal(&cpu.state.hi, &armed.hi, TAIL_BYTES) {return 0}
	start := &cpu.state.r
	delta: [32]i64
	for r in 1 ..< 32 {
		g, h := cpu.reg(start, r), cpu.reg(&armed.r, r)
		if g.d[1] != h.d[1] {return 0}
		delta[r] = i64(g.d[0] - h.d[0])
		if delta[r] < -STEP_MAX || delta[r] > STEP_MAX {return 0}
	}
	back := r5900.decode(site, mem.rd32(site))
	if back.kind != .Branch || back.likely || back.link || back.target > site || site - back.target >= SPIN_SPAN * 4 {return 0}
	v: [32]Val
	for r in 1 ..< 32 {v[r] = {b = cpu.reg(start, r).d[0], s = delta[r]}}
	cap := n
	for pc := back.target; pc <= site + 4; pc += 4 {
		i := r5900.decode(pc, mem.rd32(pc))
		if pc == site + 4 && i.kind != .Alu {return 0}
		if !affine_step(&v, i, pc == site, back.target, site, &cap) || cap == 0 {return 0}
	}
	// What the pass leaves must be where the next one starts.
	for r in 1 ..< 32 {
		g := cpu.reg(start, r)
		if v[r].cmp || v[r].s != delta[r] || v[r].b != g.d[0] + u64(delta[r]) {return 0}
	}
	for r in 1 ..< 32 {
		g := cpu.reg(start, r)
		g.d[0] += cap * u64(delta[r])
	}
	return cap
}

// One instruction of the pass on v; false when the pass is no counted loop.
@(private = "file")
affine_step :: proc(v: ^[32]Val, i: r5900.Insn, at_site: bool, head, site: u32, cap: ^u64) -> bool {
	rs, rt := v[i.rs], v[i.rt]
	if i.rs == 0 {rs = {}}
	if i.rt == 0 {rt = {}}
	imm := i64(r5900.sx16(i.imm))
	// A value that is the same each pass.
	still :: proc(x: Val) -> bool {return !x.cmp && x.s == 0}
	set :: proc(v: ^[32]Val, r: u8, x: Val) {if r != 0 {v[r] = x}}

	if i.kind == .Branch {
		if i.likely || i.link {return false}
		inside := i.target >= head && i.target <= site + 4
		if inside != at_site || (at_site && i.target != head) {return false}
		taken: bool
		flip := NEVER
		#partial switch i.op {
		case .BEQ, .BNE:
			switch {
			case !rs.cmp && !rt.cmp:
				eq: bool
				eq, flip = equal(rs, rt)
				taken = eq == (i.op == .BEQ)
			case rs.cmp != rt.cmp:
				// A comparison's result against a value that does not change.
				x, y := rs.cmp ? rs : rt, rs.cmp ? rt : rs
				if !still(y) {return false}
				taken = (x.b == y.b) == (i.op == .BEQ)
				flip = x.flip
			case:
				return false
			}
		case .BLEZ, .BGTZ, .BLTZ, .BGEZ:
			if rs.cmp {return false}
			// rs < 0, or rs < 1 for rs <= 0.
			p := less(rs, {b = i.op == .BLTZ || i.op == .BGEZ ? 0 : 1}, true)
			taken = (p.b == 1) == (i.op == .BLTZ || i.op == .BLEZ)
			if p.cmp {flip = p.flip}
		case:
			return false
		}
		// Each pass skipped goes the way pass 0 goes: taken at the site,
		// not taken anywhere else.
		if taken != at_site {cap^ = 0}
		cap^ = min(cap^, flip)
		return true
	}
	if i.kind != .Alu {return false}
	#partial switch i.op {
	case .ADDIU:
		if rs.cmp {return false}
		set(v, i.rt, add32(u32(rs.b) + u32(imm), rs.s, cap))
	case .DADDIU:
		if rs.cmp {return false}
		set(v, i.rt, {b = rs.b + u64(imm), s = rs.s})
	case .ADDU, .SUBU, .DADDU, .DSUBU:
		if rs.cmp || rt.cmp {
			// A move (an add of $0) of a comparison's result.
			if i.op == .SUBU || i.op == .DSUBU || (i.rs != 0 && i.rt != 0) {return false}
			set(v, i.rd, i.rs == 0 ? rt : rs)
			break
		}
		neg := i.op == .SUBU || i.op == .DSUBU
		b := neg ? rs.b - rt.b : rs.b + rt.b
		s := neg ? rs.s - rt.s : rs.s + rt.s
		if s < -STEP_MAX || s > STEP_MAX {return false}
		if i.op == .DADDU || i.op == .DSUBU {
			set(v, i.rd, {b = b, s = s})
		} else {
			set(v, i.rd, add32(u32(b), s, cap))
		}
	case .OR, .AND, .XOR, .NOR:
		// A move (an or with $0) keeps a step; logic on one does not.
		if i.op == .OR && (i.rs == 0 || i.rt == 0) {
			set(v, i.rd, i.rs == 0 ? rt : rs)
			break
		}
		if !still(rs) || !still(rt) {return false}
		f: u64
		#partial switch i.op {
		case .OR:  f = rs.b | rt.b
		case .AND: f = rs.b & rt.b
		case .XOR: f = rs.b ~ rt.b
		case .NOR: f = ~(rs.b | rt.b)
		}
		set(v, i.rd, {b = f})
	case .ORI, .ANDI, .XORI:
		if !still(rs) {return false}
		z := u64(i.imm)
		set(v, i.rt, {b = i.op == .ORI ? rs.b | z : i.op == .ANDI ? rs.b & z : rs.b ~ z})
	case .LUI:
		set(v, i.rt, {b = sx32(u32(i.imm) << 16)})
	case .SLL, .SRL, .SRA, .DSLL, .DSRL, .DSRA, .DSLL32, .DSRL32, .DSRA32:
		if !still(rt) {return false}
		x, sa := rt.b, u64(i.sa)
		f: u64
		#partial switch i.op {
		case .SLL:    f = sx32(u32(x) << sa)
		case .SRL:    f = sx32(u32(x) >> sa)
		case .SRA:    f = sx32(u32(i32(u32(x)) >> sa))
		case .DSLL:   f = x << sa
		case .DSRL:   f = x >> sa
		case .DSRA:   f = u64(i64(x) >> sa)
		case .DSLL32: f = x << (sa + 32)
		case .DSRL32: f = x >> (sa + 32)
		case .DSRA32: f = u64(i64(x) >> (sa + 32))
		}
		set(v, i.rd, {b = f})
	case .SLT, .SLTU, .SLTI, .SLTIU:
		c := rt
		dst := i.rd
		if i.op == .SLTI || i.op == .SLTIU {c, dst = {b = u64(imm)}, i.rt}
		if rs.cmp || c.cmp {return false}
		set(v, dst, less(rs, c, i.op == .SLT || i.op == .SLTI))
	case .LB, .LBU, .LH, .LHU, .LW, .LWU, .LD:
		if !still(rs) {return false}
		size: int
		#partial switch i.op {
		case .LB, .LBU: size = 1
		case .LH, .LHU: size = 2
		case .LW, .LWU: size = 4
		case .LD:       size = 8
		}
		x, ok := mem.spin_peek(u32(rs.b + u64(imm)), size)
		if !ok {return false}
		#partial switch i.op {
		case .LB: x = u64(i64(i8(x)))
		case .LH: x = u64(i64(i16(x)))
		case .LW: x = sx32(u32(x))
		}
		set(v, i.rt, {b = x})
	case:
		return false
	}
	return true
}
