#+build !wasi
#+build !wasm32
// The device's half of the compute GS (gsc.odin) on Vulkan 1.1, no feature
// asked for: local memory, a snapshot of it, the pictures and a few
// submissions' arenas are storage buffers, everything drawn is a compute
// dispatch, and each waits for the one before. Any failure, of the device or
// for want of memory, sets g.lost and leaves the caller to draw in software.
package ps2_gs

import "core:fmt"
import "core:hash/xxhash"
import "core:mem"
import "core:sync"
import "core:thread"
import "core:time"
import vk "vendor:vulkan"
import "ps:core"

@(private = "file")
RASTER8_SPV := #load("shaders/gsc/raster8.spv") // tiles of 8x8 pixels
@(private = "file")
RASTER16_SPV := #load("shaders/gsc/raster16.spv") // of 16x8
@(private = "file")
ONE_SPV := #load("shaders/gsc/one.spv") // serial and ordered
@(private = "file")
SETUP_SPV := #load("shaders/gsc/setup.spv")
@(private = "file")
BINS_SPV := #load("shaders/gsc/bins.spv")
@(private = "file")
MEM_SPV := #load("shaders/gsc/mem.spv")
@(private = "file")
PROBE_SPV := #load("shaders/gsc/probe.spv")

@(private = "file")
SLOTS :: 3 // submissions in flight at most
@(private = "file")
WARM :: 3 // a batch kind drawn this often gets a pipeline of its own
@(private = "file")
MAX_PIPES :: 512
@(private = "file")
WAIT :: u64(30 * time.Second) // a device this long over one submission is lost

// For tests: the submission from which the device counts as lost, 0 none.
@(private = "file")
LOSE :: #config(PS_GSC_LOSE, 0)

@(private = "file")
Buf :: struct {
	buf: vk.Buffer,
	mem: vk.DeviceMemory,
	ptr: [^]u32, // host-visible ones stay mapped
}

@(private = "file")
Slot :: struct {
	cmd:         vk.CommandBuffer,
	fence:       vk.Fence,
	arena, unis: Buf,
	heads:       Buf,
	set:         vk.DescriptorSet,
	busy:        bool, // atomic once the watcher runs, which clears it
	n:           u64, // its submission, counted from 1
	frame:       u64, // the frame it ends or is part of
}

@(private = "file")
Pipe :: struct {
	key:  Gsc_Key,
	pipe: vk.Pipeline, // 0 until compiled
	uses: u32,
}

// How a batch's pipeline is picked.
Gsc_Specialize :: enum {
	Async, // its own once compiled in the background, the generic one till then
	Sync, // its own, waiting for it: for tests
	Off, // the generic one
}

Gsc_Opts :: struct {
	specialize: Gsc_Specialize,
	soft:       bool, // the integer f32 arithmetic whatever the probe says
	cache:      string, // the file of gsc_file_read, "" none
	sure:       bool, // no check of the device's drawing (gsc_check)
}

@(private = "file")
gv: struct {
	opts:       Gsc_Opts,
	vram, snap: Buf,
	made:       Buf, // what the setup makes of a submission's triangles
	cells:      Buf, // the cells' lists
	screen:     Buf,
	back:       Buf, // readbacks
	layout:     vk.DescriptorSetLayout,
	pipe_layout: vk.PipelineLayout,
	pool:       vk.DescriptorPool,
	cache:      vk.PipelineCache,
	raster:     [2]vk.ShaderModule, // by .WIDE
	setup, bins: vk.Pipeline,
	fixed:      [Gsc_Pipe]vk.Pipeline,
	generic:    [2][2]vk.Pipeline, // raster, by .WIDE and .SNAP
	slots:      [SLOTS]Slot,
	at:         int, // the slot to submit next
	times:      vk.QueryPool,
	tick:       f64, // ns, 0 when the queue has no clock
	ended:      u64, // the last submission's end, on that clock
	pipes:      map[Gsc_Key]^Pipe,
	// The compiling thread's queue: pipes wait in it in order.
	compiler:   ^thread.Thread,
	jobs:       [dynamic]^Pipe,
	jobs_lock:  sync.Mutex,
	jobs_sema:  sync.Sema,
	quit:       bool,
	// The watching thread (gsc_watch): it waits for each submission in turn.
	watcher:    ^thread.Thread,
	watched:    int, // the slot it waits for
	sent_sema:  sync.Sema,
	unwatch:    bool,
	own:        int, // pipelines of their own to wait for (gsc_own), -1 as opts say
	print:      u64, // what the cache file is good for
	verdict:    Gsc_Verdict,
	saved:      int, // the cache's size when it was last written
	runs_back:  [dynamic][3]u32, // page, pages, where in `back`
}

// Submissions sent, and those the device has done as far as the watcher knows.
// gsc_tick moves when gsc_done does, or a frame's end (gsc_ahead_ended).
@(private)
gsc_sent, gsc_done: u64
@(private)
gsc_tick: sync.Futex

@(private)
gsc_bump :: proc() {
	sync.atomic_add(&gsc_tick, 1)
	sync.futex_broadcast(&gsc_tick)
}

// The nanoseconds the GPU worked on submissions known done, and how many.
gsc_gpu_ns, gsc_gpu_n: u64
// The nanoseconds spent waiting for the device.
gsc_wait_ns: u64
// Pipelines of their own compiled so far, and batches drawn with them.
gsc_compiled, gsc_special: int

@(private = "file")
buffer :: proc(size: int, usage: vk.BufferUsageFlags, want: vk.MemoryPropertyFlags) -> (b: Buf, ok: bool) {
	info := vk.BufferCreateInfo {
		sType = .BUFFER_CREATE_INFO,
		size  = vk.DeviceSize(size),
		usage = usage,
	}
	core.vk_ok(vk.CreateBuffer(core.vkc.device, &info, nil, &b.buf), "vkCreateBuffer") or_return
	req: vk.MemoryRequirements
	vk.GetBufferMemoryRequirements(core.vkc.device, b.buf, &req)
	alloc := vk.MemoryAllocateInfo {
		sType           = .MEMORY_ALLOCATE_INFO,
		allocationSize  = req.size,
		memoryTypeIndex = core.vk_mem_type(req.memoryTypeBits, want),
	}
	core.vk_ok(vk.AllocateMemory(core.vkc.device, &alloc, nil, &b.mem), "vkAllocateMemory") or_return
	core.vk_ok(vk.BindBufferMemory(core.vkc.device, b.buf, b.mem, 0), "vkBindBufferMemory") or_return
	if .HOST_VISIBLE in want {
		p: rawptr
		core.vk_ok(vk.MapMemory(core.vkc.device, b.mem, 0, vk.DeviceSize(size), {}, &p), "vkMapMemory") or_return
		b.ptr = ([^]u32)(p)
	}
	return b, true
}

@(private = "file")
buffer_drop :: proc(b: ^Buf) {
	if b.buf != 0 {vk.DestroyBuffer(core.vkc.device, b.buf, nil)}
	if b.mem != 0 {vk.FreeMemory(core.vkc.device, b.mem, nil)}
	b^ = {}
}

@(private = "file")
module :: proc(code: []u8) -> (m: vk.ShaderModule, ok: bool) {
	info := vk.ShaderModuleCreateInfo {
		sType    = .SHADER_MODULE_CREATE_INFO,
		codeSize = len(code),
		pCode    = ([^]u32)(raw_data(code)),
	}
	ok = core.vk_ok(vk.CreateShaderModule(core.vkc.device, &info, nil, &m), "vkCreateShaderModule")
	return
}

@(private = "file")
pipeline :: proc(m: vk.ShaderModule, entry: cstring, key: ^Gsc_Key = nil) -> (p: vk.Pipeline, ok: bool) {
	entries: [5]vk.SpecializationMapEntry
	for &e, i in entries {e = {u32(i), u32(i * 4), 4}}
	spec := vk.SpecializationInfo {
		mapEntryCount = 5,
		pMapEntries   = &entries[0],
		dataSize      = size_of(Gsc_Key),
		pData         = key,
	}
	info := vk.ComputePipelineCreateInfo {
		sType  = .COMPUTE_PIPELINE_CREATE_INFO,
		stage  = {sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.COMPUTE}, module = m, pName = entry, pSpecializationInfo = key != nil ? &spec : nil},
		layout = gv.pipe_layout,
	}
	ok = core.vk_ok(vk.CreateComputePipelines(core.vkc.device, gv.cache, 1, &info, nil, &p), "vkCreateComputePipelines")
	return
}

// Opens Vulkan and makes the GS on it, local memory zero; nil, reported,
// when there is no device that will do or its arithmetic is not the GS's,
// with nothing left made.
gsc_open :: proc(opts: Gsc_Opts) -> ^Gsc {
	if !core.vk_instance({}) {return nil}
	// The least a device may have: raster's workgroup is 128 pixels at most.
	if !core.vk_compute_device(128, 16 << 10) {return nil}
	gv.opts = opts
	gv.own = -1
	g := gsc_make()
	g.submit, g.readback = submit, readback
	g.soft = opts.soft
	gv.print = fingerprint()
	f := gsc_file_read(opts.cache, gv.print)
	gv.verdict = f.verdict
	if !opts.sure && (f.verdict == .Wrong || f.tries >= TRIES) {
		fmt.eprintln("gsc: this device failed the check before")
		gsc_close(g)
		return nil
	}
	check := !opts.sure && f.verdict != .Right
	if check {gsc_file_write(opts.cache, gv.print, {.Unknown, f.tries + 1, f.data})}
	ok := make_all(f.data) && probe(g) && generics(g)
	if ok && check {
		ok = gsc_check(g)
		gv.verdict = ok ? .Right : .Wrong
	}
	if ok || (check && !g.lost) {save()}
	if !ok {
		gv.saved = max(int)
		gsc_close(g)
		return nil
	}
	if opts.specialize == .Async {gv.compiler = thread.create_and_start(compile, context)}
	return g
}

// Starts of a check that never ended before the device is given up.
@(private = "file")
TRIES :: 3

// The device, its driver and the shaders: what a check's result and the
// driver's pipelines hold for.
@(private = "file")
fingerprint :: proc() -> u64 {
	p: vk.PhysicalDeviceProperties
	vk.GetPhysicalDeviceProperties(core.vkc.phys, &p)
	k := struct #packed {
		vendor, device, driver, api, version: u32,
		uuid:                                 [16]u8,
		code:                                 [7]u64,
	}{p.vendorID, p.deviceID, p.driverVersion, p.apiVersion, GSC_CHECK_VERSION, p.pipelineCacheUUID,
		{}}
	for c, i in ([7][]u8{RASTER8_SPV, RASTER16_SPV, ONE_SPV, SETUP_SPV, BINS_SPV, MEM_SPV, PROBE_SPV}) {k.code[i] = xxhash.XXH3_64_default(c)}
	return xxhash.XXH3_64_default(mem.ptr_to_bytes(&k))
}

// Keeps the check's result and the driver's pipelines, when there are more
// than the file has.
@(private = "file")
save :: proc() {
	if gv.opts.cache == "" || gv.cache == 0 {return}
	n: int
	if vk.GetPipelineCacheData(core.vkc.device, gv.cache, &n, nil) != .SUCCESS || n <= gv.saved {return}
	b := make([]u8, n)
	defer delete(b)
	if vk.GetPipelineCacheData(core.vkc.device, gv.cache, &n, raw_data(b)) != .SUCCESS {return}
	gv.saved = n
	gsc_file_write(gv.opts.cache, gv.print, {gv.verdict, 0, b[:n]})
}

// The next n pipelines a batch wants are its own, waited for, whatever the
// options say, and none after them; -1: as they say.
@(private)
gsc_own :: proc(n: int) {gv.own = n}

// Frees all gsc_open made.
gsc_close :: proc(g: ^Gsc) {
	if gv.compiler != nil {
		sync.atomic_store(&gv.quit, true)
		sync.sema_post(&gv.jobs_sema)
		thread.join(gv.compiler)
		thread.destroy(gv.compiler)
	}
	d := core.vkc.device
	vk.DeviceWaitIdle(d)
	if gv.watcher != nil {
		sync.atomic_store(&gv.unwatch, true)
		sync.sema_post(&gv.sent_sema)
		thread.join(gv.watcher)
		thread.destroy(gv.watcher)
	}
	save()
	for _, p in gv.pipes {
		if p.pipe != 0 {vk.DestroyPipeline(d, p.pipe, nil)}
		free(p)
	}
	delete(gv.pipes)
	delete(gv.jobs)
	delete(gv.runs_back)
	for p in gv.fixed {if p != 0 {vk.DestroyPipeline(d, p, nil)}}
	for w in gv.generic {for p in w {if p != 0 {vk.DestroyPipeline(d, p, nil)}}}
	for p in ([2]vk.Pipeline{gv.setup, gv.bins}) {if p != 0 {vk.DestroyPipeline(d, p, nil)}}
	for &s in gv.slots {
		if s.fence != 0 {vk.DestroyFence(d, s.fence, nil)}
		buffer_drop(&s.arena)
		buffer_drop(&s.unis)
		buffer_drop(&s.heads)
	}
	for b in ([]^Buf{&gv.vram, &gv.snap, &gv.made, &gv.cells, &gv.screen, &gv.back}) {buffer_drop(b)}
	for m in gv.raster {if m != 0 {vk.DestroyShaderModule(d, m, nil)}}
	if gv.times != 0 {vk.DestroyQueryPool(d, gv.times, nil)}
	if gv.cache != 0 {vk.DestroyPipelineCache(d, gv.cache, nil)}
	if gv.pool != 0 {vk.DestroyDescriptorPool(d, gv.pool, nil)}
	if gv.pipe_layout != 0 {vk.DestroyPipelineLayout(d, gv.pipe_layout, nil)}
	if gv.layout != 0 {vk.DestroyDescriptorSetLayout(d, gv.layout, nil)}
	gv = {}
	core.vk_release()
	gsc_free(g)
}

@(private = "file")
make_all :: proc(cache: []u8) -> bool {
	d := core.vkc.device
	HOST :: vk.MemoryPropertyFlags{.HOST_VISIBLE, .HOST_COHERENT}
	gv.vram = buffer(VRAM_WORDS * 4, {.STORAGE_BUFFER, .TRANSFER_SRC, .TRANSFER_DST}, {.DEVICE_LOCAL}) or_return
	gv.snap = buffer(VRAM_WORDS * 4, {.STORAGE_BUFFER, .TRANSFER_DST}, {.DEVICE_LOCAL}) or_return
	gv.made = buffer(GSC_TRIS * TRI_WORDS * 4, {.STORAGE_BUFFER}, {.DEVICE_LOCAL}) or_return
	gv.cells = buffer(GSC_CELL_WORDS * 4, {.STORAGE_BUFFER}, {.DEVICE_LOCAL}) or_return
	gv.screen = buffer(DISP_W * DISP_H * 4 * GSC_PICS, {.STORAGE_BUFFER}, HOST + {.HOST_CACHED}) or_return
	gv.back = buffer(VRAM_WORDS * 4, {.TRANSFER_DST}, HOST + {.HOST_CACHED}) or_return

	props: vk.PhysicalDeviceProperties
	vk.GetPhysicalDeviceProperties(core.vkc.phys, &props)
	binds: [8]vk.DescriptorSetLayoutBinding
	if props.limits.maxPerStageDescriptorStorageBuffers < len(binds) - 1 {
		fmt.eprintln("gsc: this device binds only", props.limits.maxPerStageDescriptorStorageBuffers, "storage buffers")
		return false
	}
	for &b, i in binds {
		b = {binding = u32(i), descriptorType = i == 2 ? .UNIFORM_BUFFER_DYNAMIC : .STORAGE_BUFFER, descriptorCount = 1, stageFlags = {.COMPUTE}}
	}
	linfo := vk.DescriptorSetLayoutCreateInfo {
		sType        = .DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
		bindingCount = len(binds),
		pBindings    = &binds[0],
	}
	core.vk_ok(vk.CreateDescriptorSetLayout(d, &linfo, nil, &gv.layout), "vkCreateDescriptorSetLayout") or_return
	pinfo := vk.PipelineLayoutCreateInfo {
		sType          = .PIPELINE_LAYOUT_CREATE_INFO,
		setLayoutCount = 1,
		pSetLayouts    = &gv.layout,
	}
	core.vk_ok(vk.CreatePipelineLayout(d, &pinfo, nil, &gv.pipe_layout), "vkCreatePipelineLayout") or_return
	sizes := [2]vk.DescriptorPoolSize{{.STORAGE_BUFFER, 7 * SLOTS}, {.UNIFORM_BUFFER_DYNAMIC, SLOTS}}
	dinfo := vk.DescriptorPoolCreateInfo {
		sType         = .DESCRIPTOR_POOL_CREATE_INFO,
		maxSets       = SLOTS,
		poolSizeCount = 2,
		pPoolSizes    = &sizes[0],
	}
	core.vk_ok(vk.CreateDescriptorPool(d, &dinfo, nil, &gv.pool), "vkCreateDescriptorPool") or_return
	cinfo := vk.PipelineCacheCreateInfo {
		sType           = .PIPELINE_CACHE_CREATE_INFO,
		initialDataSize = len(cache),
		pInitialData    = raw_data(cache),
	}
	core.vk_ok(vk.CreatePipelineCache(d, &cinfo, nil, &gv.cache), "vkCreatePipelineCache") or_return

	for &s in gv.slots {
		s.arena = buffer(GSC_ARENA * 4, {.STORAGE_BUFFER}, HOST) or_return
		s.unis = buffer((GSC_UNIFORMS + 1) * GSC_UNIFORM_WORDS * 4, {.UNIFORM_BUFFER}, HOST) or_return
		s.heads = buffer(GSC_TRIS * GSC_HEAD_WORDS * 4, {.STORAGE_BUFFER}, HOST) or_return
		alloc := vk.CommandBufferAllocateInfo {
			sType              = .COMMAND_BUFFER_ALLOCATE_INFO,
			commandPool        = core.vkc.pool,
			level              = .PRIMARY,
			commandBufferCount = 1,
		}
		core.vk_ok(vk.AllocateCommandBuffers(d, &alloc, &s.cmd), "vkAllocateCommandBuffers") or_return
		finfo := vk.FenceCreateInfo {
			sType = .FENCE_CREATE_INFO,
		}
		core.vk_ok(vk.CreateFence(d, &finfo, nil, &s.fence), "vkCreateFence") or_return
		sinfo := vk.DescriptorSetAllocateInfo {
			sType              = .DESCRIPTOR_SET_ALLOCATE_INFO,
			descriptorPool     = gv.pool,
			descriptorSetCount = 1,
			pSetLayouts        = &gv.layout,
		}
		core.vk_ok(vk.AllocateDescriptorSets(d, &sinfo, &s.set), "vkAllocateDescriptorSets") or_return
		bufs := [8]vk.DescriptorBufferInfo {
			{gv.vram.buf, 0, vk.DeviceSize(vk.WHOLE_SIZE)},
			{s.arena.buf, 0, vk.DeviceSize(vk.WHOLE_SIZE)},
			{s.unis.buf, 0, 96},
			{gv.screen.buf, 0, vk.DeviceSize(vk.WHOLE_SIZE)},
			{gv.snap.buf, 0, vk.DeviceSize(vk.WHOLE_SIZE)},
			{gv.made.buf, 0, vk.DeviceSize(vk.WHOLE_SIZE)},
			{s.heads.buf, 0, vk.DeviceSize(vk.WHOLE_SIZE)},
			{gv.cells.buf, 0, vk.DeviceSize(vk.WHOLE_SIZE)},
		}
		writes: [8]vk.WriteDescriptorSet
		for &w, i in writes {
			w = {
				sType           = .WRITE_DESCRIPTOR_SET,
				dstSet          = s.set,
				dstBinding      = u32(i),
				descriptorCount = 1,
				descriptorType  = binds[i].descriptorType,
				pBufferInfo     = &bufs[i],
			}
		}
		vk.UpdateDescriptorSets(d, len(writes), &writes[0], 0, nil)
	}

	n: u32
	vk.GetPhysicalDeviceQueueFamilyProperties(core.vkc.phys, &n, nil)
	qs := make([]vk.QueueFamilyProperties, n, context.temp_allocator)
	vk.GetPhysicalDeviceQueueFamilyProperties(core.vkc.phys, &n, raw_data(qs))
	if qs[core.vkc.family].timestampValidBits == 64 {
		qinfo := vk.QueryPoolCreateInfo {
			sType      = .QUERY_POOL_CREATE_INFO,
			queryType  = .TIMESTAMP,
			queryCount = SLOTS * 2,
		}
		if vk.CreateQueryPool(d, &qinfo, nil, &gv.times) == .SUCCESS {gv.tick = f64(props.limits.timestampPeriod)}
	}

	m := module(MEM_SPV) or_return
	defer vk.DestroyShaderModule(d, m, nil)
	gv.fixed[.Upload] = pipeline(m, "upload") or_return
	gv.fixed[.Copy] = pipeline(m, "copy") or_return
	gv.fixed[.Scanout] = pipeline(m, "scanout") or_return
	gv.raster[0] = module(RASTER8_SPV) or_return
	gv.raster[1] = module(RASTER16_SPV) or_return
	t := module(SETUP_SPV) or_return
	defer vk.DestroyShaderModule(d, t, nil)
	gv.setup = pipeline(t, "setup") or_return
	return true
}

@(private = "file")
generic_key :: proc(g: ^Gsc, snap: bool) -> Gsc_Key {
	f := u32(1) << u32(Gsc_Flag.GENERIC) | 1 << u32(Gsc_Flag.BIGTRI) | 1 << u32(Gsc_Flag.HAS_TRI)
	return {0, 0, max(u32), max(u32), f | u32(snap) << u32(Gsc_Flag.SNAP) | u32(g.soft) << u32(Gsc_Flag.SOFT)}
}

@(private = "file")
generics :: proc(g: ^Gsc) -> bool {
	for m, wide in gv.raster {
		for &p, snap in gv.generic[wide] {
			k := generic_key(g, snap == 1)
			p = pipeline(m, "raster", &k) or_return
		}
	}
	m := module(ONE_SPV) or_return
	defer vk.DestroyShaderModule(core.vkc.device, m, nil)
	b := module(BINS_SPV) or_return
	defer vk.DestroyShaderModule(core.vkc.device, b, nil)
	k := generic_key(g, false)
	gv.bins = pipeline(b, "bins", &k) or_return
	gv.fixed[.Serial] = pipeline(m, "serial", &k) or_return
	k = generic_key(g, true)
	k.flags |= 1 << u32(Gsc_Flag.ORDERED)
	gv.fixed[.Ordered] = pipeline(m, "ordered", &k) or_return
	// Local memory starts as the producer's shadow does: zero.
	gsc_fill(g, nil)
	return !g.lost
}

// Checks the device's f32 products, sums and the corrected quotient against
// this CPU's. Any difference turns the integer versions on; those failing
// too leaves nothing that draws what the software GS does.
@(private = "file")
probe :: proc(g: ^Gsc) -> bool {
	N :: 4096
	m := module(PROBE_SPV) or_return
	defer vk.DestroyShaderModule(core.vkc.device, m, nil)
	p := pipeline(m, "probe") or_return
	defer vk.DestroyPipeline(core.vkc.device, p, nil)
	seed := u32(0x12345678)
	rnd :: proc(s: ^u32) -> u32 {
		s^ ~= s^ << 13
		s^ ~= s^ >> 17
		s^ ~= s^ << 5
		return s^
	}
	for i in 0 ..< N * 3 {
		// Magnitudes from 2^-16 to 2^15, a quarter of them few-bit numbers.
		a := rnd(&seed) & 0x807fffff
		a |= (111 + rnd(&seed) % 32) << 23
		if rnd(&seed) % 4 == 0 {a &= 0xfff80000}
		g.words[i] = a
	}
	g.at = N * 3
	gv.fixed[.Raster] = p // no batch is drawn yet
	gsc_dispatch(g, .Raster, N / 64, 1, 0, N)
	want := make([][3]f32, N, context.temp_allocator)
	for &w, i in want {for k in 0 ..< 3 {w[k] = transmute(f32)g.words[i * 3 + k]}}
	gsc_submit(g)
	gv.fixed[.Raster] = 0
	if g.lost || !wait_all(g) {return false}
	bad: [8]int
	for w, i in want {
		a, b, c := w[0], w[1], w[2]
		q := a * b
		d := a - b
		fl := f32(i32(d))
		if fl > d {fl -= 1}
		for v, k in ([8]f32{q, a + c, a / b, q + c, q, a + c, fl, q + c}) {
			bad[k] += int(transmute(u32)v != gv.screen.ptr[i * 8 + k])
		}
	}
	hard := bad[0] + bad[1] + bad[3]
	if hard != 0 {g.soft = true}
	if hard != 0 || bad[2] + bad[6] != 0 {fmt.eprintln("gsc: of", N, "sums done wrong by this device:", bad)}
	return bad[2] + bad[6] + (g.soft ? bad[4] + bad[5] + bad[7] : 0) == 0
}

// Puts w, or zero, in all of local memory.
gsc_fill :: proc(g: ^Gsc, w: []u32) {
	if g.lost || !wait_all(g) {return}
	s := &gv.slots[0]
	if !begin(g, s) {return}
	if w == nil {
		vk.CmdFillBuffer(s.cmd, gv.vram.buf, 0, vk.DeviceSize(vk.WHOLE_SIZE), 0)
	} else {
		for at := 0; at < len(w); at += 16384 {
			vk.CmdUpdateBuffer(s.cmd, gv.vram.buf, vk.DeviceSize(at * 4), vk.DeviceSize(min(len(w) - at, 16384) * 4), raw_data(w[at:]))
		}
	}
	end(g, s)
	wait_all(g)
}

// ------------------------------------------------------------ submissions

@(private = "file")
fail :: proc(g: ^Gsc, r: vk.Result, what: string) -> bool {
	if r == .SUCCESS {return true}
	if !g.lost {fmt.eprintln("gsc: the device is lost:", what, r)}
	g.lost = true
	return false
}

@(private = "file")
barrier :: proc(cmd: vk.CommandBuffer, from, to: vk.PipelineStageFlags, wrote, uses: vk.AccessFlags) {
	mb := vk.MemoryBarrier {
		sType         = .MEMORY_BARRIER,
		srcAccessMask = wrote,
		dstAccessMask = uses,
	}
	vk.CmdPipelineBarrier(cmd, from, to, {}, 1, &mb, 0, nil, 0, nil)
}

// Learns what a finished slot has to say; false when it is not finished.
@(private = "file")
done :: proc(g: ^Gsc, s: ^Slot, patience: u64) -> bool {
	if !sync.atomic_load(&s.busy) {return true}
	t0 := time.tick_now()
	defer gsc_wait_ns += u64(time.tick_since(t0))
	if gv.watcher != nil {
		for sync.atomic_load(&s.busy) {
			if g.lost || patience == 0 {return false}
			v := sync.atomic_load(&gsc_tick)
			if sync.atomic_load(&s.busy) {sync.futex_wait_with_timeout(&gsc_tick, u32(v), 100 * time.Millisecond)}
		}
		return true
	}
	return fence(g, s, patience)
}

@(private = "file")
fence :: proc(g: ^Gsc, s: ^Slot, patience: u64) -> bool {
	r := vk.WaitForFences(core.vkc.device, 1, &s.fence, true, patience)
	if r == .TIMEOUT && patience == 0 {return false}
	if !fail(g, r, "vkWaitForFences") {return false}
	defer {
		sync.atomic_store(&gsc_done, s.n)
		sync.atomic_store(&s.busy, false)
	}
	if gv.times != 0 {
		t: [2]u64
		i := u32(uintptr(s) - uintptr(&gv.slots[0])) / size_of(Slot) * 2
		if vk.GetQueryPoolResults(core.vkc.device, gv.times, i, 2, size_of(t), &t, 8, {._64}) == .SUCCESS {
			// One that was sent while another ran starts its clock at once:
			// that time is the other's.
			from := max(t[0], gv.ended)
			gv.ended = max(gv.ended, t[1])
			sync.atomic_add(&gsc_gpu_ns, u64(f64(t[1] - min(from, t[1])) * gv.tick))
			sync.atomic_add(&gsc_gpu_n, 1)
		}
	}
	return true
}

// From now on a thread of its own waits for the submissions, in order, so that
// any other learns of one the moment it is done (gsc_tick), whatever the one
// that sends them is at.
@(private)
gsc_watch :: proc(g: ^Gsc) -> bool {
	if !wait_all(g) {return false}
	gv.watched = gv.at
	gv.watcher = thread.create_and_start_with_poly_data(g, proc(g: ^Gsc) {
		for ;; gv.watched = (gv.watched + 1) % SLOTS {
			sync.sema_wait(&gv.sent_sema)
			if sync.atomic_load(&gv.unwatch) {return}
			ok := fence(g, &gv.slots[gv.watched], WAIT)
			gsc_bump()
			if !ok {return}
		}
	}, context)
	return gv.watcher != nil
}

@(private = "file")
wait_all :: proc(g: ^Gsc) -> bool {
	for i in 0 ..< SLOTS {done(g, &gv.slots[(gv.at + i) % SLOTS], WAIT) or_return}
	return !g.lost
}

@(private = "file")
begin :: proc(g: ^Gsc, s: ^Slot) -> bool {
	fail(g, vk.ResetFences(core.vkc.device, 1, &s.fence), "vkResetFences") or_return
	info := vk.CommandBufferBeginInfo {
		sType = .COMMAND_BUFFER_BEGIN_INFO,
		flags = {.ONE_TIME_SUBMIT},
	}
	fail(g, vk.BeginCommandBuffer(s.cmd, &info), "vkBeginCommandBuffer") or_return
	if gv.times != 0 {
		i := u32(uintptr(s) - uintptr(&gv.slots[0])) / size_of(Slot) * 2
		vk.CmdResetQueryPool(s.cmd, gv.times, i, 2)
		vk.CmdWriteTimestamp(s.cmd, {.TOP_OF_PIPE}, gv.times, i)
	}
	return true
}

@(private = "file")
end :: proc(g: ^Gsc, s: ^Slot) -> bool {
	barrier(s.cmd, {.COMPUTE_SHADER, .TRANSFER}, {.HOST, .COMPUTE_SHADER, .TRANSFER}, {.SHADER_WRITE, .TRANSFER_WRITE}, {.HOST_READ, .SHADER_READ, .SHADER_WRITE, .TRANSFER_READ, .TRANSFER_WRITE})
	if gv.times != 0 {
		i := u32(uintptr(s) - uintptr(&gv.slots[0])) / size_of(Slot) * 2
		vk.CmdWriteTimestamp(s.cmd, {.BOTTOM_OF_PIPE}, gv.times, i + 1)
	}
	fail(g, vk.EndCommandBuffer(s.cmd), "vkEndCommandBuffer") or_return
	info := vk.SubmitInfo {
		sType              = .SUBMIT_INFO,
		commandBufferCount = 1,
		pCommandBuffers    = &s.cmd,
	}
	fail(g, vk.QueueSubmit(core.vkc.queue, 1, &info, s.fence), "vkQueueSubmit") or_return
	gsc_sent += 1
	s.n = gsc_sent
	sync.atomic_store(&s.busy, true)
	if gv.watcher != nil {sync.sema_post(&gv.sent_sema)}
	return true
}

@(private = "file")
submit :: proc(g: ^Gsc) {
	if g.lost {return}
	s := &gv.slots[gv.at]
	if !done(g, s, WAIT) {return}
	mem.copy_non_overlapping(s.arena.ptr, raw_data(g.words), int(g.at) * 4)
	mem.copy_non_overlapping(s.unis.ptr, raw_data(g.uniforms), int(g.n_uniform) * GSC_UNIFORM_WORDS * 4)
	when LOSE > 0 {if g.stats.submits >= LOSE && !fail(g, .ERROR_DEVICE_LOST, "PS_GSC_LOSE") {return}}
	if !begin(g, s) {return}
	last: vk.Pipeline
	copied := false
	tris := g.n_tri - g.tri_sent
	if tris > 0 { // needs no pixels, so it runs ahead of everything
		mem.copy_non_overlapping(s.heads.ptr, &g.heads[g.tri_sent * GSC_HEAD_WORDS], int(tris) * GSC_HEAD_WORDS * 4)
		vk.CmdBindPipeline(s.cmd, .COMPUTE, gv.setup)
		off := (g.n_uniform - 1) * GSC_UNIFORM_WORDS * 4
		vk.CmdBindDescriptorSets(s.cmd, .COMPUTE, gv.pipe_layout, 0, 1, &s.set, 1, &off)
		vk.CmdDispatch(s.cmd, (tris + 63) / 64, 1, 1)
	}
	if len(g.bins) > 0 { // nor do these, but the triangles
		if tris > 0 {barrier(s.cmd, {.COMPUTE_SHADER}, {.COMPUTE_SHADER}, {.SHADER_WRITE}, {.SHADER_READ})}
		vk.CmdBindPipeline(s.cmd, .COMPUTE, gv.bins)
		for b in g.bins {
			off := b[0] * GSC_UNIFORM_WORDS * 4
			vk.CmdBindDescriptorSets(s.cmd, .COMPUTE, gv.pipe_layout, 0, 1, &s.set, 1, &off)
			vk.CmdDispatch(s.cmd, b[1], 1, 1)
		}
	}
	ahead := tris > 0 || len(g.bins) > 0
	for &c, i in g.cmds {
		if c.pipe == .Pages {
			if i > 0 || ahead {barrier(s.cmd, {.COMPUTE_SHADER, .TRANSFER}, {.TRANSFER}, {.SHADER_WRITE, .TRANSFER_WRITE}, {.TRANSFER_READ, .TRANSFER_WRITE})}
			for r in g.runs[c.x:][:c.y] {
				at := vk.BufferCopy{vk.DeviceSize(r[0]) * 8192, vk.DeviceSize(r[0]) * 8192, vk.DeviceSize(r[1]) * 8192}
				vk.CmdCopyBuffer(s.cmd, gv.vram.buf, gv.snap.buf, 1, &at)
			}
			copied = true
			continue
		}
		if i > 0 || ahead {
			barrier(s.cmd, copied ? {.COMPUTE_SHADER, .TRANSFER} : {.COMPUTE_SHADER}, {.COMPUTE_SHADER}, copied ? {.SHADER_WRITE, .TRANSFER_WRITE} : {.SHADER_WRITE}, {.SHADER_READ, .SHADER_WRITE})
			copied = false
		}
		p := gv.fixed[c.pipe]
		if c.pipe == .Raster && p == 0 {p = pick(g, &c.key)}
		if p != last {
			vk.CmdBindPipeline(s.cmd, .COMPUTE, p)
			last = p
		}
		off := c.uniform * GSC_UNIFORM_WORDS * 4
		vk.CmdBindDescriptorSets(s.cmd, .COMPUTE, gv.pipe_layout, 0, 1, &s.set, 1, &off)
		vk.CmdDispatch(s.cmd, c.x, c.y, 1)
	}
	if len(gv.runs_back) > 0 {
		barrier(s.cmd, {.COMPUTE_SHADER}, {.TRANSFER}, {.SHADER_WRITE}, {.TRANSFER_READ})
		for r in gv.runs_back {
			at := vk.BufferCopy{vk.DeviceSize(r[0]) * 8192, vk.DeviceSize(r[2]) * 8192, vk.DeviceSize(r[1]) * 8192}
			vk.CmdCopyBuffer(s.cmd, gv.vram.buf, gv.back.buf, 1, &at)
		}
	}
	s.frame = g.frames + 1
	if end(g, s) {gv.at = (gv.at + 1) % SLOTS}
}

// Sends what is recorded and brings the pages of a bitmap into shadow.
@(private = "file")
readback :: proc(g: ^Gsc, pages: [^]u32, shadow: []u32) {
	clear(&gv.runs_back)
	n := u32(0)
	for p in u32(0) ..< PAGES {
		if pages[p >> 5] >> (p & 31) & 1 == 0 {continue}
		if l := len(gv.runs_back); l > 0 && gv.runs_back[l - 1][0] + gv.runs_back[l - 1][1] == p {
			gv.runs_back[l - 1][1] += 1
		} else {
			append(&gv.runs_back, [3]u32{p, 1, n})
		}
		n += 1
	}
	if n > 0 && len(g.cmds) == 0 {append(&g.cmds, Gsc_Cmd{pipe = .Pages})} // no pages: something to submit
	gsc_submit(g)
	if n > 0 && !g.lost && wait_all(g) {
		for r in gv.runs_back {mem.copy(&shadow[r[0] * 2048], &gv.back.ptr[r[2] * 2048], int(r[1]) * 8192)}
	}
	clear(&gv.runs_back)
}

// Waits until the picture `behind` frames before the last is drawn, for
// `patience` ns; false when it is not or the device is lost.
gsc_drawn :: proc(g: ^Gsc, behind: u64, patience := WAIT) -> bool {
	for i in 0 ..< SLOTS {
		s := &gv.slots[(gv.at + i) % SLOTS]
		if s.frame + behind <= g.frames {done(g, s, patience) or_return}
	}
	return !g.lost
}

// Waits for everything submitted; false when the device is lost.
gsc_finish :: proc(g: ^Gsc) -> bool {
	gsc_submit(g)
	return wait_all(g)
}

// Picture i's words, DISP_W a row. Good once what drew it is done.
gsc_picture :: proc(i: u32) -> []u32 {
	return gv.screen.ptr[i * DISP_W * DISP_H:][:DISP_W * DISP_H]
}

// -------------------------------------------------------------- pipelines

// The batch's pipeline: its own when compiled, else the generic one.
@(private = "file")
pick :: proc(g: ^Gsc, k: ^Gsc_Key) -> vk.Pipeline {
	general := gv.generic[k.flags >> u32(Gsc_Flag.WIDE) & 1][k.flags >> u32(Gsc_Flag.SNAP) & 1]
	if gv.opts.specialize == .Off || gv.own == 0 {return general}
	e, ok := gv.pipes[k^]
	if !ok {
		if len(gv.pipes) >= MAX_PIPES && gv.opts.specialize != .Sync {return general}
		e = new(Pipe)
		e.key = k^
		gv.pipes[k^] = e
	}
	e.uses += 1
	if p := sync.atomic_load(&e.pipe); p != 0 {
		gsc_special += 1
		return p
	}
	if gv.opts.specialize == .Sync || gv.own > 0 {
		if gv.own > 0 {gv.own -= 1}
		p, made := pipeline(gv.raster[e.key.flags >> u32(Gsc_Flag.WIDE) & 1], "raster", &e.key)
		if !made {return general}
		e.pipe = p
		gsc_compiled += 1
		gsc_special += 1
		return p
	}
	if e.uses == WARM {
		sync.lock(&gv.jobs_lock)
		append(&gv.jobs, e)
		sync.unlock(&gv.jobs_lock)
		sync.sema_post(&gv.jobs_sema)
	}
	return general
}

// The compiling thread.
@(private = "file")
compile :: proc() {
	for {
		sync.sema_wait(&gv.jobs_sema)
		if sync.atomic_load(&gv.quit) {return}
		sync.lock(&gv.jobs_lock)
		e := pop_front(&gv.jobs)
		sync.unlock(&gv.jobs_lock)
		if p, ok := pipeline(gv.raster[e.key.flags >> u32(Gsc_Flag.WIDE) & 1], "raster", &e.key); ok {
			sync.atomic_store(&e.pipe, p)
			gsc_compiled += 1
		}
		sync.lock(&gv.jobs_lock)
		rest := len(gv.jobs)
		sync.unlock(&gv.jobs_lock)
		if rest == 0 {save()}
	}
}
