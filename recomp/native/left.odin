package native

import "core:fmt"
import "core:strconv"
import "core:strings"

// One function that the compiler cannot compile must not cost the program
// its native code. An assert or a trap ends a wasm32 module at once, so the
// host does it: it asks the module which function that was (compiling, which
// play exports as convert_failing), and converts again in a new instance
// with that function left to the interpreter (the recomp option native_skip,
// web/play.js conversion).

// The entry of the function a generate is compiling; 0 for none.
compiling: u32

// For tests/wasi/convert_left.mjs: entries that fail to compile.
CONVERT_FAIL :: #config(CONVERT_FAIL, 0)
CONVERT_FAIL_2 :: #config(CONVERT_FAIL_2, 0)

compile_begin :: proc(entry: u32) {
	compiling = entry
	when CONVERT_FAIL != 0 {assert(entry != CONVERT_FAIL && entry != CONVERT_FAIL_2, "CONVERT_FAIL")}
}

compile_end :: proc() {compiling = 0}

// The entries of the option native_skip, hex and separated by commas; in
// allocator.
left_out :: proc(list: string, allocator := context.allocator) -> (out: map[u32]bool, ok: bool) {
	out.allocator = allocator
	s := list
	for part in strings.split_iterator(&s, ",") {
		if part == "" {continue}
		v := strconv.parse_u64_of_base(part, 16) or_return
		out[u32(v)] = true
	}
	return out, true
}

// Says which functions were left, once each, and how many.
left_report :: proc(left: []u32) {
	if len(left) == 0 {return}
	for e in left {fmt.eprintfln("native: %08x cannot be compiled, left to the interpreter", e)}
	fmt.eprintfln("native: functions that cannot be compiled: %d", len(left))
}

// How far a generate is: called as code is compiled, with how much of it, in
// guest instructions, is done and how much there is. Nil: nobody asks. What
// comes before and after, finding the code and writing it, is not in it.
progress: proc(done, total: int)
@(private = "file")
work: [2]int

// `total` instructions are to be compiled.
work_begin :: proc(total: int) {
	work = {0, total}
	if progress != nil && total > 0 {progress(0, total)}
}

// n more of them are.
work_add :: proc(n: int) {
	work[0] += n
	if progress != nil && work[1] > 0 {progress(min(work[0], work[1]), work[1])}
}
