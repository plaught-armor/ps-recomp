// Coroutine, snapshot and rollback test for core, run on every target in CI.
//
// main ping-pongs with a coroutine (registers and floats must survive the
// switch), then runs a "game" coroutine under snap_run: it saves at frame
// 10, loads that at 30, then commits each frame and rewinds 3 at frame 40.
// A replayed frame must hash the same as the first time through. A press
// script with conditions on `ram` runs each frame (press_frame) across the
// load and the rewind: a replayed frame's script state must equal the
// first time through too.
//
// A state file written at 20 is loaded at 50, after the load and the
// rewind, and the frames from 21 replay again; a copy with one region's name
// changed is refused at 45, and the game goes on to 46.
package main

import "core:fmt"
import "core:math"
import "core:os"
import "ps:core"

frame: int
ram: []u8
heap_val: ^[64]u64
snap: core.Snapshot
sums: map[int]u64
loaded: bool
rewound: int // frame rewound from
other: ^core.Coroutine
state_loaded: bool
bad_at: int // frame the changed state file was refused at

// A region holding pointers, which a state file encodes by its type: set
// at the save (frame 20), changed after it, and back as set at the load.
Coded_Obj :: struct {
	n:    int,
	name: string,
}
Coded :: struct {
	vals: []u32,
	list: [dynamic]i16,
	tags: map[u32]string,
	a:    ^Coded_Obj `snap:"own"`,
	b:    ^Coded_Obj `snap:"own"`, // the same object as a
	none: ^Coded_Obj `snap:"own"`,
	objs: [dynamic]^Coded_Obj `snap:"own"`, // a, then one of its own
	keep: rawptr `snap:"keep"`,
	drop: rawptr `snap:"drop"`,
}
coded: Coded
// A table of owned pointers (snap_add_own): a, then nil.
coded_table: [dynamic]^Coded_Obj

STATE_PATH :: "core_test_state.bin"
STATE_BAD :: "core_test_state_bad.bin"

// The press script's state after a frame, and player 1's input from it.
Press_State :: struct {
	watch:   core.Script_Watch,
	at:      [4]u64,
	buttons: core.Buttons,
	left:    [2]f32,
	started: u64,
	fail:    string,
}
presses: map[int]Press_State

// A wait from 12 (met at 16, moving the rest 4 later), then a repeat from
// 18 every 3 pressing LUp until frame 39 (moving the rest 21 later), Start
// at 40, and a wait from 50: the load at 30 replays the first wait and the
// repeat's presses, the rewind at 40 the repeat's end.
PRESS :: "Cross@12?u8[80000010]==1~10,LUp@14*3?u8[80000011]==0~30,Start@15,Circle@25?u16[80000012]==1~5"

// The script loaded before the state file (saved at 20 under PRESS) loads at
// 50, which must drive the frames after it, not the file's: Square at 22
// (its wait met at once), then a wait from 30 that times out at 33.
PRESS2 :: "Square@22?u8[80000010]==1~5,@30?u8[80000011]==5~3"
// The press script's state after each frame from the state file's load.
presses2: map[int]Press_State

// Run the press script's frame, with its RAM bytes set by the frame.
press_frame :: proc() {
	ram[0x10] = frame >= 16 ? 1 : 0
	ram[0x11] = frame >= 39 ? 0 : 2
	core.input_script_frame(u64(frame), ram)
	p := core.input_poll(u64(frame))[0]
	st := Press_State {
		watch   = core.input.watch,
		buttons = p.buttons,
		left    = p.left,
		started = core.input.script_started,
		fail    = core.input_watch_failed(),
	}
	for s, i in core.input.script {st.at[i] = s.at}
	m := &presses2 if state_loaded else &presses
	if v, ok := m[frame]; ok {
		if v != st {
			fmt.eprintln("FAIL press script replayed frame", frame, "as", st, "first", v)
			os.exit(1)
		}
	} else {m[frame] = st}
}

// The press script's run checked at a few frames, once at frame 60.
press_check :: proc() {
	ok := presses[15].buttons == {} && presses[16].buttons == {.Cross} && presses[17].buttons == {.Cross} && presses[18].buttons == {}
	ok &&= presses[18].left == {0, -1} && presses[20].left == {} && presses[37].left == {0, -1} && presses[39].left == {}
	ok &&= presses[38].watch.repeats == 7 && presses[40].buttons == {.Start} && presses[40].watch.gate == 3
	if !ok {
		fmt.eprintln("FAIL press script run:", presses[15], presses[16], presses[38], presses[40])
		os.exit(1)
	}
	fmt.println("ok press script across load and rewind")
	p := presses2
	ok = p[21].buttons == {} && p[21].left == {} && p[22].buttons == {.Square} && p[23].buttons == {.Square} && p[24].buttons == {}
	ok &&= p[24].left == {} && p[32].fail == "" && p[33].fail != ""
	if !ok {
		fmt.eprintln("FAIL press script after the state file's load:", p[21], p[22], p[24], p[33])
		os.exit(1)
	}
	fmt.println("ok the process's press script drives after a state file's load")
}

// Floats live across switches: xmm6-xmm15 and MXCSR must survive.
pingpong :: proc(_: rawptr) {
	x := 1.5
	for i := 0; ; i += 1 {
		x = math.sqrt(x * x + f64(i))
		core.co_switch(&core.co_main_thread)
	}
}

game :: proc(_: rawptr) {
	local := 0
	acc := 0.25
	for {
		frame += 1
		local += 1
		acc += 0.5
		assert(local == frame, "stack not restored")
		assert(acc == 0.25 + 0.5 * f64(frame), "float not restored")
		ram[(frame % 32) * 4096] += 1
		heap_val[frame % 64] = u64(frame)
		press_frame()
		s := sum()
		if rewound != 0 && frame == 38 {fmt.println("ok resumed at", frame)}
		if bad_at != 0 && frame == bad_at + 1 {
			fmt.println("ok changed state file refused")
			bad_at = -1
		}
		if state_loaded && frame == 21 {
			coded_check()
			fmt.println("ok state file resumed at", frame)
		}
		if frame == 20 && !loaded {coded_set(20)}
		if frame > 20 && frame < 50 && frame % 7 == 0 {coded_set(frame)}
		if v, ok := sums[frame]; ok {assert(v == s, "replayed frame differs")} else {sums[frame] = s}
		switch {
		case frame == 10: core.snap_op, core.snap_target = .Save, &snap
		case frame == 30 && !loaded: core.snap_op = .Load; loaded = true
		case frame == 40 && rewound == 0: core.snap_op, core.rb_back = .Rewind, 3; rewound = frame
		case frame == 20 && !loaded: core.snap_op, core.state_path = .State_Save, STATE_PATH
		case frame == 45 && bad_at == 0: state_bad(); bad_at = frame
		case frame == 50 && !state_loaded:
			os.set_env(core.env_name("PRESS"), PRESS2)
			assert(core.input_script_load(2, u32(len(ram))) && len(core.input.script) == 2, "second press script not loaded")
			core.snap_op, core.state_path = .State_Load, STATE_PATH
			state_loaded = true
		case frame == 60:
			assert(state_loaded && bad_at == -1, "state file not loaded, or the changed one not refused")
			_ = os.remove(STATE_PATH)
			_ = os.remove(STATE_BAD)
			fmt.println("ok snapshot", len(snap.data), "bytes")
			assert(rewound == 40, "no rewind")
			st := core.rb_stats()
			fmt.println("ok rollback from", rewound, "commits", st.commits, "pages", st.pages)
			press_check()
			os.exit(0)
		case frame > 30: core.snap_op = .Commit
		case: core.snap_op = .None
		}
		core.snap_yield()
	}
}

// Write STATE_BAD, STATE_PATH with its first plain region's name changed,
// and load it: the load must refuse it and leave the frame as it is.
state_bad :: proc() {
	HEADER :: 60 // State_Header
	SECTION :: 32 // State_Section
	data, err := os.read_entire_file(STATE_PATH, core.host_allocator)
	assert(err == nil && len(data) > HEADER + SECTION + 3, "state file missing")
	data[HEADER + SECTION + 2] ~= 0x20 // the name's first letter, after its u16 length
	assert(os.write_entire_file(STATE_BAD, data) == nil, "cannot write the changed state file")
	core.snap_op, core.state_path = .State_Load, STATE_BAD
}

// Fill coded from x, in new memory on the emulated heap.
coded_set :: proc(x: int) {
	context.allocator = core.emu_allocator()
	coded.vals = make([]u32, 3 + x % 5)
	for &v, i in coded.vals {v = u32(x * 10 + i)}
	coded.list = make([dynamic]i16)
	for i in 0 ..< x % 4 + 1 {append(&coded.list, i16(-x - i))}
	coded.tags = make(map[u32]string)
	coded.tags[u32(x)] = "at"
	coded.tags[u32(x + 1)] = "after"
	coded.a = new(Coded_Obj)
	coded.a^ = {x, "obj"}
	coded.b = coded.a
	coded.objs = make([dynamic]^Coded_Obj)
	append(&coded.objs, coded.a, new(Coded_Obj))
	coded.objs[1]^ = {x + 1, "own"}
	coded_table = make([dynamic]^Coded_Obj)
	append(&coded_table, coded.a, nil)
	coded.keep = rawptr(uintptr(0x1000 + x))
	coded.drop = rawptr(uintptr(0x2000 + x))
}

// coded as coded_set(20) left it, from a state file load: keep untouched
// (as the last coded_set before the load left it), drop zeroed.
coded_check :: proc() {
	c := &coded
	ok := len(c.vals) == 3 && c.vals[2] == 202 && len(c.list) == 1 && c.list[0] == -20
	ok &&= len(c.tags) == 2 && c.tags[20] == "at" && c.tags[21] == "after"
	ok &&= c.a != nil && c.a == c.b && c.a.n == 20 && c.a.name == "obj" && c.none == nil
	ok &&= len(c.objs) == 2 && c.objs[0] == c.a && c.objs[1] != nil && c.objs[1].n == 21 && c.objs[1].name == "own"
	ok &&= len(coded_table) == 2 && coded_table[0] == c.a && coded_table[1] == nil
	ok &&= c.keep == rawptr(uintptr(0x1000 + 49)) && c.drop == nil
	if !ok {
		fmt.eprintln("FAIL state file codec:", c.vals, c.list, c.tags, c.a, c.b == c.a, c.objs, coded_table, c.keep, c.drop)
		os.exit(1)
	}
	fmt.println("ok state file codec")
}

sum :: proc() -> (s: u64) {
	for b in ram {s += u64(b)}
	for v in heap_val {s += v}
	return s + u64(frame)
}

main :: proc() {
	if len(os.args) == 2 && os.args[1] == "heap-full" {heap_full_child()}
	// Plain switches first.
	other = core.co_create(pingpong, nil)
	y := 2.0
	for _ in 0 ..< 1000 {
		y = y * 1.0001 + 0.5
		core.co_switch(other)
	}
	fmt.println("ok pingpong", y > 2)
	// The second write replaces an existing file, which rename must allow.
	atomic_path :: "atomic_test.bin"
	for data in ([2]string{"first", "second!"}) {
		err := core.write_file_atomic(atomic_path, transmute([]u8)data)
		back, _ := os.read_entire_file(atomic_path, context.temp_allocator)
		if err != nil || string(back) != data || os.exists(atomic_path + core.ATOMIC_TMP) {
			fmt.eprintln("FAIL write_file_atomic", data, err)
			_ = os.remove(atomic_path)
			_ = os.remove(atomic_path + core.ATOMIC_TMP)
			os.exit(1)
		}
	}
	_ = os.remove(atomic_path)
	fmt.println("ok write_file_atomic")
	test_load_elf()
	test_audio_step()
	test_font()
	test_thumb()
	test_record_mods()
	test_record_clock()
	test_hello()
	test_peer_hash()
	test_heap_full()
	core.snap_init(1 << 20)
	core.snap_add(&frame)
	core.snap_add(&coded)
	core.snap_add_own(&coded_table)
	ram = core.snap_area(32 * 4096, "ram")
	os.set_env(core.env_name("PRESS"), PRESS)
	if !core.input_script_load(2, u32(len(ram))) || len(core.input.script) != 4 {
		fmt.eprintln("FAIL press script load")
		os.exit(1)
	}
	presses = make(map[int]Press_State, core.host_allocator)
	presses2 = make(map[int]Press_State, core.host_allocator)
	context.allocator = core.emu_allocator()
	core.co_allocator = context.allocator
	heap_val = new([64]u64)
	sums = make(map[int]u64, core.host_allocator)
	core.snap_run(core.co_create(game, nil))
}
