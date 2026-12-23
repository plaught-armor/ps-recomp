#!/usr/bin/env python3
"""Proves that recomp/native/wasm_ps2.odin's ps2_add and ps2_mul give the
bits of ps2/vu's ps2_add and ps2_mul, clamped, for every pair of operands, with
the z3 solver (pip install z3-solver). The host's add and multiply are IEEE
754 ones to nearest, written out here on integers.

Operands are normal or zero (clamped). In ps2_mul the 48-bit product P of
the mantissas is a free variable held only by what 2^23 <= mb < 2^24 gives,
ma 2^23 <= P <= ma (2^24 - 1), which covers every product and keeps the
problem linear.
"""
import sys, time
from z3 import *

B = lambda v, n=64: BitVecVal(v, n)
X = lambda v, n=64: ZeroExt(n - v.size(), v)
INF, FMAX = 0x7F800000, 0x7F7FFFFF
bad = 0


def prove(name, assume, claim):
	global bad
	s = Solver()
	s.set("timeout", 1200000)
	s.add(assume, Not(claim))
	t = time.time()
	r = s.check()
	print(f"{name}: {'proved' if r == unsat else r} ({time.time() - t:.1f} s)", flush=True)
	if r != unsat:
		bad += 1
		if r == sat: print(s.model())


def rne(n, k):
	"""n / 2^k to nearest, ties to even (64 bits, k 0 to 63)."""
	q, half = LShR(n, k), If(k == 0, B(0), B(1) << (k - 1))
	rest = n & ((B(1) << k) - 1)
	return q + If(And(k != 0, Or(UGT(rest, half), And(rest == half, q & 1 == 1))), B(1), B(0))


def pack(n, k, e, zero_mag=B(0)):
	"""The f32 magnitude bits nearest n / 2^k in units of field e's last place,
	where n / 2^k has 24 bits: e signed, denormal below 1, infinite from 255."""
	low = If(e < 1, 1 - e, B(0))
	k2 = If(k + low > 63, B(63), k + low)
	q = rne(n, k2)
	bits = If(e < 1, q, ((e - 1) << 23) + q) # the hidden bit, and a carry, add to the field
	return If(bits > INF, B(INF), bits)


def mul():
	fa, P, E = BitVec("fa", 64), BitVec("P", 64), BitVec("E", 64)
	ma = fa | 0x800000
	assume = And(ULE(fa, 0x7FFFFF), UGE(P, ma << 23), ULE(P, (ma << 24) - ma), E >= 2, E <= 508)
	s = If(UGE(P, 1 << 47), B(24), B(23))
	e = E - 150 + s # the field of P's 24-bit truncation
	inf = lambda big: If(e < 1, B(0), If(e > 254, B(big), (e << 23) + (LShR(P, s) & 0x7FFFFF)))
	r = Extract(31, 0, pack(P, s, e))
	f, p = Extract(31, 0, fa), Extract(31, 0, P)
	R = r << 23
	R = R + (R & If(f > (r & 0x7FFFFF), B(-1, 32), B(0, 32)))
	m = r + ((p - R) >> 31)
	flush = If(m > 0x7FFFFF, m, B(0, 32))
	least = If(flush < FMAX, flush, B(FMAX, 32))
	prove("mul", assume, least == Extract(31, 0, inf(FMAX)))
	prove("mul, a product for an add, r finite", And(assume, r != INF), flush == Extract(31, 0, inf(INF)))
	# A zero operand: r is 0 and the correction 0 or -1.
	c = BitVec("c", 32)
	m0 = B(0, 32) + (c >> 31)
	prove("mul by zero", BoolVal(True), If(m0 > 0x7FFFFF, m0, B(0, 32)) == 0)
	# The far routine: the f64 of P 2^(E - 300), without its sign.
	top = If(UGE(P, 1 << 47), B(47), B(46))
	d = ((E - 300 + top + 1023) << 52) + ((P << (52 - top)) & ((1 << 52) - 1))
	q = Extract(63, 32, d << 3) - B((896 << 23) & 0xFFFFFFFF, 32)
	h = Extract(63, 32, d)
	q = q & If(h > 0x380FFFFF, B(-1, 32), B(0, 32))
	prove("the far routine", assume, If(ULT(q, INF), q, B(INF, 32)) == Extract(31, 0, inf(INF)))


def bits_of(n, e):
	"""The f32 magnitude bits of n (1 to 2^25) units of field e's last place,
	exact, for a result that is normal or a denormal's exact value; 0 for 0."""
	r = B(0)
	for t in range(26):
		f = e + t - 23
		v = ((f - 1) << 23) + (n << (23 - t) if t <= 23 else LShR(n, t - 23))
		den = n << If(e >= 1, e - 1, B(0))
		r = If(LShR(n, t) == 1, If(f < 1, den, v), r)
	return r


def add(diff, same):
	"""One case: the fields diff apart (24: or more), of the same sign or not."""
	# big: field eb (1 to 254, or 0 for a zero), mantissa M; small likewise.
	fb, fs, eb, es = [BitVec(n, 64) for n in ("fb", "fs", "eb", "es")]
	M, m = If(eb == 0, B(0), fb | 0x800000), If(es == 0, B(0), fs | 0x800000)
	d = B(diff) if diff < 24 else eb - es
	assume = And(ULE(fb, 0x7FFFFF), ULE(fs, 0x7FFFFF), ULE(eb, 254), ULE(es, eb), Implies(eb == 0, fb == 0), Implies(es == 0, fs == 0),
		eb - es == diff if diff < 24 else eb - es >= 24)
	c = LShR(m, diff) if diff < 24 else B(0) # small cut, in big's last place
	n = M + c if same else If(UGE(M, c), M - c, c - M)
	flip = BoolVal(False) if same else ULT(M, c) # the sum has small's sign
	# spec: n toward zero to 24 bits, clamped
	k = If(UGE(n, 1 << 24), B(1), B(0))
	cut = bits_of(LShR(n, k) << k, eb)
	want = If(cut > FMAX, B(FMAX), If(cut <= 0x7FFFFF, B(0), cut))
	# r to nearest
	rn = rne(n, k) << k
	rb = bits_of(rn, eb)
	rb = If(rb > INF, B(INF), rb)
	over = rb == INF
	# t = r - big, exact: in magnitude tn, with small's sign (of the same
	# signs rn >= M; of opposite ones r - big is -c)
	tn = rn - M if same else If(flip, rn + M, M - rn)
	# the mask makes small's bits the cut's, by the kernel's own bytes
	low = Extract(7, 0, d)
	byte = lambda j: If(ULT(low - 8 * j, 8), B(1, 8) << (low - 8 * j), B(0, 8))
	mask = -Concat(B(0, 8), byte(2), byte(1), byte(0))
	small = Concat(B(0, 1), Extract(7, 0, es), Extract(22, 0, fs))
	for ss in (0, 0x80000000): # small's sign
		cutb = (small | ss) & mask
		t = Extract(31, 0, If(over, B(INF), bits_of(tn, eb))) | If(Or(tn == 0), B(0, 32), B(ss, 32))
		step = If(t - cutb > 0, B(-1, 32), B(0, 32))
		sign = B(ss, 32) if same else If(flip, B(ss, 32), B(ss ^ 0x80000000, 32))
		if not same: sign = If(n == 0, B(0, 32), sign) # x - x is +0
		r = (Extract(31, 0, rb) | sign) + step
		got = r & (If(r & 0x7FFFFFFF > 0x7FFFFF, B(-1, 32), B(0, 32)) | 0x80000000)
		prove(f"add, fields {diff}{'' if diff < 24 else ' or more'} apart, {'the same sign' if same else 'opposite signs'}, small's {ss >> 31}", assume, got == Extract(31, 0, want) | sign)


if sys.argv[1:] != ["add"]: mul()
for diff in range(25):
	for same in (True, False): add(diff, same)
sys.exit(1 if bad else 0)
