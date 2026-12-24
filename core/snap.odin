// Save states: a copy of all emulated state, taken at a frame boundary and
// restored in place within the same process (the base for rollback,
// rollback.odin).
//
// State holds host pointers (coroutine stacks full of return addresses,
// heap objects, containers), so a snapshot is only valid in the process
// that took it, and nothing it points at may move or be freed for good:
// - globals are copied where they are (the regions each file registers
//   with snap_add);
// - large memory (console RAM) is mapped page-aligned by snap_area, so
//   rollback can track its writes;
// - every heap allocation the console makes goes to one reserved region
//   managed by a buddy allocator (emu_allocator, the context allocator for
//   the console's init and for every coroutine), copied block by block with
//   its headers, so restoring it also restores the allocator;
// - coroutine stacks come from a pool that is never unmapped
//   (coroutine.odin), copied from each saved stack pointer up.
// Host state (window, GPU objects, audio queue, open files) is left alone;
// the renderer registers hooks for its GPU-side memory. Anything the game
// can see of the host (files it reads back, such as memory cards) must be
// emulated state too, or a replayed frame sees what the first pass did.
//
// Snapshots are taken off the game's stacks: at a frame boundary with an
// operation requested, the running coroutine calls snap_yield, and the host
// main thread (snap_run) does the copy and resumes whichever coroutine the
// state it now holds was running. Under FLAT there are no game stacks: the
// console runs on the host's main thread, its call chains are data on the
// emulated heap, and snap_yield does the operation where it is called.
package core

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:sync"

Snapshot :: struct {
	id:   int, // names this snapshot's GPU-side copies
	data: [dynamic]u8,
}

Snap_Op :: enum {
	None,
	Save,
	Load,
	Commit, // rollback: record this frame
	Rewind, // rollback: go back rb_back frames
	State_Save, // write a state file to state_path (state_file.odin)
	State_Load, // load the state file at state_path
	Host_Save, // hand a state file to the host's store (state_host.odin)
	Host_Load, // load the state file the host's store holds
}

// Set by the host at a frame boundary: the operation done (at the
// console's next snap_yield) before the game continues.
snap_op: Snap_Op
snap_target: ^Snapshot

// Called for GPU-side state after the CPU copy is saved and before it is
// loaded.
snap_hooks: [dynamic]Snap_Hook

// Procs run before a snapshot or rollback reads emulated memory and before
// a load or rewind writes it: a subsystem whose threads touch emulated
// memory (the software GS's band workers) brings them to rest.
snap_quiesce: [dynamic]proc()

@(private)
snap_quiet :: proc() {
	for q in snap_quiesce {q()}
}

// save and load take the snapshot's id (RB_HOOK_ID and up for rollback
// records). A hook whose GPU-side state a state file carries has put and
// get: a state file's save appends that state to the file in place of
// save, and its load reads it back from pos in place of load. A hook
// without them gets save and load with STATE_HOOK_ID (state_file.odin).
Snap_Hook :: struct {
	save, load: proc(id: int),
	put:        proc(d: ^[dynamic]u8),
	get:        proc(d: []u8, pos: ^int),
}

// The allocator in use before snap_init: snapshot buffers and other host
// memory come from it.
host_allocator: runtime.Allocator

@(private)
snap_regions: [dynamic][]u8

// Per snap_regions entry: its name, its type (a region of bytes: the type
// of its elements, or nil for bytes), whether it is plain (holds no host
// pointer, so a state file carries it as bytes), and which CPU model's state
// it is.
@(private)
Snap_Region_Info :: struct {
	name:  string,
	ti:    ^runtime.Type_Info,
	plain: bool,
	own:   bool, // snap_add_own: a state file encodes it as "own"
	model: Snap_Model,
}

// The CPU model a region belongs to, in a native build (a FLAT build's are
// all Both). Flat: registered only to read a FLAT build's state file into
// (state_file.odin, state_cross); snapshots, rollback and this build's own
// state files leave it out. Native: the coroutines' state, which a FLAT
// build's state file lacks. Host (any build): host input, such as the press
// script (input.odin, script_snap), that snapshots, rollback and rewind
// keep but state files leave out, so a state file loads under the
// process's own input.
@(private)
Snap_Model :: enum u8 {
	Both,
	Flat,
	Native,
	Host,
}
@(private)
snap_region_info: [dynamic]Snap_Region_Info

// Memory from snap_area, and the name of each.
@(private)
snap_areas: [dynamic][]u8
@(private)
snap_area_names: [dynamic]string

// FLAT: the console's check, set at init, that no host frame above
// snap_yield keeps state a snapshot would miss (a guest call the host made).
// It is fatal if one does: putting the operation off to a later frame
// boundary would change the frame it lands on.
snap_check: proc()

when !FLAT {
	// The coroutine to resume after a snapshot operation; part of the state.
	@(private)
	snap_resume: ^Coroutine
}

@(private)
emu_heap: mem.Buddy_Allocator
@(private)
emu_heap_mem: []u8

// With PS_STATE_CENSUS=1: the call site of each live heap allocation (host
// memory), so a state census can name what no encoded region reaches.
@(private)
heap_sites: map[rawptr]runtime.Source_Code_Location
@(private)
heap_sites_on: bool

// Register a global as emulated state, named for state files by the
// caller's file and expression.
snap_add :: proc(p: ^$T, expr := #caller_expression(p), loc := #caller_location) {
	append(&snap_regions, mem.ptr_to_bytes(p))
	append(&snap_region_info, Snap_Region_Info{name = snap_name(loc, expr), ti = type_info_of(T), plain = type_plain(type_info_of(T))})
}

// snap_add of a global whose pointers own their objects, as a struct
// field tagged `snap:"own"` (state_codec.odin): a table of pointers.
snap_add_own :: proc(p: ^$T, expr := #caller_expression(p), loc := #caller_location) {
	append(&snap_regions, mem.ptr_to_bytes(p))
	append(&snap_region_info, Snap_Region_Info{name = snap_name(loc, expr), ti = type_info_of(T), own = true})
}

// snap_add of a global only a FLAT build keeps. A native build registers it
// too, at the same point, to read a FLAT build's state file (Snap_Model).
snap_add_flat :: proc(p: ^$T, expr := #caller_expression(p), loc := #caller_location) {
	snap_add(p, expr, loc)
	when !FLAT {snap_region_info[len(snap_region_info) - 1].model = .Flat}
}

when !FLAT {
	// snap_add of a global of the coroutine model (Snap_Model).
	snap_add_native :: proc(p: ^$T, expr := #caller_expression(p), loc := #caller_location) {
		snap_add(p, expr, loc)
		snap_region_info[len(snap_region_info) - 1].model = .Native
	}
}

// Register bytes of emulated state, elements of type elem when it is given
// (for a state file's layout check and encoding). Bytes holding a host
// pointer must be one value of type elem, which a state file encodes.
snap_add_bytes :: proc(b: []u8, name: string, elem: ^runtime.Type_Info = nil) {
	plain := elem == nil || type_plain(elem)
	assert(elem == nil || (plain ? len(b) % elem.size == 0 : len(b) == elem.size), "snap_add_bytes: bytes are not of type elem")
	append(&snap_regions, b)
	append(&snap_region_info, Snap_Region_Info{name = name, ti = elem, plain = plain})
}

// Map `n` bytes (a multiple of the page size) of zeroed emulated memory.
snap_area :: proc(n: int, name: string) -> []u8 {
	return snap_area_add(snap_map(n), name)
}

// Register b, page-aligned memory mapped by the caller (the fastmem
// window's RAM), as snap_area memory.
snap_area_add :: proc(b: []u8, name: string) -> []u8 {
	append(&snap_areas, b)
	append(&snap_area_names, name)
	return b
}

// "<dir>/<file>:<expr>" of a registration, so regions of the same
// expression in two packages differ.
@(private = "file")
snap_name :: proc(loc: runtime.Source_Code_Location, expr: string) -> string {
	path := loc.file_path
	cut := 0
	for slashes, i := 0, len(path) - 1; i >= 0 && slashes < 2; i -= 1 {
		if path[i] == '/' || path[i] == '\\' {
			slashes += 1
			cut = i + 1
		}
	}
	// Never the emulated heap: a name there would be saved state.
	a := host_allocator if host_allocator.procedure != nil else context.allocator
	return fmt.aprintf("%s:%s", path[cut:], expr, allocator = a)
}

// Whether a value of the type holds nothing that names host memory: no
// pointer, slice, container, string, procedure, any or typeid at any depth.
type_plain :: proc(ti: ^runtime.Type_Info) -> bool {
	#partial switch v in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_Pointer, ^runtime.Type_Info_Multi_Pointer, ^runtime.Type_Info_Slice,
	     ^runtime.Type_Info_Dynamic_Array, ^runtime.Type_Info_Map, ^runtime.Type_Info_String,
	     ^runtime.Type_Info_Procedure, ^runtime.Type_Info_Any, ^runtime.Type_Info_Type_Id,
	     ^runtime.Type_Info_Soa_Pointer:
		return false
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< int(v.field_count) {
			if !type_plain(v.types[i]) {return false}
		}
	case ^runtime.Type_Info_Union:
		for t in v.variants {
			if !type_plain(t) {return false}
		}
	case ^runtime.Type_Info_Array: return type_plain(v.elem)
	case ^runtime.Type_Info_Enumerated_Array: return type_plain(v.elem)
	case ^runtime.Type_Info_Simd_Vector: return type_plain(v.elem)
	case ^runtime.Type_Info_Matrix: return type_plain(v.elem)
	case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array: return type_plain(v.elem)
	}
	return true
}

// Reserve the emulated heap, `heap` bytes (a power of two). Rollback scans
// the whole heap for written pages every frame, at a cost that grows with
// its size: keep it near what the console uses. Call before the console
// registers its state; afterwards set context.allocator and co_allocator to
// emu_allocator() for everything that is emulated state.
snap_init :: proc(heap: int) {
	assert(heap > 0 && heap & (heap - 1) == 0, "snapshot heap size not a power of two")
	host_allocator = context.allocator
	emu_heap_mem = snap_map(heap)
	mem.buddy_allocator_init(&emu_heap, emu_heap_mem, 64) // maps want cache-line alignment
	heap_sites_on = env("STATE_CENSUS") == "1"
	when !FLAT {
		snap_add_native(&snap_resume)
		snap_add_native(&co_stack_owner)
	}
}

// The emulated heap serves another thread from now on, besides the
// console's (ps2/dma/vu1_thread.odin).
emu_heap_share :: proc() {emu_shared = true}

@(private = "file")
emu_shared: bool
@(private = "file")
emu_lock: sync.Mutex

emu_allocator :: proc() -> runtime.Allocator {
	return {emu_alloc, &emu_heap}
}

// The buddy allocator's procedure, but a request the heap cannot serve is
// fatal: make and append drop a failed allocation quietly (nil, or the
// array left as it was), and the console's state would go on without what
// it asked for.
@(private = "file")
emu_alloc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	if emu_shared {sync.lock(&emu_lock)}
	defer if emu_shared {sync.unlock(&emu_lock)}
	b, err := mem.buddy_allocator_proc(data, mode, size, alignment, old, old_size, loc)
	if heap_sites_on && err == nil {heap_site_note(mode, raw_data(b), old, loc)}
	if err == .Out_Of_Memory {
		used := 0
		for k := emu_heap.head; k < emu_heap.tail; k = mem.buddy_block_next(k) {
			if !k.is_free {used += int(k.size)}
		}
		fmt.eprintfln("snapshot heap full: %d bytes asked at %v, %d of %d in use", size, loc, used, len(emu_heap_mem))
		panic("snapshot heap full")
	}
	return b, err
}

@(private = "file")
heap_site_note :: proc(mode: runtime.Allocator_Mode, p, old: rawptr, loc: runtime.Source_Code_Location) {
	context.allocator = host_allocator
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed: heap_sites[p] = loc
	case .Resize, .Resize_Non_Zeroed:
		delete_key(&heap_sites, old)
		if p != nil {heap_sites[p] = loc}
	case .Free: delete_key(&heap_sites, old)
	case .Free_All: clear(&heap_sites)
	}
}

when !FLAT {
	// Host main thread: run the console from coroutine `co` (made with
	// emu_allocator), serving snapshot requests. Never returns.
	snap_run :: proc(co: ^Coroutine) -> ! {
		snap_resume = co
		context.allocator = host_allocator // for snapshot buffers
		for {
			co_switch(snap_resume)
			snap_serve()
		}
	}
}

// From the console, at a frame boundary with snap_op set: hand the machine
// to snap_run for the operation. Under FLAT the console is on the host's
// main thread already: the operation is done here, and a Load or Rewind
// returns with the state it put back. The caller must keep nothing in host
// locals across this that the state holds (snap_check).
snap_yield :: proc() {
	when FLAT {
		if snap_check != nil {snap_check()}
		context.allocator = host_allocator // for snapshot buffers
		snap_serve()
	} else {
		snap_resume = co_current
		co_switch(&co_main_thread)
	}
}

// The requested operation. The caller has set the host's allocator.
@(private = "file")
snap_serve :: proc() {
	switch snap_op {
	case .None:
	case .Save: snap_save(snap_target)
	case .Load: snap_load(snap_target)
	case .Commit: rb_commit()
	case .Rewind: rb_rewind(rb_back)
	case .State_Save: state_save(state_path)
	case .State_Load:
		state_load(state_path)
		heap_trim()
	case .Host_Save: state_host_save()
	case .Host_Load: state_host_load()
	}
	snap_op = .None
}

@(private)
take :: proc(d: []u8, pos: ^int, n: int) -> []u8 {
	b := d[pos^:][:n]
	pos^ += n
	return b
}

// A snapshot's first byte: whether a FLAT build saved it. The two models
// keep different state at a snapshot point (under FLAT an idle can be owed,
// with the syscall's result still to come), so neither loads the other's.
@(private = "file")
SNAP_FLAT :: u8(1) when FLAT else u8(0)

@(private = "file")
snap_save :: proc(s: ^Snapshot) {
	snap_quiet()
	clear(&s.data)
	append(&s.data, SNAP_FLAT)
	put_regions(&s.data)
	for a in snap_areas {append(&s.data, ..a)}
	put_heap(&s.data)
	when !FLAT {co_stacks_put(&s.data)}
	for h in snap_hooks {h.save(s.id)}
}

@(private = "file")
snap_load :: proc(s: ^Snapshot) {
	snap_quiet()
	if len(s.data) == 0 || s.data[0] != SNAP_FLAT {
		model :: proc(flat: bool) -> string {return flat ? "a FLAT (wasm)" : "a native (coroutine)"}
		fatal("snapshot: saved by %s build, loaded by %s one; save states do not cross between them", model(!FLAT), model(FLAT))
	}
	pos := 1
	take_regions(s.data[:], &pos)
	for a in snap_areas {copy(a, take(s.data[:], &pos, len(a)))}
	take_heap(s.data[:], &pos)
	when !FLAT {co_stacks_take(s.data[:], &pos)}
	assert(pos == len(s.data), "snapshot: size mismatch")
	// The frames rollback holds belong to the run before the load. Netplay
	// never loads a state; if it ever does, net.odin behind() must bound its
	// wait by the frames held, not RB_FRAMES.
	rb.count = 0
	for h in snap_hooks {h.load(s.id)}
}

// The regions of this build's model (Snap_Model).
@(private)
put_regions :: proc(d: ^[dynamic]u8) {
	for r, i in snap_regions {
		if snap_region_info[i].model != .Flat {append(d, ..r)}
	}
}

@(private)
take_regions :: proc(d: []u8, pos: ^int) {
	for r, i in snap_regions {
		if snap_region_info[i].model != .Flat {copy(r, take(d, pos, len(r)))}
	}
}

// Heap blocks in address order: whole used blocks, free ones' headers.
@(private)
put_heap :: proc(d: ^[dynamic]u8) {
	h := &emu_heap
	for b := h.head; b < h.tail; b = mem.buddy_block_next(b) {
		n := b.is_free ? size_of(mem.Buddy_Block) : int(b.size)
		append(d, ..([^]u8)(b)[:n])
	}
}

// Each header is restored before its block is read, so the walk follows
// the saved layout.
@(private)
take_heap :: proc(d: []u8, pos: ^int) {
	h := &emu_heap
	for b := h.head; b < h.tail; b = mem.buddy_block_next(b) {
		hdr := take(d, pos, size_of(mem.Buddy_Block))
		copy(([^]u8)(b)[:len(hdr)], hdr)
		if !b.is_free {copy(([^]u8)(b)[len(hdr):b.size], take(d, pos, int(b.size) - len(hdr)))}
	}
}
