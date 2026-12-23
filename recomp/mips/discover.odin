// Function discovery for code without symbols.
//
// A module (an executable's text, an overlay) is split into functions at
// entries: `jal` targets, the first instruction after each `jr $ra` and its
// delay slot, listed entries, and referenced code addresses that begin with
// a stack-frame prologue. Each function's reachable code is walked from its
// entry and its labels; branches out of it become tail calls.
package mips

import "core:crypto/legacy/sha1"
import "core:fmt"
import "core:slice"
import "ps:core/coldsort"
import "core:strings"

// Where the two consoles' recompilers had grown different rules, the one a
// module uses.
Rules :: struct {
	decode:        Decode,
	// Words allowed before a referenced address's prologue for it to begin a
	// function.
	lead:          Lead,
	// A jump or call ends the run lui values are followed through, after its
	// delay slot.
	lui_reset:     bool,
	// Secondary functions also label the entries dropped as mid-function.
	label_dropped: bool,
	// A guessed entry (module_entries) that a conditional branch joins to the
	// code before it is mid-function (joined), and a called function whose
	// labels lead into data is walked without them (rewalk).
	join:          bool,
	// A `b` ends a walk as a `j` does (rewalk's).
	b_ends:        bool,
	// Where code can run, [lo, hi): a guessed function (module_entries) that
	// jumps or calls outside it is data. Zero: anywhere.
	ram:           [2]u32,
}

Lead :: enum u8 {
	// lui and loads based on those lui registers (a global loaded and tested
	// first).
	Global_Loads,
	// Any lui, lw, ld, addiu or daddu.
	Loose,
}

Set :: map[u32]struct{}

Func :: struct {
	entry:    u32,
	start:    u32, // range start
	end:      u32, // exclusive range end
	insns:    map[u32]Insn, // reachable
	labels:   Set,
	delay:    Set, // delay-slot pcs
	exits:    Set, // branch/jump targets outside [start, end)
	computed: bool, // a walked jr through a register other than $ra
	back:     Set, // call targets that may return to this function's own caller (r3000 returns_elsewhere)
	warnings: [dynamic]string,
}

func_make :: proc(entry, end: u32, start: Maybe(u32) = nil) -> ^Func {
	f := new(Func)
	f.entry, f.end = entry, end
	f.start = start.? or_else entry
	f.labels[entry] = {}
	return f
}

func_free :: proc(f: ^Func) {
	delete(f.insns)
	delete(f.labels)
	delete(f.delay)
	delete(f.exits)
	delete(f.back)
	delete(f.warnings)
	free(f)
}

inside :: #force_inline proc(f: ^Func, a: u32) -> bool {
	return f.start <= a && a < f.end
}

sorted_keys :: proc(s: Set) -> []u32 {
	out := make([]u32, len(s))
	n := 0
	for k in s {
		out[n] = k
		n += 1
	}
	coldsort.sort(out)
	return out
}

sorted_pcs :: proc(f: ^Func) -> []u32 {
	out := make([]u32, len(f.insns))
	n := 0
	for pc in f.insns {
		out[n] = pc
		n += 1
	}
	coldsort.sort(out)
	return out
}

// The part of a sorted address list inside [lo, hi).
@(private = "file")
sorted_range :: proc(s: []u32, lo, hi: u32) -> []u32 {
	a, _ := slice.binary_search(s, lo)
	b, _ := slice.binary_search(s, hi)
	for a > 0 && s[a - 1] >= lo {
		a -= 1
	}
	for b > 0 && s[b - 1] >= hi {
		b -= 1
	}
	return s[a:max(a, b)]
}

// Walk reachable code of f inside [start, end). A computed `jr` (not `$ra`)
// with no code pointers into the function can land on any instruction, as
// in a Duff's device, so then every word in the range is walked and
// labelled. extra_labels is sorted.
//
// A secondary function (start before entry: a tail-call target or a
// dropped entry inside another function) shares its container's range.
// Seeded with every extra label of that range, it would walk the whole
// container and become a copy of it. So a probe walk from the entry alone
// runs first, and only the extra labels it reached are kept; when the probe
// meets a computed `jr`, every extra label stays, so jump-table cases are
// still walked. The kept labels then go through the same seed-and-walk as
// before: the work list pops last-in first, so an extra label that is also
// a delay slot is walked as code, on to the word after it, before the
// branch that owns the slot reaches it.
discover :: proc(r: Rules, img: Image, f: ^Func, extra_labels: []u32) {
	all := sorted_range(extra_labels, f.start, f.end)
	extra := all
	kept: [dynamic]u32
	defer delete(kept)
	if f.start != f.entry && len(all) > 0 {
		probe := func_make(f.entry, f.end, f.start)
		probe_work: [dynamic]u32
		append(&probe_work, f.entry)
		probe_seen: Set
		walk(r, img, probe, &probe_work, &probe_seen)
		if !probe.computed {
			for a in all {
				if a in probe_seen || a in probe.delay {
					append(&kept, a)
				}
			}
			extra = kept[:]
		}
		func_free(probe)
		delete(probe_work)
		delete(probe_seen)
	}
	work: [dynamic]u32
	append(&work, f.entry)
	append(&work, ..extra)
	for a in extra {
		f.labels[a] = {}
	}
	seen: Set
	defer delete(seen)
	walk(r, img, f, &work, &seen)
	if f.computed && len(all) == 0 {
		clear(&work)
		for a := f.start; a < f.end; a += 4 {
			if a not_in seen && a not_in f.delay {
				append(&work, a)
			}
		}
		walk(r, img, f, &work, &seen)
		for a in f.insns {
			if a not_in f.delay {
				f.labels[a] = {}
			}
		}
	}
	delete(work)
	// A delay slot that is also a label needs its successor labelled too.
	// Ascending, so a chain of delay slots (data decoded as branches) is
	// labelled the same way on every run.
	for d in sorted_keys(f.delay) {
		if d in f.labels {
			f.labels[d + 4] = {}
		}
	}
}

// Decode reachable instructions from the pcs in work.
@(private = "file")
walk :: proc(r: Rules, img: Image, f: ^Func, work: ^[dynamic]u32, seen: ^Set) {
	for len(work) > 0 {
		pc := pop(work)
		step: for {
			if !inside(f, pc) || pc in seen^ {
				break
			}
			w, ok := word(img, pc)
			if !ok {
				break
			}
			seen[pc] = {}
			i := r.decode(pc, w)
			f.insns[pc] = i
			if i.kind == .Bad {
				break
			}
			if has_delay(i) {
				// The slot stays out of seen, as in reached_code: a branch to
				// it still walks on from there.
				d := pc + 4
				if inside(f, d) && d not_in f.insns {
					if dw, d_ok := word(img, d); d_ok {
						f.insns[d] = r.decode(d, dw)
					}
				}
				f.delay[d] = {}
				#partial switch i.kind {
				case .Branch, .Jump:
					if inside(f, i.target) {
						f.labels[i.target] = {}
						append(work, i.target)
					} else {
						f.exits[i.target] = {}
					}
					if i.kind == .Jump || r.b_ends && w >> 16 == 0x1000 {
						break step
					}
					pc += 8
					continue step
				case .Call, .Jalr:
					pc += 8
					continue step
				case .Jr:
					f.computed ||= i.rs != 31
				}
				break step
			}
			if i.halt {
				break
			}
			pc += 4
		}
		if pc == f.end {
			f.exits[pc] = {} // falls through into the next function
		}
	}
}

// ---------------------------------------------------------------- entries

// Aligned data words in img that point into [lo, hi): from every section
// that is not code, or from the whole image when it has no sections. With
// pairs, each two such words in a row also go there, for table_labels.
data_pointers :: proc(img: Image, lo, hi: u32, out: ^Set, pairs: ^[dynamic][2]u32 = nil) {
	scan :: proc(data: []u8, lo, hi: u32, out: ^Set, pairs: ^[dynamic][2]u32) {
		prev: Maybe(u32)
		for o := 0; o + 4 <= len(data); o += 4 {
			v := u32le(data, o)
			if !(lo <= v && v < hi && v & 3 == 0) {
				prev = nil
				continue
			}
			out[v] = {}
			if p, ok := prev.?; ok && pairs != nil {append(pairs, [2]u32{p, v})}
			prev = v
		}
	}
	if img.sections == nil {
		scan(img.data, lo, hi, out, pairs)
		return
	}
	for s in img.sections {
		if s.data != nil && in_view(img, s) && s.flags & SHF_EXEC == 0 {
			scan(s.data, lo, hi, out, pairs)
		}
	}
}

// Aligned words in the writable executable sections of img, which hold
// code and data together, that point into [lo, hi). data_pointers skips
// these sections: code words can look like addresses too, so the caller
// keeps only those that pass a stricter test. With runs, each three or more
// such words in a row (a table of methods, or a jump table) also go there,
// for vtable_entries.
mixed_words :: proc(img: Image, lo, hi: u32, out: ^Set, runs: ^[dynamic]Run = nil) {
	for s in img.sections {
		if s.data == nil || !in_view(img, s) || s.flags & SHF_EXEC == 0 || s.flags & SHF_WRITE == 0 {
			continue
		}
		run: [dynamic]u32
		defer delete(run)
		for o := 0; o <= len(s.data); o += 4 {
			v: u32 = 1 // past the end: not a pointer, so the last run ends
			if o + 4 <= len(s.data) {v = u32le(s.data, o)}
			if lo <= v && v < hi && v & 3 == 0 {
				out[v] = {}
				append(&run, v)
				continue
			}
			if runs != nil && len(run) >= 3 {
				append(runs, Run{s.addr + u32(o - 4 * len(run)), slice.clone(run[:])})
			}
			clear(&run)
		}
	}
}

// Whether a lies in a writable executable section of img, which holds code
// and data together (mixed_words).
in_mixed_section :: proc(img: Image, a: u32) -> bool {
	for s in img.sections {
		if s.data != nil && s.flags & SHF_EXEC != 0 && s.flags & SHF_WRITE != 0 && s.addr <= a && a - s.addr < u32(len(s.data)) {
			return true
		}
	}
	return false
}

// The instructions in [lo, hi) that control reaches from the addresses in
// seeds, by falling through, branches, jumps and calls; a `jr` ends a path.
@(private = "file")
reached_code :: proc(r: Rules, img: Image, lo, hi: u32, seeds: Set) -> Set {
	seen, delay: Set
	defer delete(delay)
	work: [dynamic]u32
	defer delete(work)
	for a in seeds {
		append(&work, a)
	}
	for len(work) > 0 {
		pc := pop(&work)
		step: for lo <= pc && pc < hi && (pc not_in seen) {
			w, ok := word(img, pc)
			if !ok {
				break
			}
			seen[pc] = {}
			i := r.decode(pc, w)
			if i.kind == .Bad {
				break
			}
			if has_delay(i) {
				delay[pc + 4] = {}
				#partial switch i.kind {
				case .Branch, .Jump, .Call:
					append(&work, i.target)
					if i.kind == .Jump {
						break step
					}
				case .Jr:
					break step
				}
				pc += 8
				continue
			}
			if i.halt {
				break
			}
			pc += 4
		}
	}
	// Delay slots run too. They stay out of seen during the walk, so a
	// branch to one still walks on from there.
	for a in delay {
		seen[a] = {}
	}
	return seen
}

// Removes from labels the addresses in [lo, hi) that lie in a section
// holding code and data together (in_mixed_section) and that no code
// reaches. There a lui pair as often builds the address of a table or a
// string as of code, and a label on data makes every function around it
// walk that data as code. Code is what control reaches from entries (all
// but the guessed ones: data after a return looks the same) and from the
// jump table labels in tables, which stay. An address that starts a
// function (starts_function) stays a label too: a callback only a pointer
// reaches. So does one that runs straight to a return (walks_to_return): a
// short leaf without a prologue that only a lui pair builds.
drop_data_labels :: proc(r: Rules, img: Image, lo, hi: u32, entries, guessed, tables: Set, labels: ^Set) {
	seeds: Set
	defer delete(seeds)
	for a in entries {
		if a not_in guessed {
			seeds[a] = {}
		}
	}
	for a in tables {
		seeds[a] = {}
	}
	reached := reached_code(r, img, lo, hi, seeds)
	defer delete(reached)
	drop: [dynamic]u32
	defer delete(drop)
	for a in labels {
		if lo <= a && a < hi && a not_in reached && a not_in tables && in_mixed_section(img, a) && !starts_function(img, a) && !walks_to_return(r, img, a, lo, hi) {
			append(&drop, a)
		}
	}
	for a in drop {
		delete_key(labels, a)
	}
}

// The words a leaf may take to its return (walks_to_return). The longest of
// the leaves without a prologue found in the interpreter takes 45, the
// longest rescued on the mixed discs measured 56.
@(private = "file")
LEAF_WORDS :: 64

// The code at a runs to a return within LEAF_WORDS words. Every word
// decodes and has its zero fields clear (zero_fields); a branch stays inside
// those words and is not a coprocessor's; nothing calls, traps or jumps
// through a register other than $ra; and the walk ends at `jr $ra`, or at a
// `j` into [lo, hi) (a tail call), whose delay slot is neither a jump nor a
// trap. It reads only the image.
@(private = "file")
walks_to_return :: proc(r: Rules, img: Image, a, lo, hi: u32) -> bool {
	for k in u32(0) ..< LEAF_WORDS {
		pc := a + 4 * k
		i, ok := strict_insn(r, img, pc)
		if !ok || i.kind == .Sys || i.kind == .Call || i.kind == .Jalr {
			return false
		}
		if !has_delay(i) {
			continue
		}
		d, d_ok := strict_insn(r, img, pc + 4)
		if !d_ok || has_delay(d) || d.kind == .Sys {
			return false
		}
		#partial switch i.kind {
		case .Jr:
			return i.rs == 31
		case .Jump:
			return lo <= i.target && i.target < hi
		case .Branch:
			op := i.w >> 26
			if 16 <= op && op <= 18 || i.target < a || i.target - a >= 4 * LEAF_WORDS {
				return false
			}
		}
	}
	return false
}

// The instruction at pc, and whether it is one: in the image, decoded, and
// with its zero fields clear.
@(private = "file")
strict_insn :: proc(r: Rules, img: Image, pc: u32) -> (Insn, bool) {
	w, ok := word(img, pc)
	if !ok {
		return {}, false
	}
	i := r.decode(pc, w)
	return i, i.kind != .Bad && zero_fields(w)
}

// Words in a row in a writable executable section from at (mixed_words).
Run :: struct {
	at:    u32,
	words: []u32,
}

// The words of runs (mixed_words) that begin a function without a
// prologue, such as a thunk (a `j` on to the method), a short leaf or a jump
// on through a register, added to entries: a table of methods points at
// them. Each follows, past nop padding, a `jr` or a `j` out of the function
// it lies in (by entries), never a `b` or a `j` within that function, which
// end blocks inside one; and its code up to the next entry makes no call,
// does not use $sp, and leaves only for outside that function. Two or more
// words in a row of a run that lie in one function that jumps through a
// register and builds the address of one of those words (`lui` + `addiu`)
// are that function's jump table. The tables of functions next to each
// other can make one run, and methods in a row can lie in one such function
// by entries too: stubs that each jump on through a register, whose table
// is built elsewhere. The words in skip (table_labels) are jump table labels
// already: those stay labels too.
vtable_entries :: proc(r: Rules, img: Image, lo, hi: u32, runs: []Run, skip: Set, entries: ^Set) {
	starts := sorted_keys(entries^)
	defer delete(starts)
	// By index in starts: whether that function jumps through a register.
	computed: map[int]bool
	defer delete(computed)
	add: [dynamic]u32
	defer delete(add)
	for rw in runs {
		run := rw.words
		for s := 0; s < len(run); {
			// The words in a row from s that lie in one function.
			k := bisect_right(starts, run[s])
			e := s + 1
			for e < len(run) && bisect_right(starts, run[e]) == k {e += 1}
			from := k > 0 ? starts[k - 1] : lo
			to := k < len(starts) ? starts[k] : hi
			table := false
			if e - s >= 2 && k > 0 {
				if k not_in computed {
					f := func_make(from, to)
					discover(r, img, f, nil)
					computed[k] = f.computed
					func_free(f)
				}
				if computed[k] {
					built: Set
					address_constants(r, img, from, to, rw.at + 4 * u32(s), rw.at + 4 * u32(e), &built)
					table = len(built) > 0
					delete(built)
				}
			}
			for v in run[s:e] {
				if table || !(lo <= v && v < hi) || v in entries^ || v in skip {continue}
				if exit_before(r, img, v, from, to, lo, hi) && thunk_body(r, img, v, from, to) {append(&add, v)}
			}
			s = e
		}
	}
	for v in add {entries[v] = {}}
}

// e follows, past nop padding, a `jr` (plain_jr) or a `j` out of [from, to)
// into [lo, hi), with its delay slot, which is no jump.
@(private = "file")
exit_before :: proc(r: Rules, img: Image, e, from, to, lo, hi: u32) -> bool {
	p := e - 4
	for _ in 0 ..< 16 {
		if w, ok := word(img, p); !ok || w != 0 {
			break
		}
		p -= 4
	}
	for q in ([2]u32{p - 4, p}) {
		if q > e - 8 {
			continue // e would be this instruction's delay slot
		}
		w, ok := word(img, q)
		if !ok {
			return false
		}
		i := r.decode(q, w)
		if has_delay(i) {
			if d, d_ok := word(img, q + 4); d_ok && has_delay(r.decode(q + 4, d)) {
				return false // a jump in a delay slot: data
			}
			return plain_jr(i) || i.kind == .Jump && !(from <= i.target && i.target < to) && lo <= i.target && i.target < hi
		}
	}
	return false
}

// i is `jr` as a compiler writes it: through a register other than $zero,
// every other field zero. A data word decodes as `jr` with any of them set.
@(private = "file")
plain_jr :: proc(i: Insn) -> bool {
	return i.kind == .Jr && i.w & 0xfc1fffff == 8 && i.rs != 0
}

// The code at e, walked up to the next entry `to`, makes no call, does not
// use $sp, has no jump in a delay slot, and leaves only for outside [from, to): a return or a jump on
// through a register (plain_jr), or a jump or branch out.
@(private = "file")
thunk_body :: proc(r: Rules, img: Image, e, from, to: u32) -> bool {
	// Its reachable code only: discover would walk every word up to `to`
	// after a jump through a register.
	f := func_make(e, to)
	defer func_free(f)
	work: [dynamic]u32
	defer delete(work)
	append(&work, e)
	seen: Set
	defer delete(seen)
	walk(r, img, f, &work, &seen)
	for t in f.exits {
		if from <= t && t <= to {
			return false // into its own function, or on into the next
		}
	}
	for d in f.delay {
		if i, ok := f.insns[d]; ok && has_delay(i) {
			return false // a jump in a delay slot: data
		}
	}
	for _, i in f.insns {
		if i.kind == .Bad || i.kind == .Call || i.kind == .Jalr || i.kind == .Jr && !plain_jr(i) || uses_sp(i) {
			return false
		}
	}
	return len(f.insns) > 0
}

// i names $sp in a register field: rs or rt, or rd in a SPECIAL or MMI
// instruction. The r5900 decoder does not set Insn.sp; a field that is not a
// register (a COP1 format) can only make this say yes.
@(private = "file")
uses_sp :: proc(i: Insn) -> bool {
	if i.kind == .Jump || i.kind == .Call {
		return false
	}
	op := i.w >> 26
	return i.w >> 21 & 31 == 29 || i.w >> 16 & 31 == 29 || (op == 0 || op == 0x1c) && i.w >> 11 & 31 == 29
}

// e follows a `jr $ra`, a `j` or a `b` back to a loop (with its delay slot
// and any nop padding), or five or more nops of padding: where a function
// without a prologue can start. Unlike terminator_before, not after a `b`
// forward (past an else) or a `jr` through a table, which end blocks inside a
// function.
@(private = "file")
after_exit :: proc(r: Rules, img: Image, e: u32) -> bool {
	p := e - 4
	for n in 0 ..< 16 {
		if w, ok := word(img, p); !ok || w != 0 {
			break
		}
		if n == 4 {
			return true // padding, not a delay slot or a load delay
		}
		p -= 4
	}
	for q in ([2]u32{p, p - 4}) {
		if q > e - 8 {
			continue // e would be this instruction's delay slot
		}
		w, ok := word(img, q)
		if !ok {
			return true
		}
		i := r.decode(q, w)
		if i.kind == .Jr && i.rs == 31 || i.kind == .Jump || w >> 16 == 0x1000 && w & 0x8000 != 0 {
			return true
		}
	}
	return false
}

// The data pointers in [lo, hi) that are labels in the functions starting
// at entries: those at an entry or after a return or jump (code that may
// start a function without a prologue), and those in two data words in a row
// that point into the same function (a jump table) or of which one points at
// an entry (a table of methods). A lone data word into the middle of a
// function is data that looks like an address.
table_labels :: proc(r: Rules, img: Image, lo, hi: u32, ptrs: Set, pairs: [][2]u32, entries: Set, out: ^Set) {
	starts := sorted_keys(entries)
	defer delete(starts)
	for v in ptrs {
		if lo <= v && v < hi && (v in entries || after_exit(r, img, v)) {out[v] = {}}
	}
	for p in pairs {
		in_range := lo <= p[0] && p[0] < hi && lo <= p[1] && p[1] < hi
		same := bisect_right(starts, p[0]) == bisect_right(starts, p[1])
		if in_range && (same || p[0] in entries || p[1] in entries) {
			out[p[0]] = {}
			out[p[1]] = {}
		}
	}
}

// Words in a jump table, at most this many, that jump_tables reads.
MAX_CASES :: 1024

// How far back, in instructions, jump_tables looks for the `lw` of a
// jump-table jr and the `addu` before it (in one block), and for the `lui`
// of the table's base (anywhere in the function before: a compiler hoists
// it out of a loop into a saved register).
CASE_WINDOW :: 8
BASE_WINDOW :: 256

// The cases of the jump tables in a section that holds code and data
// together (in_mixed_section), which data_pointers and so table_labels do
// not see: the words in a row from the table's start that point into the
// function (between two entries) that jumps through it. A jump table is
// found by its jump, as a compiler writes it:
//
//     lui   b, hi            (or: lui b, hi; addiu b, b, lo)
//     ...
//     addu  t, x, b          (x: the index, shifted; either order)
//     lw    t, off(t)
//     jr    t
//
// The table starts at hi (+ lo) + off. The `addu` and `lw` are the last
// writes of their registers before the `jr`, in its block; the `lui` (and
// `addiu`) is the last write of b before the `addu`, in the function. The
// cases go to out as labels of that function, so its walk reaches them; a
// case reached only through the table is no label otherwise, and the
// native code's jump to it misses. The function's bounds are entries not
// in guessed: a case after a case's `jr $ra` looks like a function's start
// to return_boundaries (BO3 1ff7e4, the second of 1ff798's five).
jump_tables :: proc(img: Image, lo, hi: u32, entries, guessed: Set, out: ^Set) {
	starts := make([dynamic]u32, 0, len(entries))
	defer delete(starts)
	for e in entries {
		if e not_in guessed {append(&starts, e)}
	}
	coldsort.sort(starts[:])
	for a := lo; a + 4 <= hi; a += 4 {
		w, ok := word(img, a)
		if !ok || w & 0xfc1fffff != 8 || w >> 21 == 0 || w >> 21 == 31 {continue}
		k := bisect_right(starts[:], a)
		from := k > 0 ? starts[k - 1] : lo
		to := k < len(starts) ? starts[k] : hi
		tb, found := table_build(img, from, a, w >> 21)
		table := tb.table
		if !found || table & 3 != 0 || !in_mixed_section(img, table) {continue}
		for n in u32(0) ..< MAX_CASES {
			v, v_ok := word(img, table + 4 * n)
			if !v_ok || !(from <= v && v < to) || v & 3 != 0 {break}
			out[v] = {}
		}
	}
}

// The jump table a `jr` reads its target from, and the instructions that
// build its address: the `lui` of its high half, the `addiu`/`daddiu` of its
// low half (0 when there is none), and the `lw` whose offset adds the rest.
Table_Build :: struct {
	table, lui, addiu, lw: u32,
}

// The table the `jr t` at jr loads its target from, found as jump_tables
// describes, in the function that starts at from.
table_build :: proc(img: Image, from, jr, t: u32) -> (tb: Table_Build, ok: bool) {
	lw_pc, lw, lw_ok := last_write(img, from, jr, t, CASE_WINDOW, true)
	if !lw_ok || lw >> 26 != 0x23 {return}
	b := lw >> 21 & 31
	add_pc, add, add_ok := last_write(img, from, lw_pc, b, CASE_WINDOW, true)
	if !add_ok || add >> 26 != 0 || add & 0x7ff != 0x21 && add & 0x7ff != 0x2d {return}
	for x in ([2]u32{add >> 21 & 31, add >> 16 & 31}) {
		if base, lui, addiu, found := built_base(img, from, add_pc, x); found {
			return {base + u32(sx16(lw)), lui, addiu, lw_pc}, true
		}
	}
	return
}

// The address x holds at pc by its last write before it in [from, pc): a
// `lui`, or an `addiu`/`daddiu` of a register whose last write is a `lui`;
// and where those are (addiu 0 without one).
@(private = "file")
built_base :: proc(img: Image, from, pc, x: u32) -> (base, lui, addiu: u32, ok: bool) {
	if x == 0 {return}
	at, w, w_ok := last_write(img, from, pc, x, BASE_WINDOW, false)
	if !w_ok {return}
	op := w >> 26
	if op == 0x0f {return (w & 0xffff) << 16, at, 0, true}
	if op != 0x09 && op != 0x19 {return}
	s := w >> 21 & 31
	u_at, u, u_ok := last_write(img, from, at, s, BASE_WINDOW, false)
	if s == 0 || !u_ok || u >> 26 != 0x0f {return}
	return (u & 0xffff) << 16 + u32(sx16(w)), u_at, at, true
}

// The last instruction in [from, pc), at most n back, that may write GPR x
// (writes_gpr). With in_block, a jump or branch on the way ends the search
// unfound.
@(private = "file")
last_write :: proc(img: Image, from, pc, x, n: u32, in_block: bool) -> (at, w: u32, ok: bool) {
	for k in u32(1) ..= n {
		if pc < from + 4 * k {return}
		a := pc - 4 * k
		v, v_ok := word(img, a)
		if !v_ok {return}
		if writes_gpr(v, x) {return a, v, true}
		if in_block && control(v) {return}
	}
	return
}

// Whether the instruction w may write GPR x: never for stores, branches,
// `j` and coprocessor loads; the link register for calls; rd for SPECIAL
// and MMI (EE `mult` writes rd too); rt otherwise (`ld`, `lq` and a
// coprocessor move too, mtc or not).
@(private = "file")
writes_gpr :: proc(w, x: u32) -> bool {
	op, rt, rd := w >> 26, w >> 16 & 31, w >> 11 & 31
	switch op {
	case 0:
		switch w & 63 {
		case 0x08, 0x0c, 0x0d, 0x0f, 0x11, 0x13, 0x1a, 0x1b:
			return false
		}
		return rd == x
	case 0x1c:
		return rd == x
	case 0x01, 0x03:
		return x == 31
	case 0x02, 0x04 ..= 0x07, 0x14 ..= 0x17, 0x1f, 0x28 ..= 0x2f, 0x31, 0x33, 0x35, 0x36, 0x39, 0x3d ..= 0x3f:
		return false
	}
	return rt == x
}

// Whether w is a jump or branch (control leaves the straight line after its
// delay slot).
@(private = "file")
control :: proc(w: u32) -> bool {
	op := w >> 26
	switch op {
	case 0:
		return w & 63 == 0x08 || w & 63 == 0x09
	case 0x01 ..= 0x07, 0x14 ..= 0x17:
		return true
	case 0x10 ..= 0x12:
		return w >> 21 & 31 == 8
	}
	return false
}

// Addresses in [lo, hi) built in the code in [from, to) by `lui` +
// `addiu`/`daddiu`/`ori` pairs, such as callbacks passed as arguments.
address_constants :: proc(r: Rules, img: Image, from, to, lo, hi: u32, out: ^Set) {
	upper: [32]Maybe(u32)
	reset := false // a jump's delay slot is next; it still sees lui values
	for a := from; a < to; a += 4 {
		w, ok := word(img, a)
		if !ok {
			continue
		}
		clear := reset
		reset = false
		op, rs, rt := w >> 26, w >> 21 & 31, w >> 16 & 31
		if op == 0x0f {
			upper[rt] = (w & 0xffff) << 16
		} else if h, known := upper[rs].?; known && (op == 0x09 || op == 0x0d || op == 0x19) {
			v := h + (op == 0x0d ? w & 0xffff : u32(sx16(w)))
			if lo <= v && v < hi && v & 3 == 0 {
				out[v] = {}
			}
		}
		if clear {
			upper = {}
		}
		if r.lui_reset && (op == 2 || op == 3 || op == 0 && (w & 63 == 8 || w & 63 == 9)) {
			reset = true
		}
	}
}

// Every image's whole range.
image_range :: proc(img: Image) -> (lo, hi: u32) {
	return img.base, img.base + u32(len(img.data))
}

// The jal targets of the code in [lo, hi). A target whose first four words
// in the image are zero is not a function: it is padding the executable
// leaves for code loaded there later (a PS1 overlay slot), which the
// runtime finds by other means. A jal to its own return address is no
// call (a get-pc idiom) and adds nothing. A delay slot is no call target
// (delay_slot): in a section that holds code and data together a data word
// can decode as a jal to one (Burnout 3's byte table word 0x0c0c0f01 at
// 0x48c9b4, `jal 0x303c04`, the `addiu $sp, $sp, 0x230` slot of the
// `jr $ra` that ends 0x303a40).
call_targets :: proc(r: Rules, img: Image, lo, hi: u32) -> Set {
	out: Set
	for a := lo; a < hi; a += 4 {
		if w, ok := word(img, a); ok && w >> 26 == 3 {
			t := (a + 4) & 0xf0000000 | (w & 0x3ffffff) << 2
			if t != a + 8 && !zero_words(img, t) && !delay_slot(r, img, t) {
				out[t] = {}
			}
		}
	}
	return out
}

// Whether a is the delay slot of the jump before it, so no function can
// start there: the word before decodes as a jump or branch with its zero
// fields clear, and a is no prologue (a data word before a prologue that
// decodes as a jump is no delay slot; pointer_entries).
@(private = "file")
delay_slot :: proc(r: Rules, img: Image, a: u32) -> bool {
	w, ok := word(img, a - 4)
	return ok && !is_prologue(img, a) && zero_fields(w) && has_delay(r.decode(a - 4, w))
}

@(private = "file")
zero_words :: proc(img: Image, a: u32) -> bool {
	for k in u32(0) ..< 4 {
		if w, ok := word(img, a + 4 * k); !ok || w != 0 {
			return false
		}
	}
	return true
}

// True when the code before e (skipping up to four nop padding words) ends
// with an unconditional jump (jr, j, b) and its delay slot.
terminator_before :: proc(r: Rules, img: Image, e: u32) -> bool {
	p := e - 4
	for _ in 0 ..< 4 {
		if w, ok := word(img, p); !ok || w != 0 {
			break
		}
		p -= 4
	}
	for q in ([2]u32{p, p - 4}) {
		if q > e - 8 {
			continue // e would be this instruction's delay slot
		}
		w, ok := word(img, q)
		if !ok {
			return true
		}
		i := r.decode(q, w)
		if i.kind == .Jr || i.kind == .Jump || w >> 16 == 0x1000 {
			return true
		}
	}
	return false
}

// Words a function may run before its `addiu $sp, $sp, -n` prologue: game
// code often loads a global first (`lui` + load) and tests it after.
MAX_PRE_PROLOGUE :: 3

// addiu (or daddiu) $sp, $sp, -n
is_prologue :: proc(img: Image, a: u32) -> bool {
	w, ok := word(img, a)
	return ok && (w >> 16 == 0x27bd || w >> 16 == 0x67bd) && w & 0x8000 != 0
}

// True when [a, end) is `lui`s and loads based on registers those `lui`s
// set, starting with a `lui`: a load of a global. Data such as pointers into
// overlay space decodes as loads, but not based this way.
@(private = "file")
global_loads :: proc(img: Image, a, end: u32) -> bool {
	upper: bit_set[0 ..< 32;u32]
	for q := a; q < end; q += 4 {
		w, ok := word(img, q)
		if !ok {
			return false
		}
		op, rs, rt := w >> 26, w >> 21 & 31, w >> 16 & 31
		if op == 0x0f {
			upper += {int(rt)}
		} else if !(op == 0x20 || op == 0x21 || op == 0x23 || op == 0x24 || op == 0x25) || int(rs) not_in upper {
			return false
		}
	}
	return upper != {}
}

// Start of the function whose prologue is at p: p, or the global loads of
// up to MAX_PRE_PROLOGUE words just before it.
function_start :: proc(img: Image, p, lo: u32) -> u32 {
	for k := u32(MAX_PRE_PROLOGUE); k > 0; k -= 1 {
		a := p - 4 * k
		if a >= lo && global_loads(img, a, p) {
			return a
		}
	}
	return p
}

// Whether a function starts at a: a prologue there, or after the global
// loads that may come before one.
starts_function :: proc(img: Image, a: u32) -> bool {
	for k in u32(0) ..= MAX_PRE_PROLOGUE {
		if is_prologue(img, a + 4 * k) {
			return k == 0 || function_start(img, a + 4 * k, a) == a
		}
	}
	return false
}

// Referenced code addresses that begin a function: a prologue, or a lead
// before one (Rules.lead). Jump table targets do not, and splitting at one
// would turn a loop through it into recursion. Functions after a `jr $ra`
// are covered by return_boundaries. A delay slot is no entry: it belongs to
// the jump before it, and a data word that holds its address is no pointer
// to code (FFX 0x3304a0 holds 0x24fffc, the `addiu $sp, $sp, 0x20` slot of
// a `jr $ra` before a prologue, a Loose lead). A prologue right after a
// jump stays an entry: there the jump ended the function before with a
// one-word slot after it that is not this word (Okami 0x4632f8 holds
// 0x401280, the prologue after the `jr $ra` at 0x40127c with its slot
// folded in), and a data word before a prologue decoding as a jump is no
// delay slot.
@(private = "file")
pointer_entries :: proc(r: Rules, img: Image, ptrs: []u32, lo: u32, out: ^Set) {
	for p in ptrs {
		if delay_slot(r, img, p) {
			continue
		}
		for k in u32(0) ..= MAX_PRE_PROLOGUE {
			q := p + 4 * k
			if is_prologue(img, q) {
				if k == 0 || r.lead == .Loose || function_start(img, q, lo) == p {
					out[p] = {}
				}
				break
			}
			if r.lead == .Loose {
				w, ok := word(img, q)
				op := w >> 26
				if !ok || !(op == 0x0f || op == 0x23 || op == 0x37 || op == 0x09 || op == 0 && w & 63 == 0x2d) {
					break
				}
			}
		}
	}
}

// The index of the first entry above t.
@(private = "file")
bisect_right :: proc(s: []u32, t: u32) -> int {
	lo, hi := 0, len(s)
	for lo < hi {
		mid := (lo + hi) / 2
		if t < s[mid] {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return lo
}

@(private = "file")
any_call_or_stack :: proc(f: ^Func) -> (returns, calls: bool) {
	for _, i in f.insns {
		returns ||= i.kind == .Jr && i.rs == 31
		calls ||= i.kind == .Call || i.kind == .Jalr || i.sp
	}
	return
}

// Functions for referenced code addresses without a prologue, which
// pointer_entries leaves to the preceding function: after an unconditional
// jump, code that returns through `jr $ra`, never leaves itself and never
// touches the stack or makes a call: a leaf function. A jump-table case can
// look the same, but such leaves are also called through function-pointer
// tables (`jalr`), so each gets a function of just its own code, overlapping
// its container, where it stays a label. Cases that end in their function's
// epilogue restore $sp, so they are left out.
@(private = "file")
pointer_leaves :: proc(r: Rules, img: Image, ptrs: []u32, entries: []u32, hi: u32, out: ^[dynamic]^Func) {
	for p in ptrs {
		if !terminator_before(r, img, p) {
			continue
		}
		n := bisect_right(entries, p)
		f := func_make(p, n < len(entries) ? entries[n] : hi)
		discover(r, img, f, nil)
		returns, calls := any_call_or_stack(f)
		if len(f.exits) == 0 && returns && !calls {
			append(out, f)
		}
	}
}

// First non-nop word after each `jr $ra` and its delay slot: where the next
// function usually starts.
@(private = "file")
return_boundaries :: proc(img: Image, lo, hi: u32, out: ^Set) {
	for q := lo; q + 8 < hi; q += 4 {
		if w, _ := word(img, q); w != 0x03e00008 {
			continue
		}
		a := q + 8
		for a < hi {
			if w, ok := word(img, a); !ok || w != 0 {
				break
			}
			a += 4
		}
		// Past the end of the image there is no code to start.
		if _, ok := word(img, a); ok && a < hi {
			out[a] = {}
		}
	}
}

@(private = "file")
union_sorted :: proc(a: []u32, b: Set) -> []u32 {
	s: Set
	defer delete(s)
	for k in a {
		s[k] = {}
	}
	for k in b {
		s[k] = {}
	}
	return sorted_keys(s)
}

// Entries of the code in [lo, hi), the jal targets among them, and the
// entries only return_boundaries gave (guessed: data after a return looks
// the same). Entries in known are certain and skip the plausibility check;
// listed entries that ordinary code falls through into are dropped (Ghidra
// places some mid-function), but `jal` targets are always kept.
module_entries :: proc(r: Rules, img: Image, lo, hi: u32, listed: []u32, refs: Set, known: Set) -> (entries, calls, guessed: Set) {
	calls = call_targets(r, img, lo, hi)
	for e in listed {
		if e in calls || terminator_before(r, img, e) {
			entries[e] = {}
		}
	}
	for e in known {
		entries[e] = {}
	}
	inside: [dynamic]u32
	for a in refs {
		if lo <= a && a < hi {
			append(&inside, a)
		}
	}
	pointer_entries(r, img, inside[:], lo, &entries)
	for e in calls {
		entries[e] = {}
	}
	after: Set
	defer delete(after)
	return_boundaries(img, lo, hi, &after)
	for e in after {
		if e not_in entries {
			guessed[e] = {}
			entries[e] = {}
		}
	}
	return
}

@(private = "file")
split_module :: proc(r: Rules, img: Image, hi: u32, entries: []u32, extra_labels: []u32) -> [dynamic]^Func {
	funcs: [dynamic]^Func
	for e, n in entries {
		f := func_make(e, n + 1 < len(entries) ? entries[n + 1] : hi)
		discover(r, img, f, extra_labels)
		append(&funcs, f)
	}
	return funcs
}

// Whether a conditional branch goes from f to the function after it or from
// that one back into f. No compiler branches so from one function to another:
// f has a return before its last block. Apart, a loop through both would be a
// call inside a call each time round, and run out of stack.
@(private = "file")
joined :: proc(f, nxt: ^Func) -> bool {
	for _, i in f.insns {
		if i.kind == .Branch && i.target == nxt.entry {return true}
	}
	for _, i in nxt.insns {
		if i.kind == .Branch && f.start <= i.target && i.target < f.end {return true}
	}
	return false
}

// Split [lo, hi) at the entries. An entry the preceding function branches
// past is mid-function and is dropped, unless it is in fixed (`jal`
// targets); it stays a label and gets a secondary function. A branch that
// still leaves its function for a non-entry address (code shared between
// functions) becomes a tail call, so each such target also gets a secondary
// function entered there and covering its container's whole range, so loops
// back across the target stay inside it. Secondary functions overlap their
// container instead of splitting it. Addresses in leaf_ptrs that
// pointer_leaves accepts get one too. A guessed entry (module_entries) whose
// code is data after a return, such as a table or strings (data_func), gets
// no function, and neither do the secondary functions only its branches
// made, unless code that keeps its function branches there.
build_module :: proc(r: Rules, img: Image, lo, hi: u32, all_entries: Set, extra_labels: Set, fixed: Set, leaf_ptrs: Set, guessed: Set) -> []^Func {
	entries: [dynamic]u32
	for e in sorted_keys(all_entries) {
		if lo <= e && e < hi {
			append(&entries, e)
		}
	}
	extra := sorted_keys(extra_labels)
	dropped: Set
	funcs: [dynamic]^Func
	for {
		funcs = split_module(r, img, hi, entries[:], r.label_dropped ? union_sorted(extra, dropped) : extra)
		inner: Set
		for n in 0 ..< len(funcs) - 1 {
			nxt := funcs[n + 1]
			if nxt.entry in fixed {
				continue
			}
			for t in funcs[n].exits {
				if nxt.entry < t && t < nxt.end {
					inner[nxt.entry] = {}
					break
				}
			}
			if r.join && nxt.entry in guessed && joined(funcs[n], nxt) {
				inner[nxt.entry] = {}
			}
		}
		if len(inner) == 0 {
			break
		}
		for e in inner {
			dropped[e] = {}
		}
		kept: [dynamic]u32
		for e in entries {
			if e not_in inner {
				append(&kept, e)
			}
		}
		entries = kept
	}
	labels := r.label_dropped ? union_sorted(extra, dropped) : extra
	if r.join {
		for f in funcs {
			if f.entry in fixed && bad_fields(f) {rewalk(r, img, f)}
		}
	}
	known: Set
	for e in entries {
		known[e] = {}
	}
	work: [dynamic]u32
	for e in dropped {
		append(&work, e)
	}
	for f in funcs {
		for t in f.exits {
			append(&work, t)
		}
	}
	split := len(funcs)
	for len(work) > 0 {
		t := pop(&work)
		if t in known || !(lo <= t && t < hi) || t & 3 != 0 {
			continue
		}
		known[t] = {}
		n := bisect_right(entries[:], t)
		g := func_make(t, n < len(entries) ? entries[n] : hi, n > 0 ? entries[n - 1] : lo)
		discover(r, img, g, labels)
		append(&funcs, g)
		for x in g.exits {
			append(&work, x)
		}
	}
	funcs = drop_data(r, funcs, split, hi, dropped, guessed)
	leaves: [dynamic]u32
	for p in leaf_ptrs {
		if lo <= p && p < hi && p not_in known {
			append(&leaves, p)
		}
	}
	pointer_leaves(r, img, leaves[:], entries[:], hi, &funcs)
	coldsort.sort_by(funcs[:], proc(a, b: ^Func) -> bool {return a.entry < b.entry})
	return funcs[:]
}

// Walk a called function again from its entry alone when the first walk led
// into data, by a label or on past a `b`: its range may go on past its code, over what follows a last loop or
// a `b` back with no return after it, and pointers into that are labels.
@(private = "file")
rewalk :: proc(r: Rules, img: Image, f: ^Func) {
	g := func_make(f.entry, f.end)
	alone := r
	alone.b_ends = true
	discover(alone, img, g, {})
	if bad_fields(g) || g.computed {
		func_free(g)
		return
	}
	f^, g^ = g^, f^
	func_free(g)
}

// The functions of build_module that are not data after a return: the
// first `split` came from splitting at the entries, the rest from the
// branches of others or from mid-function entries (dropped).
@(private = "file")
drop_data :: proc(r: Rules, funcs: [dynamic]^Func, split: int, hi: u32, dropped, guessed: Set) -> [dynamic]^Func {
	data: Set
	defer delete(data)
	for f in funcs[:split] {
		if bad_fields(f) || (f.entry in guessed && data_func(r, f, hi)) {
			data[f.entry] = {}
		}
	}
	if len(data) == 0 {
		return funcs
	}
	at: map[u32]^Func
	defer delete(at)
	work: [dynamic]u32
	defer delete(work)
	for f, k in funcs {
		at[f.entry] = f
		if k < split ? f.entry not_in data : f.entry in dropped {
			append(&work, f.entry)
		}
	}
	live: Set
	defer delete(live)
	for len(work) > 0 {
		e := pop(&work)
		f, ok := at[e]
		if !ok || e in live {
			continue
		}
		live[e] = {}
		for t in f.exits {
			append(&work, t)
		}
	}
	kept: [dynamic]^Func
	for f in funcs {
		if f.entry in live {
			append(&kept, f)
		}
	}
	return kept
}

// True when a word f walks sets a field its opcode keeps zero, which code
// never does: f is a table or other data read as code. Checked on every
// split function, guessed entry or not, computed walk or not, since a Duff
// walk over a table runs to the module's end.
@(private = "file")
bad_fields :: proc(f: ^Func) -> bool {
	for _, i in f.insns {
		if !zero_fields(i.w) {
			return true
		}
	}
	return false
}

// True when f's code, in a module ending at hi, is data: a word that does
// not decode, a jump through $zero, a jump or call outside r.ram, or running
// off the module's end. A computed jump walks every word of the range, so
// its function is left alone.
@(private = "file")
data_func :: proc(r: Rules, f: ^Func, hi: u32) -> bool {
	if f.computed {
		return false
	}
	if f.end == hi && hi in f.exits {
		return true
	}
	for _, i in f.insns {
		if i.kind == .Bad || (i.kind == .Jr || i.kind == .Jalr) && i.rs == 0 {
			return true
		}
		if r.ram != {} && (i.kind == .Jump || i.kind == .Call) && !(r.ram[0] <= i.target && i.target < r.ram[1]) {
			return true
		}
	}
	return false
}

// Identity of a function's code: overlays often share identical copies.
func_key :: proc(f: ^Func) -> string {
	ctx: sha1.Context
	sha1.init(&ctx)
	for pc in sorted_pcs(f) {
		pair: [8]u8
		put_u32(pair[:], 0, pc)
		put_u32(pair[:], 4, f.insns[pc].w)
		sha1.update(&ctx, pair[:])
	}
	// The Python tool's repr((start, end, sorted(labels))).
	b := strings.builder_make()
	fmt.sbprintf(&b, "(%d, %d, [", f.start, f.end)
	for l, k in sorted_keys(f.labels) {
		fmt.sbprintf(&b, k == 0 ? "%d" : ", %d", l)
	}
	strings.write_string(&b, "])")
	sha1.update(&ctx, b.buf[:])
	digest: [sha1.DIGEST_SIZE]u8
	sha1.final(&ctx, digest[:])
	return fmt.aprintf("f_%08x_%s", f.entry, hex_string(digest[:])[:8])
}
