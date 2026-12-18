#+build !wasi
// GPU time per pass of a slot's submits, for ranking GPU work: with
// PS_GPU_TS=<n> set, hw_frame calls n to n+2 print it to stderr; with -1,
// every slot's total goes to gpu_census instead (common.odin).
// A timestamp closes each group of commands that share a barrier, each
// render pass, and each submit; a group's time is the gap since the timestamp
// before it, so ops that overlap on the GPU count against the last one to end.
// Off, each hook costs one test of gts.on.
package ps2_gs

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:time"
import vk "vendor:vulkan"
import "ps:core"

@(private)
GTS_CAP :: 1 << 16 // PROBE230 card 230 B0: was 4096; timestamps per slot between fence waits; later groups go unmeasured

@(private)
Gts_Kind :: enum u8 {Draw, Clut, Upload, Copy, Decode, Scan, Present, Other}

@(private)
Gts_Seg :: struct {
	verts: u32,
	kinds: bit_set[Gts_Kind; u8],
}

@(private)
gts: struct {
	on:      bool,
	want:    int, // first hw_frame call reported
	frame:   int, // hw_frame calls so far
	period:  f64, // ns per tick
	pool:    [GS_SLOTS]vk.QueryPool,
	n:       [GS_SLOTS]u32, // timestamps written in the slot since its fence wait
	seg:     [GS_SLOTS][GTS_CAP]Gts_Seg, // seg[i] ends at timestamp i
	frames:  [GS_SLOTS][2]int, // first and last hw_frame call whose commands the slot holds
	open:    Gts_Seg, // the group being recorded
	ticks:   [GTS_CAP]u64,
}

@(private)
gts_init :: proc() {
	v, ok := strconv.parse_int(core.env("GPU_TS"))
	if !ok {return}
	props: vk.PhysicalDeviceProperties
	vk.GetPhysicalDeviceProperties(core.vkc.phys, &props)
	gts.on, gts.want, gts.period = true, v, f64(props.limits.timestampPeriod)
	gpu_census.on = v == -1
	info := vk.QueryPoolCreateInfo {
		sType      = .QUERY_POOL_CREATE_INFO,
		queryType  = .TIMESTAMP,
		queryCount = GTS_CAP,
	}
	for &p in gts.pool {
		core.vk_check(vk.CreateQueryPool(core.vkc.device, &info, nil, &p), "vkCreateQueryPool")
	}
}

// After the slot's fence wait: report what it ran, then start it again.
@(private)
gts_begin :: proc(cmd: vk.CommandBuffer, slot: int) {
	if gts.n[slot] > 1 {gts_report(slot)}
	vk.CmdResetQueryPool(cmd, gts.pool[slot], 0, GTS_CAP)
	gts.n[slot] = 0
	gts.frames[slot] = {gts.frame, gts.frame}
	gts.open = {}
	gts_mark(cmd, slot)
}

// Close the open group with a timestamp once all before it has run.
@(private)
gts_mark :: proc(cmd: vk.CommandBuffer, slot: int) {
	i := gts.n[slot]
	if i == GTS_CAP {return}
	vk.CmdWriteTimestamp(cmd, {.BOTTOM_OF_PIPE}, gts.pool[slot], i)
	gts.seg[slot][i] = gts.open
	gts.n[slot] = i + 1
	gts.open = {}
}

@(private)
gts_kind :: proc(p: vk.Pipeline) -> Gts_Kind {
	if p == hw.upload {return .Upload}
	if p == hw.copy {return .Copy}
	if p == hw.decode {return .Decode}
	if p == hw.scan {return .Scan}
	return .Other
}

@(private)
gts_report :: proc(slot: int) {
	if gpu_census.on {
		gts_census(slot)
		return
	}
	f := gts.frames[slot]
	if f[1] < gts.want || f[0] >= gts.want + 3 {return}
	n := gts.n[slot]
	r := vk.GetQueryPoolResults(core.vkc.device, gts.pool[slot], 0, n, int(n) * 8, &gts.ticks[0], 8, {._64, .WAIT})
	if r != .SUCCESS {return}
	ms :: proc(t: []u64, i: u32) -> f64 {return f64(t[i] - t[i - 1]) * gts.period / 1e6}
	order: [GTS_CAP]u32
	by_kind: [Gts_Kind]f64
	verts: u64
	for i in 1 ..< n {
		order[i - 1] = i
		s := gts.seg[slot][i]
		verts += u64(s.verts)
		for k in Gts_Kind {
			if k in s.kinds {by_kind[k] += ms(gts.ticks[:], i); break} // a mixed group counts as its first kind
		}
	}
	total := f64(gts.ticks[n - 1] - gts.ticks[0]) * gts.period / 1e6
	fmt.eprintfln("gpu_ts frames %d-%d slot %d total_ms %.3f groups %d verts %d by_kind %v",
		f[0], f[1], slot, total, n - 1, verts, by_kind)
	top := order[:n - 1]
	slice.sort_by(top, proc(a, b: u32) -> bool {return gts.ticks[a] - gts.ticks[a - 1] > gts.ticks[b] - gts.ticks[b - 1]})
	for i in top[:min(len(top), 12)] {
		s := gts.seg[slot][i]
		fmt.eprintfln("gpu_ts   group %d ms %.3f %v verts %d", i, ms(gts.ticks[:], i), s.kinds, s.verts)
	}
}

// GPU_TS=-1: add the slot's time from its first timestamp to its last.
@(private)
gts_census :: proc(slot: int) {
	n := gts.n[slot]
	r := vk.GetQueryPoolResults(core.vkc.device, gts.pool[slot], 0, n, int(n) * 8, &gts.ticks[0], 8, {._64, .WAIT})
	if r != .SUCCESS {return}
	t := f64(gts.ticks[n - 1] - gts.ticks[0]) * gts.period / 1e6
	if n > 4096 {p230.ts_over += 1} // PROBE230
	p230.marks += u64(n)
	p230.groups += u64(n - 1)
	for i in 1 ..< n {
		k := 8
		for kk in Gts_Kind {if kk in gts.seg[slot][i].kinds {k = int(kk); break}}
		p230.kms[k] += f64(gts.ticks[i] - gts.ticks[i - 1]) * gts.period / 1e6
	}
	gpu_census.gpu_ms += t
	gpu_census.gpu_max = max(gpu_census.gpu_max, t)
	gpu_census.slots += 1
}

// The host's wait on a slot's fence, timed into *ns under GPU_TS=-1.
@(private)
gts_wait :: proc(fence: ^vk.Fence, ns: ^u64) {
	t := gpu_census.on ? time.tick_now() : {}
	vk.WaitForFences(core.vkc.device, 1, fence, true, max(u64))
	if gpu_census.on {ns^ += u64(time.tick_since(t))}
}
