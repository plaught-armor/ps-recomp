package r5900

// The tiers of names.odin (BozoEngine bozo_symbolmap.py, MIT; notice in
// names.odin): exact, shared code told apart by its calls, calls.

import "core:fmt"
import "core:slice"
import "ps:core/coldsort"
import "core:strings"
import "../mips"

@(private = "file")
SIMILAR :: 0.70
@(private = "file")
STRING_SIMILAR :: 0.60
@(private = "file")
PREFIX :: 6

// Every reference body's masked code, as a key, with the names that have it,
// in first-seen order.
@(private = "file")
Signature :: struct {
	sig:   []u32,
	names: [dynamic]string,
}

run_exact :: proc(m: ^Matcher) {
	index: map[string][dynamic]u32
	for s in m.t.starts {
		pre := target_body(m.t, s, PREFIX).masked
		for k in 1 ..= len(pre) {
			key := strings.clone(key_of(pre[:k]))
			if key not_in index {index[key] = {}}
			append(&index[key], s)
		}
	}
	sigs: map[string]int
	list: [dynamic]Signature
	for &r in m.refs {
		for a in r.order {
			body := r.bodies[a]
			if len(body.masked) < 1 {continue}
			key := key_of(body.masked)
			if key not_in sigs {
				sigs[key] = len(list)
				append(&list, Signature{body.masked, {}})
			}
			n := ref_name(&r, a)
			if !slice.contains(list[sigs[key]].names[:], n) {append(&list[sigs[key]].names, n)}
		}
	}
	for g in list {
		exact_one(m, g, index)
	}
}

@(private = "file")
exact_one :: proc(m: ^Matcher, g: Signature, index: map[string][dynamic]u32) {
	sig := g.sig
	k := min(len(sig), PREFIX)
	// Bound first: a range over index[key] with the key missing reads nil.
	starts, found := index[key_of(sig[:k])]
	if !found {return}
	hits: [dynamic]u32
	for s in starts {
		if len(sig) > k && !slice.equal(target_body(m.t, s, u32(len(sig))).masked, sig) {continue}
		if boundary_ok(m.t, s, len(sig)) {append(&hits, s)}
	}
	if len(hits) == 0 {return}
	if !specific(sig) {
		for n in g.names {
			if n not_in m.by_name {set_ambiguous(m, n, "too short to tell by its code alone", hits[:], true)}
		}
		append(&m.groups, Name_Group{g.names[:], hits[:], len(sig)})
		return
	}
	if len(g.names) > 1 || len(hits) > 1 {
		append(&m.groups, Name_Group{g.names[:], hits[:], len(sig)})
		for n in g.names {
			reason := "the same code at several places"
			if len(g.names) > 1 {
				others: [dynamic]string
				for o in g.names {
					if o != n {append(&others, o)}
				}
				coldsort.sort(others[:])
				reason = fmt.aprintf("the same code as %s", strings.join(others[:], ", "))
			}
			set_ambiguous(m, n, reason, hits[:], true)
		}
		return
	}
	accept(m, hits[0], g.names[0], "exact", fmt.aprintf("%d words, %s", len(sig), ref_file(m, g.names[0])))
}

// Names addr; with a score (a close, not equal, match) only when the code
// loads no other constants into argument registers and no other reference
// function is as close.
accept :: proc(m: ^Matcher, addr: u32, name, how, detail: string, score := -1.0) -> bool {
	if addr in m.named || name in m.by_name {return false}
	if score >= 0 {
		rb := ref_body(m, name)
		if constant_conflict(rb.masked, target_body(m.t, addr, u32(len(rb.masked))).masked) {
			set_ambiguous(m, name, fmt.aprintf("%s: %s, but it loads other constants", how, detail), {addr}, false)
			return false
		}
		if other, found := rival(m, addr, name, score, len(rb.masked)); found {
			set_ambiguous(m, name, fmt.aprintf("%s: %s, but %s is as alike", how, detail, other), {addr}, false)
			return false
		}
	}
	m.named[addr] = {name, how, detail}
	m.by_name[name] = addr
	delete_key(&m.ambiguous, name)
	return true
}

// Another reference function whose code is at least as close to the
// target's: the name is not proved.
@(private = "file")
rival :: proc(m: ^Matcher, addr: u32, name: string, score: f64, words: int) -> (string, bool) {
	body := target_body(m.t, addr, u32(words)).masked
	lo, hi := int(f64(words) * 0.75), int(f64(words) * 1.34) + 1
	i, _ := slice.binary_search_by(m.by_length[:], lo, proc(e: Len_Name, k: int) -> slice.Ordering {
		return e.words < k ? .Less : .Greater
	})
	for ; i < len(m.by_length) && m.by_length[i].words <= hi; i += 1 {
		n := m.by_length[i].name
		if mips.canonical(n) == mips.canonical(name) {continue}
		if at, ok := m.by_name[n]; ok && at != addr {continue}
		rb := ref_body(m, n).masked
		if mips.real_quick_ratio(rb, body) >= score && mips.quick_ratio(rb, body) >= score && mips.ratio(rb, body) >= score {
			return n, true
		}
	}
	return "", false
}

// Aligned code loading other constants into one argument register (li a1,N
// against li a1,M): sibling functions, not one function in two releases.
@(private = "file")
constant_conflict :: proc(a, b: []u32) -> bool {
	for op in mips.opcodes(a, b) {
		if op.tag != .Replace || op.i2 - op.i1 != op.j2 - op.j1 {continue}
		for d in 0 ..< op.i2 - op.i1 {
			x, y := a[op.i1 + d], b[op.j1 + d]
			o, rt := x >> 26, x >> 16 & 31
			if (o == 9 || o == 13) && x >> 21 & 31 == 0 && x >> 16 == y >> 16 && x != y && rt >= 4 && rt < 12 {return true}
		}
	}
	return false
}

@(private = "file")
similarity :: proc(a, b: []u32) -> f64 {
	q := mips.quick_ratio(a, b)
	if mips.real_quick_ratio(a, b) < SIMILAR * 0.75 || q < STRING_SIMILAR {return q * 0.5}
	return mips.ratio(a, b)
}

// Words for names, for difflib over name lists ("?" for an unknown).
@(private = "file")
intern :: proc(ids: ^map[string]u32, s: string) -> u32 {
	if id, ok := ids[s]; ok {return id}
	id := u32(len(ids))
	ids[s] = id
	return id
}

Call_Pair :: struct {
	callee: string, // "" when the reference calls no named function
	target: u32,
}

// (reference callee, target callee) pairs, aligned on the calls both sides
// already agree on.
@(private = "file")
paired_calls :: proc(m: ^Matcher, r: ^Name_Ref, rb, tb: Name_Body) -> []Call_Pair {
	rc := make([]string, len(rb.calls), context.temp_allocator)
	tc := make([]string, len(tb.calls), context.temp_allocator)
	for c, i in rb.calls {
		rc[i] = ref_name(r, c) if c in r.bodies else ""
	}
	for c, i in tb.calls {
		tc[i] = m.named[c].name if c in m.named else ""
	}
	out := make([dynamic]Call_Pair, 0, len(tc), context.temp_allocator)
	if len(rc) == len(tc) {
		for c, i in tb.calls {append(&out, Call_Pair{rc[i], c})}
		return out[:]
	}
	ids := make(map[string]u32, context.temp_allocator)
	ra := make([]u32, len(rc), context.temp_allocator)
	ta := make([]u32, len(tc), context.temp_allocator)
	for n, i in rc {ra[i] = intern(&ids, n)}
	for n, i in tc {ta[i] = intern(&ids, n)}
	for op in mips.opcodes(ra, ta) {
		if (op.tag == .Equal || op.tag == .Replace) && op.i2 - op.i1 == op.j2 - op.j1 {
			for d in 0 ..< op.i2 - op.i1 {append(&out, Call_Pair{rc[op.i1 + d], tb.calls[op.j1 + d]})}
		}
	}
	return out[:]
}

Vote :: struct {
	target: u32,
	caller: string,
}

// An identified function calls the name's function at the place the
// reference's does, and the code there is SIMILAR or closer; repeated while
// it names more.
run_calls :: proc(m: ^Matcher) -> (named: int) {
	for round := 0; round < len(m.t.starts) + 1; round += 1 {
		votes: map[string][dynamic]Vote
		order: [dynamic]string
		for taddr in named_addrs(m) {
			free_all(context.temp_allocator)
			calls_votes(m, taddr, &votes, &order)
		}
		changed := false
		for callee in order {
			free_all(context.temp_allocator)
			if calls_name(m, callee, votes[callee][:]) {
				changed = true
				named += 1
			}
		}
		if !changed {break}
	}
	return
}

@(private = "file")
named_addrs :: proc(m: ^Matcher) -> []u32 {
	out := make([dynamic]u32, 0, len(m.named))
	for a in m.named {append(&out, a)}
	coldsort.sort(out[:])
	return out[:]
}

@(private = "file")
calls_votes :: proc(m: ^Matcher, taddr: u32, votes: ^map[string][dynamic]Vote, order: ^[dynamic]string) {
	nm := m.named[taddr]
	at, ok := m.ref_of[nm.name]
	if !ok {return}
	r := &m.refs[at[0]]
	rb := r.bodies[r.order[at[1]]]
	tb := target_body(m.t, taddr, WHOLE)
	if nm.how == "exact" {tb = target_body(m.t, taddr, u32(len(rb.masked)))}
	for p in paired_calls(m, r, rb, tb) {
		if p.callee == "" || p.callee in m.by_name || !mips.exec_addr(m.t.img, p.target) {continue}
		if p.callee not_in votes {
			votes[p.callee] = {}
			append(order, p.callee)
		}
		v := Vote{p.target, nm.name}
		if !slice.contains(votes[p.callee][:], v) {append(&votes[p.callee], v)}
	}
}

@(private = "file")
calls_name :: proc(m: ^Matcher, callee: string, votes: []Vote) -> bool {
	addrs: mips.Set
	defer delete(addrs)
	for v in votes {addrs[v.target] = {}}
	if len(addrs) != 1 {
		set_ambiguous(m, callee, "identified callers call different functions here", mips.sorted_keys(addrs), false)
		return false
	}
	addr := votes[0].target
	if addr in m.named || callee in m.by_name {return false}
	callers: [dynamic]string
	for v in votes {
		if !slice.contains(callers[:], v.caller) {append(&callers, v.caller)}
	}
	coldsort.sort(callers[:])
	who := strings.join(callers[:], ", ")
	score := similarity(ref_body(m, callee).masked, target_body(m.t, addr, WHOLE).masked)
	if score >= SIMILAR {
		detail := fmt.aprintf("called from %s, code %.2f alike, %s", who, score, ref_file(m, callee))
		return accept(m, addr, callee, "calls", detail, score)
	}
	set_ambiguous(m, callee, fmt.aprintf("called from %s but its code is only %.2f alike", who, score), {addr}, true)
	return false
}

// Code several names or places share: the one candidate whose calls go
// where the name's calls go.
run_groups :: proc(m: ^Matcher) -> (named: int) {
	for g in m.groups {
		free_all(context.temp_allocator)
		agree := make(map[string][dynamic]u32, context.temp_allocator)
		claimed := make(map[u32]int, context.temp_allocator)
		for n in g.names {
			if n in m.by_name || n not_in m.ref_of {continue}
			at := m.ref_of[n]
			r := &m.refs[at[0]]
			rb := r.bodies[r.order[at[1]]]
			for h in g.hits {
				if h in m.named || !calls_agree(m, r, rb, target_body(m.t, h, u32(g.words))) {continue}
				if n not_in agree {agree[n] = make([dynamic]u32, context.temp_allocator)}
				append(&agree[n], h)
				claimed[h] += 1
			}
		}
		for n in g.names {
			hs, ok := agree[n]
			if !ok || len(hs) != 1 || claimed[hs[0]] != 1 {continue}
			detail := fmt.aprintf("%d words, shared code told apart by its calls, %s", g.words, ref_file(m, n))
			if accept(m, hs[0], n, "exact", detail) {named += 1}
		}
	}
	return
}

@(private = "file")
calls_agree :: proc(m: ^Matcher, r: ^Name_Ref, rb, tb: Name_Body) -> bool {
	if len(rb.calls) != len(tb.calls) {return false}
	known := 0
	for c, i in rb.calls {
		want := ref_name(r, c) if c in r.bodies else ""
		got := m.named[tb.calls[i]].name if tb.calls[i] in m.named else ""
		if want == "" || got == "" {continue}
		if mips.canonical(want) != mips.canonical(got) {return false}
		known += 1
	}
	return known > 0
}
