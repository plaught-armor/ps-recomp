// The SIF link to the IOP, emulated at the sifcmd packet level.
//
// There is no IOP processor: DMA the EE sends to the IOP lands in IOP
// memory (iop_mem), command packets addressed to the IOP's command buffer
// are handled here, and replies are written into the EE's receive buffer
// followed by a SIF0 DMAC interrupt, exactly as the real IOP's sifcmd would
// deliver them.
// RPC servers (loadfile, file I/O, CD, pad, ...) are implemented in Odin.
package ps2_iop

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "ps:core"
import "ps:core/disc"
import cpu "../cpu"
import mem "../mem"
import r3000 "ps:psx/cpu"

IOP_RAM_SIZE :: 2 << 20 // the IOP's RAM, what IOP code sees
IOP_SPACE :: 8 << 20 // IOP addresses the SIF reaches: RAM, then the HLE's own area
IOP_CMDBUF :: 0x0001f000 // where the IOP receives command packets
IOP_SERVERS :: IOP_RAM_SIZE // fake server descriptors and receive buffers, 0x10000 each

SIF_CMD_CHANGE_SADDR :: 0x80000000
SIF_CMD_SET_SREG :: 0x80000001
SIF_CMD_INIT_CMD :: 0x80000002
SIF_CMD_RESET :: 0x80000003
SIF_CMD_IOP_INTR :: 0x80000004 // see sif_command
SIF_CMD_RPC_END :: 0x80000008
SIF_CMD_RPC_BIND :: 0x80000009
SIF_CMD_RPC_CALL :: 0x8000000a
SIF_CMD_RPC_RDATA :: 0x8000000c

SIF_STAT_SIFINIT :: 0x10000
SIF_STAT_CMDINIT :: 0x20000
SIF_STAT_BOOTEND :: 0x40000

iop_ram: []u8 // the IOP CPU's RAM (iop_cpu.odin)

// IOP addresses IOP_RAM_SIZE up to IOP_SPACE are a mirror of RAM on retail.
// Here they hold the HLE's own memory instead: fake server descriptors and
// their receive buffers, and fmod's heap. The EE DMAs into them like into
// RAM. IOP code that read a mirror address through iop_mem would get this
// HLE data, not RAM, so no IOP code may be handed one, and an IOP CPU must
// wrap its own loads and stores to IOP_RAM_SIZE rather than use iop_mem.
iop_hle: []u8

// Host directory holding the disc's files; `cdrom0:\X;1` opens disc_dir/X.
// After disc_image_open, the disc image is read in its place.
disc_dir := "."

// An RPC server: gets the function number and the request in the server's
// buffer, writes its reply into the same buffer.
Rpc_Server :: proc(fno: u32, buf: []u8, send_size: u32) -> (ok: bool)

// A packet for the EE and the EE cycle it may arrive at: no earlier than
// the IOP clock when it was sent, so a blocking RPC costs the EE the IOP
// time its server took.
Sif_Reply :: struct {
	due: u64,
	p:   []u8,
}

sif: struct {
	mscom, smcom, msflg, smflg, ctrl, bd6: u32,
	sreg:      [32]u32,
	ee_buf:    u32, // EE receive buffer for replies
	replies:   [dynamic]Sif_Reply,
	// RPC_ENDs held back until the disc drive's read is over (sif_reply's
	// hold), first due first: each joins replies at its due.
	held:      [dynamic]Sif_Reply,
	// Set by sif_init, the same in every process of a build: a state file
	// keeps them.
	servers:   map[u32]Rpc_Server `snap:"keep"`,
	bound:     map[u32]u32, // sid -> fake server descriptor address
	next_dma:  i32,
	// The last transfer SifSetDma started and the EE cycle it ends at.
	last_dma:  i32,
	dma_done:  u64,
	// What LOADFILE and FILEIO answer their version handshakes with.
	versions: Module_Versions,
	// The EE client of the RPC a host server is answering, 0 outside one:
	// set and cleared around the server's call in sif_command's RPC_CALL.
	call_client: u32,
	// The EE cycles the server of the RPC being answered holds its RPC_END
	// back, 0 for none: set by the server, taken by sif_command's RPC_CALL.
	call_hold: u64,
	// Packets done with (pumped or dropped), at most SIF_SPARE_MAX, for
	// sif_packet to reuse at their length: a cache, as the EE sees only the
	// bytes a pump copies out (dq8 sends about 2200 replies a frame).
	spare:     [dynamic][]u8,
}

SIF_SPARE_MAX :: 16

// A zeroed packet of n bytes: a spare one of that length, or a new one.
@(private = "file")
sif_packet :: proc(n: int) -> []u8 {
	#reverse for p, i in sif.spare {
		if len(p) != n {continue}
		unordered_remove(&sif.spare, i)
		slice.zero(p)
		return p
	}
	return make([]u8, n)
}

// Packet p is done with: kept for sif_packet while the spares are few.
@(private = "file")
sif_packet_done :: proc(p: []u8) {
	if len(sif.spare) < SIF_SPARE_MAX {append(&sif.spare, p)} else {delete(p)}
}

sif_init :: proc() {
	#assert(IOP_RAM_SIZE == r3000.RAM_SIZE)
	iop_ram = r3000.ram[:]
	slice.zero(iop_ram)
	iop_cpu_init()
	sys_init()
	iop_heap_last = 0
	iop_loader_init()
	iop_hle = core.snap_area(IOP_SPACE - IOP_RAM_SIZE, "iop.hle")
	sif.smflg = SIF_STAT_SIFINIT | SIF_STAT_CMDINIT | SIF_STAT_BOOTEND
	sif.sreg[0] = IOP_CMDBUF // SIF_SYSREG_SUBADDR
	sif.next_dma = 1
	sif.versions = module_versions("")
	sif_bind_retries = {}
	pad_init()
	sif.servers[0x80000006] = loadfile_server
	sif.servers[0x80000001] = fileio_server
	sif.servers[0x80000592] = cdvd_init_server
	sif.servers[0x80000593] = cdvd_scmd_server
	sif.servers[0x80000595] = cdvd_ncmd_server
	sif.servers[0x80000597] = cdvd_search_server
	sif.servers[CDVD_POFF_SID] = cdvd_poff_server
	sif.servers[0x8000059a] = cdvd_ready_server
	sif.servers[0x8000059c] = cdvd_ready_server
	sif.servers[0x80000003] = iop_heap_server
	sif.servers[0x80000400] = mcserv_server
	sif.servers[PADMAN_SID] = padman_server
	sif.servers[PADMAN_SID_101] = padman_server_101
	sif.servers[PADMAN_SID_ROM] = padman_server_rom
	sif.servers[PADMAN_SID_ROM_EXT] = padman_server_rom_ext
	for server, k in mtap_servers_rom {sif.servers[MTAP_SID_ROM + u32(k)] = server}
	sif.servers[DBC_SID_900] = dbcman_900_server
	sif.servers[DBC_SID_900_CALL] = dbcman_900_call_server
	sif.servers[DBC_SID] = dbcman_server
	sif.servers[DBC_SID_MID] = dbcman_mid_server
	sif.servers[DBC_SID_BIG] = dbcman_big_server
	sif.servers[DBC_SID_FAST0] = dbcman_fast_server
	sif.servers[DBC_SID_FAST1] = dbcman_fast_server
	sif.servers[SDR_SID] = proc(fno: u32, buf: []u8, size: u32) -> bool {return sdr_server(fno, buf, size, sif.call_client)}
	sif.servers[0x90000200] = adx_server
}

// The bytes at IOP address a, wrapped to IOP_SPACE: at most n of them, cut
// at the end of RAM or of the HLE area, whichever holds a. They may be
// written: RAM's pages are touched first (r3000.ram_touch), so the IOP's
// learned functions on them are compared again (psx/cpu/learned.odin).
// Every host write to IOP RAM comes through here.
iop_mem :: #force_inline proc(a, n: u32) -> []u8 {
	b := iop_view(a, n)
	if a & (IOP_SPACE - 1) < IOP_RAM_SIZE {r3000.ram_touch(a & (IOP_RAM_SIZE - 1), u32(len(b)))}
	return b
}

// iop_mem's bytes, only read: no page is touched.
iop_view :: #force_inline proc(a, n: u32) -> []u8 {
	w := a & (IOP_SPACE - 1)
	if w < IOP_RAM_SIZE {return iop_ram[w:][:min(n, IOP_RAM_SIZE - w)]}
	return iop_hle[w - IOP_RAM_SIZE:][:min(n, IOP_SPACE - w)]
}

iop_u32 :: #force_inline proc(a: u32) -> ^u32 {
	return (^u32)(raw_data(iop_mem(a &~ 3, 4)))
}

sif_reg_read :: proc(o: u32) -> u32 {
	switch o &~ 0xf {
	case 0xf200: return sif.mscom
	case 0xf210: return sif.smcom
	case 0xf220: return sif.msflg
	case 0xf230: return sif.smflg
	case 0xf240: return sif.ctrl
	case 0xf260: return sif.bd6
	}
	return 0
}

sif_reg_write :: proc(o: u32, v: u32) {
	switch o &~ 0xf {
	case 0xf200: sif.mscom = v
	case 0xf210: sif.smcom = v
	case 0xf220: sif.msflg |= v
	case 0xf230: // EE writes clear bits; the HLE IOP stays booted
	case 0xf240: sif.ctrl = v
	case 0xf260: sif.bd6 = v
	}
}

// SifSetReg / SifGetReg: 1-4 are the hardware registers, 0x80000000+ the
// software registers sifcmd keeps.
sif_reg_set :: proc(reg, v: u32) {
	switch reg {
	case 1: sif.mscom = v
	case 2: sif.smcom = v
	case 3: sif.msflg |= v
	case 4:
	case 0x80000000: // SUBADDR: cleared on IOP reset, but the HLE IOP's
		// command buffer never moves
	case:
		if reg & 0x80000000 != 0 {sif.sreg[reg & 31] = v}
	}
}

sif_reg_get :: proc(reg: u32) -> u32 {
	switch reg {
	case 1: return sif.mscom
	case 2: return sif.smcom
	case 3: return sif.msflg
	case 4: return sif.smflg
	}
	if reg & 0x80000000 != 0 {return sif.sreg[reg & 31]}
	return 0
}

// EE cycles a SIF DMA takes per byte, approximately: one 32-bit word per
// IOP bus clock (36.864 MHz), an eighth of the EE's.
SIF_DMA_CYCLES_PER_BYTE :: 2

// SifDmaStat(id): 0 while the transfer is running, -1 once it is done (the
// kernel's 1, queued, never happens: one transfer runs at a time). The data
// is copied when SifSetDma is called; only the status takes the transfer's
// time, for games that test it the wrong way round and rely on a long
// transfer still running when they first poll. SIF DMAs finish in order,
// so any id but the last is done, as is 0 (a failed SifSetDma).
sif_dma_stat :: proc(id: i32) -> i64 {
	return id != 0 && id == sif.last_dma && cpu.state.cycles < sif.dma_done ? 0 : -1
}

// SifSetDma(list, count), the syscall at pc: copy each {src, dest, size,
// attr} to IOP memory and act on command packets.
sif_set_dma :: proc(list, count, pc: u32) -> u32 {
	bytes: u64
	for n in 0 ..< count {
		e := list + n * 16
		src, dest, size := mem.rd32(e), mem.rd32(e + 4), mem.rd32(e + 8)
		d := dest & (IOP_SPACE - 1)
		to := iop_mem(d, size)
		size = u32(len(to))
		copy(to, mem.ram_slice(src, size))
		bytes += u64(size)
		if cpu.debug == 2 {fmt.eprintfln("sif: dma %08x -> %08x size %x (%d/%d)", src, dest, size, n, count)}
		if d == IOP_CMDBUF {sif_command(d, pc)}
		adx_dma(d, size)
	}
	id := sif.next_dma
	sif.next_dma = sif.next_dma % 0xffff + 1
	sif.last_dma = id
	sif.dma_done = max(sif.dma_done, cpu.state.cycles) + bytes * SIF_DMA_CYCLES_PER_BYTE
	return u32(id)
}

// Queue a packet for the EE: header {psize | dsize << 8, dest, cid, opt}.
// One built while the EE runs (a command's synchronous reply, an HLE server)
// is due at EE now; one an IOP thread sends (from_iop) is due no earlier
// than the IOP clock, which runs up to a slice past EE now while it idles.
// With hold, it waits hold EE cycles after the held packet before it, as a
// disc drive's reads follow one another, and then joins the queue: the
// packets queued meanwhile go ahead of it. With held_due (not 0) and no
// hold, it is due at held_due or now, whichever is later, and joins the
// queue right after the held packet due then: the answer of a server busy
// with a read waits for that read's, not for other servers' reads.
sif_reply :: proc(cid: u32, opt: u32, payload: []u32, from_iop := false, hold: u64 = 0, held_due: u64 = 0) {
	p := sif_packet(16 + 4 * len(payload))
	w := ([^]u32)(raw_data(p))
	w[0] = u32(len(p))
	w[2] = cid
	w[3] = opt
	for v, i in payload {w[4 + i] = v}
	if hold == 0 && held_due == 0 {
		sif_queue(p, from_iop)
		return
	}
	due := max(cpu.state.cycles, held_due)
	if hold != 0 {
		if n := len(sif.held); n != 0 {due = max(due, sif.held[n - 1].due)}
		due += hold
	}
	// First due first, after every packet due no later: a server's answer
	// lands right after its held read's, ahead of later reads.
	i := len(sif.held)
	for i > 0 && sif.held[i - 1].due > due {i -= 1}
	inject_at(&sif.held, i, Sif_Reply{due, p})
	if !cpu.in_interrupt {cpu.state.next_event = min(cpu.state.next_event, due)}
}

// The due of the last RPC_END held back (sif_reply's hold) that answers a
// call to the server at descriptor `server`, 0 for none: one server serves
// one call at a time, so its next answer comes after that one.
@(private)
sif_held_server :: proc(server: u32) -> u64 {
	#reverse for r in sif.held {
		w := ([^]u32)(raw_data(r.p))
		if w[2] == SIF_CMD_RPC_END && w[8] == SIF_CMD_RPC_CALL && w[9] == server {return r.due}
	}
	return 0
}

// Queue a copy of packet `p`, its header filled in, sent by an IOP thread
// (SifSendCmd), for the EE. The send costs the thread SIF_SEND_CYCLES.
sif_send_raw :: proc(p: []u8) {
	q := sif_packet(len(p))
	copy(q, p)
	sif_queue(q, true)
	r3000.state.cycles += SIF_SEND_CYCLES
}

// What one SifSendCmd costs the IOP thread. Retail sets up the DMA in a
// syscall of hundreds of instructions, so one thread's commands to the EE do
// not all fall on one cycle (DDS: SET_SREG, then a bind to the EE server the
// EE registers on seeing it). Our HLE calls cost nothing.
SIF_SEND_CYCLES :: 200

@(private = "file")
sif_queue :: proc(p: []u8, from_iop: bool) {
	due := cpu.state.cycles
	if from_iop {due = max(due, r3000.state.cycles * IOP_EE_RATIO)}
	// What an IOP thread sends stays in send order, each waiting for the one
	// before. A reply made at EE now goes ahead of IOP packets due later: the
	// IOP runs a slice ahead of the EE, and on retail those were not yet sent
	// (DDS: the EE's heap bind reply must land before SDFSDMAN's bind to
	// 'SNRT', which the EE registers only after it).
	i := len(sif.replies)
	if from_iop {
		if i != 0 {due = max(due, sif.replies[i - 1].due)}
	} else {
		for i > 0 && sif.replies[i - 1].due > due {i -= 1}
	}
	inject_at(&sif.replies, i, Sif_Reply{due, p})
	if !cpu.in_interrupt {cpu.state.next_event = min(cpu.state.next_event, due)}
}

// The EE freed what held a due reply (SIF0's D_STAT bit, the receive
// buffer): deliver it now, not at the next event.
sif_wake :: proc() {
	if !cpu.in_interrupt && sif_next_ee() <= cpu.state.cycles {cpu.state.next_event = cpu.state.cycles}
}

// The EE cycle the next queued or held reply may arrive at, max(u64) with
// none.
sif_next_ee :: proc() -> u64 {
	due := max(u64) if len(sif.replies) == 0 else sif.replies[0].due
	if len(sif.held) != 0 {due = min(due, sif.held[0].due)}
	return due
}

// Drop every queued reply.
sif_drop_replies :: proc() {
	for r in sif.replies {sif_packet_done(r.p)}
	clear(&sif.replies)
	for r in sif.held {sif_packet_done(r.p)}
	clear(&sif.held)
}

// Move the next queued reply into the EE buffer once it is due and the EE
// has consumed the previous one. Called while delivering interrupts.
sif_pump :: proc() {
	for len(sif.held) != 0 && sif.held[0].due <= cpu.state.cycles {
		r := sif.held[0]
		ordered_remove(&sif.held, 0)
		sif_queue(r.p, false)
	}
	if len(sif.replies) == 0 || sif.replies[0].due > cpu.state.cycles || sif.ee_buf == 0 || mem.dmac_stat & (1 << mem.DMA_SIF0) != 0 {return}
	r := sif.replies[0]
	ordered_remove(&sif.replies, 0)
	copy(mem.ram_slice(sif.ee_buf, u32(len(r.p))), r.p)
	sif_packet_done(r.p)
	mem.dmac_stat |= 1 << mem.DMA_SIF0
}

// An unimplemented call (core.compat_unknown) in a packet that the
// SifSetDma syscall at pc sent: pc and ra are the SifSetDma stub's and its
// caller's for every RPC, so the client data a bind or RPC was made with is
// what tells them apart.
@(private)
sif_unknown :: proc(pc: u32, kind: core.Compat_Call, id: u32, sub: u32 = 0, client: u32 = 0) {
	core.compat_unknown(kind, id, sub, pc = pc, ra = u32(cpu.reg(&cpu.state.r, 31).d[0]), client = client)
}

SIF_BIND_SIDS :: 16

// The sids binds were answered server 0 (sif_bind_unserved), first come, and
// how often the EE bound each again. Host diagnostics, not emulated state:
// fixed size, so counting never allocates.
sif_bind_retries: struct {
	sid:  [SIF_BIND_SIDS]u32,
	n:    [SIF_BIND_SIDS]u64,
	used: int,
}

// A bind to sid answered server 0: the first a row and a line; the EE's
// binds again only counted, a line at debug 1 when the count is a power of
// two, so a disc stuck binding shows without flooding the log. A sid past
// the table is counted by its row alone, with no line.
@(private = "file")
sif_bind_unserved :: proc(pc, sid, client: u32) {
	t := &sif_bind_retries
	for i in 0 ..< t.used {
		if t.sid[i] != sid {continue}
		t.n[i] += 1
		n := t.n[i]
		if cpu.debug >= 1 && n & (n - 1) == 0 {fmt.eprintfln("sif: bind to %08x retried %d times, no server yet", sid, n)}
		return
	}
	sif_unknown(pc, .Sif_Bind, sid, client = client)
	if t.used == SIF_BIND_SIDS {return}
	t.sid[t.used], t.n[t.used] = sid, 0
	t.used += 1
	fmt.eprintfln("sif: bind to %08x: no server registered, answered server 0", sid)
}

@(private)
sif_command :: proc(a, pc: u32) {
	cid := iop_u32(a + 8)^
	if cpu.debug == 2 {fmt.eprintfln("sif: cmd %08x opt %x a0 %08x ee_buf %08x", cid, iop_u32(a + 12)^, iop_u32(a + 16)^, sif.ee_buf)}
	opt := iop_u32(a + 12)^
	arg :: proc(a: u32, n: u32) -> u32 {return iop_u32(a + 16 + 4 * n)^}
	if iop_irx && cid == SIF_CMD_RPC_END && iop_sifcmd.sys[SIF_CMD_RPC_END & 0x7fffffff].handler == 0 {
		rpc_client_end(a)
		return
	}
	switch cid {
	case SIF_CMD_CHANGE_SADDR:
		sif.ee_buf = arg(a, 0)
		sif_wake()
	case SIF_CMD_SET_SREG:
		sif.sreg[arg(a, 0) & 31] = arg(a, 1)
	case SIF_CMD_INIT_CMD:
		if opt == 0 {
			sif_reply(SIF_CMD_INIT_CMD, 1, {})
			sif.sreg[2] = 1 // SIF_SYSREG_RPCINIT
		}
		// sceSifInitRpc then spins on the EE-side software register
		// SIF_SREG_RPCINIT (0), which the IOP sets with a SET_SREG packet.
		sif_reply(SIF_CMD_SET_SREG, 0, {0, 1})
	case SIF_CMD_RESET:
		path := cstring(raw_data(iop_view(a + 24, IOP_SPACE)))
		fmt.eprintfln("sif: IOP reset \"%s\"", path)
		sif.versions = module_versions(string(path))
		clear(&sif.bound)
		sif_bind_retries = {}
		sif.ee_buf = 0
		sif_drop_replies()
		mcserv_reboot()
		// sifman's completion callbacks owed (iop_sifcmd.dma_cb) stay, as
		// the IOP's other interrupt state (timer, vblank, CD and libsd
		// handlers) does.
	case SIF_CMD_IOP_INTR:
		// Sent with no payload after a game's own transfer, only so its
		// arrival interrupts the IOP: retail SIFCMD has no handler for it
		// and its dispatcher drops a command without one.
	case SIF_CMD_RPC_BIND:
		rec_id, pkt, rpc_id, client, sid := arg(a, 0), arg(a, 1), arg(a, 2), arg(a, 3), arg(a, 4)
		sd, ok := sif.bound[sid]
		// With PS_IRX=1 a sid no module serves and no HLE server takes gets
		// server 0, as retail answers a bind to a sid nobody registered: the
		// EE binds again until a module registers it. That holds for a sid
		// bound while a module served it and dropped since: its descriptor
		// stays its own, handed out again once a module serves it, so no
		// other sid takes the slot an earlier client may still call. A sid
		// the HLE serves gets its descriptor as without PS_IRX, module or not.
		if iop_irx && sid not_in sif.servers && rpc_server(sid) < 0 {
			sif_bind_unserved(pc, sid, client)
			sif_reply(SIF_CMD_RPC_END, 0, {rec_id, pkt, rpc_id, client, SIF_CMD_RPC_BIND, 0, 0, 0})
			return
		}
		if !ok {
			sd = IOP_SERVERS + u32(len(sif.bound)) * 0x10000
			sif.bound[sid] = sd
			// A module serving sid (PS_IRX=1) answers its calls: no row.
			if sid not_in sif.servers && !(iop_irx && rpc_server(sid) >= 0) {
				sif_unknown(pc, .Sif_Bind, sid, client = client)
				fmt.eprintfln("sif: bind to unimplemented server %08x", sid)
			}
		}
		iop_u32(sd)^ = sid
		sif_reply(SIF_CMD_RPC_END, 0, {rec_id, pkt, rpc_id, client, SIF_CMD_RPC_BIND, sd, sd + 0x100, sd + 0x100})
	case SIF_CMD_RPC_CALL:
		rec_id, pkt, rpc_id, client := arg(a, 0), arg(a, 1), arg(a, 2), arg(a, 3)
		fno, send_size, receive, recv_size, server := arg(a, 4), arg(a, 5), arg(a, 6), arg(a, 7), arg(a, 9)
		// A server that is no descriptor a bind handed out: 0, from a client
		// that called without binding again after server 0, or any other.
		// Nothing runs and no RPC_END comes, as with any call no server takes:
		// the EE waits, and the row shows it.
		if slot := server - IOP_SERVERS; slot % 0x10000 != 0 || slot / 0x10000 >= u32(len(sif.bound)) {
			sif_unknown(pc, .Sif_Rpc, server, fno, client = client)
			if core.compat.calls[core.Compat_Key{.Sif_Rpc, server, fno}].n == 1 {
				fmt.eprintfln("sif: rpc fno %d to %08x, no server descriptor: no RPC_END", fno, server)
			}
			return
		}
		sid := iop_u32(server)^
		if iop_irx {
			if sid == SDR_SID {sdr_thread_start()}
			if iop_rpc_call(a, sid) {return}
			if cpu.debug >= 1 {fmt.eprintfln("iop: rpc %08x fno %d left to the host", sid, fno)}
		}
		if cdvd_poff_held(sid, fno) {return}
		buf := iop_mem(server + 0x100, 0xff00)
		handler, ok := sif.servers[sid]
		sif.call_client, sif.call_hold = client, 0
		served := ok && handler(fno, buf, send_size)
		sif.call_client = 0
		hold := sif.call_hold
		sif.call_hold = 0
		if !served {
			sif_unknown(pc, .Sif_Rpc, sid, fno, client = client)
			fmt.eprintfln("sif: unhandled rpc %08x fno %d send %d recv %d", sid, fno, send_size, recv_size)
		}
		if receive != 0 && recv_size != 0 {
			copy(mem.ram_slice(receive, recv_size), buf[:min(recv_size, u32(len(buf)))])
		}
		sif_reply(SIF_CMD_RPC_END, 0, {rec_id, pkt, rpc_id, client, SIF_CMD_RPC_CALL, server, 0, 0}, hold = hold, held_due = sif_held_server(server))
	case SIF_CMD_RPC_RDATA:
		rec_id, pkt, rpc_id, client := arg(a, 0), arg(a, 1), arg(a, 2), arg(a, 3)
		src, dest, size := arg(a, 4), arg(a, 5), arg(a, 6)
		copy(mem.ram_slice(dest, size), iop_mem(src, size))
		sif_reply(SIF_CMD_RPC_END, 0, {rec_id, pkt, rpc_id, client, SIF_CMD_RPC_RDATA, 0, 0, 0})
	case:
		if iop_irx && iop_cmd_deliver(cid) {return}
		if cid & 0x80000000 == 0 {
			fmod_command(cid, opt, a)
		} else {
			sif_unknown(pc, .Sif_Cmd, cid)
			fmt.eprintfln("sif: unhandled command %08x", cid)
		}
	}
}

// ------------------------------------------------------------- servers

// loadcore's error for a module file that cannot be opened.
@(private)
KE_NOFILE :: -203

// loadfile: modules are native here, so loading one only reports success,
// or KE_NOFILE for a cdrom file the disc lacks; an ELF is loaded into EE
// RAM (loadelf). With PS_IRX=1 a module that is no Sony one is loaded and
// started on the IOP (loadcore.odin); one whose load fails is answered as
// without it, its servers left to the HLE (iop_load's Iop_Fallback row).
@(private)
loadfile_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	w := ([^]u32)(raw_data(buf))
	switch fno {
	case 0: // LoadModule {arg length, unused, path[252], args[252]}, reply
		// {id or error, what its start returned}
		fmt.eprintfln("sif: load module \"%s\"", cstring(&buf[8]))
		path := strings.truncate_to_byte(string(buf[8:][:252]), 0)
		args := buf[0x104:][:min(w[0], 252)]
		// A rom0 module has no file here. Under PS_IRX another is read, to
		// run it, as before. A cdrom dbcman is read for its version either
		// way, without PS_IRX on the host side alone: the drive's state is
		// left as it was. Only a cdrom image picks dbcman's server set.
		data: []u8
		cd := strings.has_prefix(path, "cdrom")
		if iop_irx && !strings.has_prefix(path, "rom0:") {
			data, _ = disc_file(path, context.temp_allocator)
		} else if cd && dbcman_named(path) {
			data, _ = disc_file(path, context.temp_allocator, spin = false)
		}
		dbcman_module(path, data if cd else nil)
		w[0] = 2
		w[1] = 0
		// A cdrom module the disc does not hold fails as on retail, with
		// KE_NOFILE: a game may try another path, or load the module from
		// a buffer, after that.
		if cd {
			if _, _, found := disc_find(path); !found {
				fmt.eprintfln("sif: load module \"%s\": no such file", path)
				w[0] = transmute(u32)i32(KE_NOFILE)
				return true
			}
		}
		if iop_irx && data != nil && iop_runs(data) {
			if id, result := iop_load(data, path, args); id >= 0 {w[0], w[1] = u32(id), result}
		}
		return true
	case 1: // LoadElf {unused, unused, path[252], section[252]}, reply
		// {entry, gp, result}: gp is always 0 and result 0, even on an error,
		// which says entry 0 (loadelf.odin). Retail replies from a buffer of
		// its own, which keeps words 1-2 of the last reply on an error; the
		// reply here overwrites the request, so they are 0. Word 3 retail
		// never writes.
		path := strings.truncate_to_byte(string(buf[8:][:252]), 0)
		section := strings.truncate_to_byte(string(buf[0x104:][:252]), 0)
		w[0] = loadelf(path, section)
		w[1], w[2], w[3] = 0, 0, 0
		return true
	case 2, 3: // SetVal {IOP address, type 0 to 2 for 1, 2 or 4 bytes, value}, reply 0; GetVal, reply the value
		if w[1] > 2 {
			w[0] = 0
			return true
		}
		at := iop_mem(w[0], 1 << w[1])
		if fno == 2 {
			copy(at, buf[8:12])
			w[0] = 0
			return true
		}
		w[0] = 0
		copy(buf[:4], at)
		return true
	case 9: // SearchModuleByName {?, ?, name[252]}, reply its id or KE_UNKNOWN_MODULE
		w[0] = module_id_named(strings.truncate_to_byte(string(buf[8:][:252]), 0))
		return true
	case 10: // SearchModuleByAddress {address}, the same reply
		w[0] = module_id_at(w[0])
		return true
	case 6: // LoadModuleBuffer {IOP address, arg length, unused[252], args[252]}:
		// the EE copied the IRX image to IOP RAM first
		name := irx_name(w[0])
		if cpu.debug >= 1 {fmt.eprintfln("sif: load module buffer %x \"%s\"", w[0], name)}
		data := iop_mem(w[0], IOP_RAM_SIZE)
		args := buf[0x104:][:min(w[1], 252)]
		dbcman_module(name, data)
		w[0] = 2
		w[1] = 0
		if iop_irx && iop_runs(data) {
			if id, result := iop_load(data, name, args); id >= 0 {w[0], w[1] = u32(id), result}
		}
		return true
	case 7: // StopModule {id, arg length, unused[252], args[252]}, reply
		// {id or error, what the stop returned}
		w[0], w[1] = iop_stop(w[0], buf[0x104:][:min(w[1], 252)])
		return true
	case 8: // UnloadModule {id}, reply {id or error}
		w[0] = iop_unload(w[0])
		return true
	case 255: // version handshake: the EE library refuses to load modules
		// through a LOADFILE whose version it does not know
		copy(buf, sif.versions.loadfile[:])
		return true
	}
	return false
}

// The versions an IOP reset to `path` leaves LOADFILE and FILEIO answering
// their handshakes with, `path` being "rom0:UDNL <image>" when the reset
// loads an IOPRP image's modules from the disc. Retail answers from the
// modules the reset loaded, and the EE library checks the answer: FILEIO's
// must be what the library was built for ("2550" for IOPRP 2.55), or every
// open fails. Each module of an IOPRP image keeps its version as the 4 digits
// after a marker "PsII<name>" (the name padded to 10 with spaces) in its
// data, so that is looked for in the image's module: a heuristic, as not
// every module has the marker (rom0's have none, nor does IOPRP 2.55's
// LOADFILE). With no image, no such module in it, or no marker, a version is
// "3000", what rom0's are taken to be.
@(private)
Module_Versions :: struct {
	loadfile, fileio: [4]u8,
}

@(private)
module_versions :: proc(path: string) -> (v: Module_Versions) {
	copy(v.loadfile[:], "3000")
	copy(v.fileio[:], "3000")
	_, _, image := strings.partition(path, " ")
	image, _, _ = strings.partition(strings.trim_left_space(image), " ")
	if image == "" {return}
	data, found := disc_file(image, context.temp_allocator)
	if !found {
		fmt.eprintfln("sif: IOP reset: no image %s", image)
		return
	}
	module_version(&v.loadfile, data, "LOADFILE", "PsIIloadfile")
	module_version(&v.fileio, data, "FILEIO", "PsIIfileio")
	return
}

// Set v to the 4 digits after marker and its space padding in the IOPRP
// image img's module, leaving it without them.
@(private)
module_version :: proc(v: ^[4]u8, img: []u8, module, marker: string) {
	m, ok := romdir_file(img, module)
	if !ok {return}
	i := strings.index(string(m), marker)
	if i < 0 {return}
	rest := strings.trim_left(string(m[i + len(marker):]), " ")
	if len(rest) < 4 {return}
	for b in transmute([]u8)rest[:4] {if b < '0' || b > '9' {return}}
	copy(v[:], rest[:4])
}

// A file of a ROMDIR archive (an IOPRP image, the IOP boot ROM): a table of
// 16-byte entries {name[10], extinfo size u16, size u32}, the first named
// RESET and the last followed by a zero name. The files follow each other
// from the archive's start in table order, each 16-byte aligned.
@(private)
romdir_file :: proc(img: []u8, name: string) -> (file: []u8, ok: bool) {
	t := -1
	for o := 0; o + 16 <= len(img); o += 16 {
		if string(img[o:][:6]) == "RESET\x00" {
			t = o
			break
		}
	}
	if t < 0 {return}
	pos := 0
	for o := t; o + 16 <= len(img) && img[o] != 0; o += 16 {
		size := int((^u32)(&img[o + 12])^)
		if strings.truncate_to_byte(string(img[o:][:10]), 0) == name {
			if size > len(img) - pos {return}
			return img[pos:][:size], true
		}
		pos += (size + 15) &~ 15
		if pos >= len(img) {return}
	}
	return
}

// The name in an IRX image's .iopmod header, or "" if `a` holds no IRX.
@(private)
irx_name :: proc(a: u32) -> string {
	PT_SCE_IOPMOD :: 0x70000080
	img := iop_view(a, IOP_SPACE)
	if len(img) < 0x34 || string(img[:4]) != "\x7fELF" {return ""}
	ph := (^u32)(&img[0x1c])^
	if ph > u32(len(img)) - 8 || (^u32)(&img[ph])^ != PT_SCE_IOPMOD {return ""}
	off := (^u32)(&img[ph + 4])^ + 0x1a // name follows {info, entry, gp, sizes, version}
	if off >= u32(len(img)) {return ""}
	return strings.truncate_to_byte(string(img[off:][:min(64, u32(len(img)) - off)]), 0)
}

// fileio: the EE library sends {sema, result ptr, result size, args...} and
// waits on `sema`. The IOP writes a reply {sema, command, result ptr, result
// size, result, extra...} to the EE buffer it was given at init, then sends
// command 0x80000011, whose EE handler copies the result and signals `sema`.
FILEIO_REPLY :: 0x80000011
ENOENT :: 2
EBADF :: 9
EINVAL :: 22

@(private)
fileio: struct {
	reply_buf: u32,
	files:     [dynamic]Iop_File, // fd = index; nil handle is a free slot
}

@(private)
Iop_File :: struct {
	using file: Disc_File,
	pos:        i64,
}

@(private)
fileio_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	w := ([^]u32)(raw_data(buf))
	if fno == 255 { // init: {reply buffer, second buffer} -> {version, slots}
		fileio.reply_buf = w[0]
		copy(buf, sif.versions.fileio[:])
		w[1] = 0 // one reply buffer
		return true
	}
	if fileio.reply_buf == 0 {return fileio_legacy(fno, buf, send_size)}
	result: i32
	extra: [3]u32 // READ: unaligned head/tail sizes (zero: data goes straight to RAM)
	stat: [FIO_STAT]u8 // GETSTAT: the reply carries it after the EE address
	hold: u64 // READ of a disc file: the drive's time for its sectors
	switch fno {
	case 0: // OPEN {hdr, flags, mode, name[0x400], slot}
		result = fileio_open(string(cstring(&buf[0x14])), w[3])
	case 1: // CLOSE {hdr, fd, slot}
		result = fileio_close(w[3])
	case 2: // READ {hdr, fd, buffer, size, slot}
		f := fileio_file(w[3])
		if f == nil {result = -EBADF; break}
		// Through a host buffer: on macOS, rollback keeps RAM write-protected
		// and a kernel write into it fails (rollback_darwin.odin).
		tmp := make([]u8, fileio_left(f, w[5]), context.temp_allocator)
		pos := f.pos
		got := fileio_read(f, tmp)
		copy(mem.ram_slice(w[4], u32(got)), tmp[:got])
		gd_file_load(.Ee, f.file, pos, w[4], tmp[:got])
		result = i32(got)
		if f.rom == nil {hold = CD_READ_EE}
	case 3: // WRITE {hdr, fd, buffer, size, unaligned size, data...}
		result = fileio_write(w[3], w[4], w[5], w[6], buf, 0x1c)
	case 4: // SEEK {hdr, fd, offset, whence, slot}
		result = fileio_seek(w[3], i32(w[4]), w[5])
	case 23: // DEVCTL {hdr, name[0x400], cmd, ...}: only the disc drive is
		// a device here, and no DEV9 (network adapter, HDD) is attached.
		name := string(cstring(&buf[0x0c]))
		if strings.has_prefix(name, "cdrom") {return false}
		result = -ENODEV
	case 12: // GETSTAT {hdr, EE stat buffer, name[0x100]}
		result = fileio_getstat(string(cstring(&buf[0x10])), stat[:])
		extra[0] = w[3]
	case:
		return false
	}
	if cpu.debug == 2 {fmt.eprintfln("fileio: fno %d fd %d -> %d", fno, i32(w[3]), result)}
	if fileio.reply_buf != 0 {
		// GETSTAT's reply is {hdr, result, EE stat buffer, stat}: the EE
		// handler copies the stat to that buffer.
		size := u32(fno == 12 ? 0x18 + FIO_STAT : 0x20)
		reply := mem.ram_slice(fileio.reply_buf, size)
		r := ([^]u32)(raw_data(reply))
		r[0], r[1], r[2], r[3] = w[0], fno, w[1], w[2]
		r[4] = u32(result)
		r[5] = extra[0]
		if fno == 12 {copy(reply[0x18:], stat[:])} else {r[6], r[7] = extra[1], extra[2]}
	}
	// A disc READ's reply waits the drive's time (sif_reply's hold), and its
	// RPC_END the RPC's round trip after it: the EE thread waiting on the
	// read blocks meanwhile, as on hardware, and lower-priority threads run.
	// SotC (SCUS-97472) loads GAMECORE.XFF so: answered at once, its loader
	// thread ran on, started thread 10, whose callback thread 9's late init
	// then wiped, and the game waited forever on a request nobody served.
	sif_reply(FILEIO_REPLY, 0, {}, hold = hold)
	if hold != 0 {sif.call_hold = CD_ST_READ_EE}
	w[0] = 1 // accepted; zero makes the EE library return EAGAIN
	return true
}

// The FILEIO of the console's ROM and of the first SDKs' modules, which a
// program uses that sends no init (fno 255): each call's arguments with no
// header, its result in the RPC's reply itself. ps2sdk's fileio (fio*) and
// launch titles call it.
@(private = "file")
fileio_legacy :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	w := ([^]u32)(raw_data(buf))
	result: i32
	switch fno {
	case 0: // OPEN {flags, name}
		result = fileio_open(string(cstring(&buf[4])), w[0], first = 2)
	case 1: // CLOSE {fd}
		result = fileio_close(w[0])
	case 2: // READ {fd, buffer, size, EE read data}
		f := fileio_file(w[0])
		// The bytes of the buffer's cache lines it only shares, which its EE
		// library copies when the reply comes: none, all of them are in RAM.
		if d := w[3]; d != 0 {
			mem.wr32(d, 0)
			mem.wr32(d + 4, 0)
		}
		if f == nil {result = -EBADF; break}
		tmp := make([]u8, fileio_left(f, w[2]), context.temp_allocator)
		pos := f.pos
		got := fileio_read(f, tmp)
		copy(mem.ram_slice(w[1], u32(got)), tmp[:got])
		gd_file_load(.Ee, f.file, pos, w[1], tmp[:got])
		result = i32(got)
		if f.rom == nil {sif.call_hold = CD_READ_EE}
	case 3: // WRITE {fd, buffer, size, unaligned size, data}
		result = fileio_write(w[0], w[1], w[2], w[3], buf, 0x10)
		// The caller waits an RPC's round trip, as it does on the console.
		sif.call_hold = CD_ST_READ_EE
	case 4: // LSEEK {fd, offset, whence}
		result = fileio_seek(w[0], i32(w[1]), w[2])
	case 12: // GETSTAT {EE stat buffer, name}
		stat: [FIO_STAT]u8
		result = fileio_getstat(string(cstring(&buf[4])), stat[:])
		if result >= 0 {copy(mem.ram_slice(w[0], FIO_STAT), stat[:])}
	case:
		return false
	}
	if cpu.debug == 2 {fmt.eprintfln("fileio: ROM fno %d -> %d", fno, result)}
	w[0] = u32(result)
	return true
}

// Writes `size` bytes at EE address `src` to fd, the first `head` of them,
// which share a cache line, sent in buf from `at`. Only the console's text
// output, fds 0 to 2 when no file has them, takes a write: it goes to the
// host's stdout. The disc is read-only.
@(private = "file")
fileio_write :: proc(fd, src, size, head: u32, buf: []u8, at: int) -> i32 {
	if fd > 2 || fileio_file(fd) != nil {return -EBADF}
	n := min(head, 16, size)
	if a := src + n; a & 0x0fffffff < mem.RAM_SIZE && size - n <= mem.RAM_SIZE - a & 0x0fffffff {
		fmt.print(string(buf[at:][:n]))
		fmt.print(string(mem.ram_slice(a, size - n)))
	}
	return i32(size)
}

// Close every IOP file and forget the reply buffer, which was in the old
// program's memory, as the IOP reboot of _LoadExecPS2 does; that reboot is
// to rom0's modules, so LOADFILE is rom0's again. The host files stay open:
// see disc_open.
fileio_reset :: proc() {
	for &f in fileio.files {f = {}}
	fileio.reply_buf = 0
	sif.versions = module_versions("")
}

@(private)
fileio_file :: proc(fd: u32) -> ^Iop_File {
	if int(fd) >= len(fileio.files) || !file_in_use(fileio.files[fd]) {return nil}
	return &fileio.files[fd]
}

// Closes fd: 0, or -EBADF when no file has it.
@(private)
fileio_close :: proc(fd: u32) -> i32 {
	f := fileio_file(fd)
	if f == nil {return -EBADF}
	f^ = {} // the host file stays open: see disc_open
	return 0
}

// How many of n bytes a read of f gets: what is left past its position.
@(private)
fileio_left :: proc(f: ^Iop_File, n: u32) -> i64 {
	return i64(min(n, u32(max(f.size - f.pos, 0))))
}

// Reads len(buf) bytes of f from its position, which moves past them; the
// count read.
@(private)
fileio_read :: proc(f: ^Iop_File, buf: []u8) -> int {
	got := disc_file_read(f.file, f.pos, buf)
	f.pos += i64(got)
	return got
}

// Moves fd's position to offset from whence (0 start, 1 position, 2 end),
// clamped to the file: the new position, -EBADF or -EINVAL.
@(private)
fileio_seek :: proc(fd: u32, offset: i32, whence: u32) -> i32 {
	f := fileio_file(fd)
	if f == nil {return -EBADF}
	base := [3]i64{0, f.pos, f.size}
	if whence > 2 {return -EINVAL}
	f.pos = clamp(base[whence] + i64(offset), 0, f.size)
	return i32(f.pos)
}

// Disc files stay open for the life of the process, one handle per path: a
// snapshot may hold a file the game closed after it was taken. Emulated
// state holds the path (the key here, host memory), never the handle, so a
// state file opens it again in another process.
@(private)
disc_files: map[string]Disc_Host

// An open host file and its path, the map's key: what a Disc_File holds.
@(private = "file")
Disc_Host :: struct {
	f:    ^os.File,
	path: string,
}

// The paths disc_file_read could not reopen, each reported once (host state).
@(private)
disc_reopen_failed: map[string]struct {}

// Close the host files disc_open opened: the next read of a disc file
// reopens it by its path, as in a new process after a state load. The
// paths stay allocated, since the emulated state's Disc_Files hold them.
disc_host_close :: proc() {
	for _, h in disc_files {os.close(h.f)}
	clear(&disc_files)
}

// Whether a disc file of a state file reopens here: by its path under
// disc_dir, or by its LBA on the disc image open now.
@(private)
disc_file_reopens :: proc(file: Disc_File) -> bool {
	if image.volume != 0 {return file.path == "" && disc.track_of(&image, file.lba) != nil}
	if file.path == "" {return false}
	_, _, err := disc_open(file.path)
	return err == nil
}

// A state file's fileio (core.State_Check): each disc file it holds open
// must reopen in this process, or the load is refused before it starts.
@(private)
fileio_state_check :: proc(p: rawptr) -> string {
	for f in (^type_of(fileio))(p).files {
		if !f.disc || disc_file_reopens(f.file) {continue}
		if f.path != "" {return fmt.tprintf("disc file %s cannot reopen", f.path)}
		return fmt.tprintf("disc file at LBA %d cannot reopen", f.lba)
	}
	return ""
}

@(private)
disc_open :: proc(path: string) -> (f: ^os.File, held: string, err: os.Error) {
	context.allocator = core.host_allocator
	if h, ok := disc_files[path]; ok {return h.f, h.path, nil}
	f = os.open(path) or_return
	held = strings.clone(path)
	disc_files[held] = {f, held}
	return f, held, nil
}

// The iox_stat_t of a disc file or directory, as the cdrom device of the
// CDVDMAN a game's IOPRP image holds fills it: mode 0x2124 for a file, 0x116d
// (directory, executable) for a directory, its size, and its record's
// date {0, second, minute, hour, day, month, year (u16)} as ctime, atime and
// mtime; attr, hisize and the private words 0. The device's unit is the
// layer. 0 when found: the device answers 1, but ioman's getstat turns any
// result that is not negative into 0. -ENOENT when not found, -ENODEV on a
// device other than cdrom, as ioman answers a name no device has; stat is
// left alone then.
FIO_STAT :: 0x40
@(private)
fileio_getstat :: proc(name: string, stat: []u8) -> i32 {
	colon := strings.index_byte(name, ':')
	dev := strings.trim_right(name[:max(colon, 0)], "0123456789")
	unit := name[len(dev):max(colon, 0)]
	if dev != "cdrom" || len(unit) > 1 {
		fmt.eprintfln("fileio: getstat \"%s\" on no device here", name)
		return -ENODEV
	}
	e, ok := disc_entry(name, unit == "" ? 0 : unit[0] - '0')
	if !ok {
		fmt.eprintfln("fileio: getstat \"%s\" not found", name)
		return -ENOENT
	}
	w := ([^]u32)(raw_data(stat))
	w[0] = e.dir ? 0x116d : 0x2124
	w[2] = e.size
	if image.volume != 0 {
		d := e.date
		year := u16(d[0]) + 1900
		time := [8]u8{0, d[5], d[4], d[3], d[2], d[1], u8(year), u8(year >> 8)}
		for at in ([3]int{0x0c, 0x14, 0x1c}) {copy(stat[at:], time[:])}
	}
	return 0
}

// The disc file or directory by its IOP name in a layer's volume. Under
// disc_dir it has no LBA and no date, which a host directory does not keep.
@(private)
disc_entry :: proc(name: string, layer: u8 = 0) -> (e: disc.Entry, ok: bool) {
	if layer > 1 {return {}, false}
	root := disc_root(name)
	if image.volume != 0 {return disc_lookup(root ? "\\" : name, layer)}
	if layer != 0 {return {}, false}
	path := disc_dir
	if p, sub := host_path(name); sub {path = p} else if !root {return {}, false}
	if os.is_dir(path) {return {dir = true}, true}
	f, _, err := disc_open(path)
	if err != nil {return {}, false}
	size, _ := os.file_size(f)
	return {size = u32(size)}, true
}

// Whether an IOP name is the disc's root: nothing, `.` or `\` after the
// device, as cdvdman takes them.
@(private)
disc_root :: proc(name: string) -> bool {
	path := name[strings.index_byte(name, ':') + 1:]
	return path == "" || path == "." || path == "\\." || path == "\\"
}

// The entry of the disc image at an IOP name in a layer's volume, cached.
@(private)
disc_lookup :: proc(name: string, layer: u8) -> (e: disc.Entry, ok: bool) {
	context.allocator = core.host_allocator
	cached: bool
	e, cached = image_found[layer][name]
	if !cached {
		e = disc.find(&image, name, layer = layer) or_return
		image_found[layer][strings.clone(name)] = e
	}
	return e, true
}

@(private)
fileio_open :: proc(name: string, flags: u32, first := 0) -> i32 {
	file: Disc_File
	path: string
	ok: bool
	if strings.has_prefix(name, "rom0:") {
		file, ok = rom_file(name[len("rom0:"):])
		path = "the IOP's ROM"
	} else {
		file, path, ok = disc_find(name)
	}
	if !ok || flags & 3 != 1 { // O_RDONLY is 1 in the IOP's ioman
		fmt.eprintfln("fileio: open \"%s\" flags %x failed", name, flags)
		return -ENOENT
	}
	if cpu.debug >= 1 {fmt.eprintfln("fileio: open \"%s\" -> %s lba %d (%d bytes)", name, path, file.lba, file.size)}
	gd_note(file, file.lba, name)
	for len(fileio.files) < first {append(&fileio.files, Iop_File{})} // the text output's fds
	for &e, i in fileio.files {
		if i >= first && !file_in_use(e) {
			e = {file, 0}
			return i32(i)
		}
	}
	append(&fileio.files, Iop_File{file, 0})
	return i32(len(fileio.files) - 1)
}

// A file of the disc: its host path under disc_dir ("" on the disc image),
// its first LBA on the image (0 under disc_dir) and its size. A file of the
// IOP's ROM (rom_file) has no host file and no LBA: its bytes are `rom`.
@(private)
Disc_File :: struct {
	disc: bool, // a file of the disc, not the ROM
	path: string,
	lba:  u32,
	size: i64,
	rom:  []u8,
}

// Whether an fd slot holds a file, of the disc or the ROM.
@(private)
file_in_use :: proc(file: Disc_File) -> bool {
	return file.disc || file.rom != nil
}

// The ROM's version, which rom0:ROMVER holds: 4 digits of version, the
// region (A: America, E: Europe), the console type (C: retail) and the date, YYYYMMDD,
// then a line feed and a NUL, 16 bytes. A game reads it to learn the region
// and how new the ROM is: Ghost Recon: Jungle Storm reads it a byte at a
// time to the NUL and takes the 8 digits before the line feed as the date,
// before it saves a profile. Our own value, of a 2.30 ROM.
@(private)
rom_romver := "0230AC20080101\n\x00"
// The same of a European console, which a disc for one runs on (disc_pal).
@(private)
rom_romver_pal := "0230EC20080101\n\x00"

// A file of the IOP's ROM by its name after `rom0:`: only ROMVER is served.
// The game reads it as any other file, through the same fds.
@(private)
rom_file :: proc(name: string) -> (file: Disc_File, ok: bool) {
	if name != "ROMVER" {return {}, false}
	ver := disc_pal ? rom_romver_pal : rom_romver
	return {rom = transmute([]u8)ver, size = i64(len(ver))}, true
}

// The disc image disc_image_open opened (host state, like disc_files), and
// its files found by the names the game passed, one map per layer: a game
// may open a file every frame, and a lookup reads each directory on the way.
@(private)
image: disc.Disc
@(private)
image_found: [2]map[string]disc.Entry

// The open image is a European game's, by its serial's third letter (SLES,
// SCES) or, with no Sony serial, a VMODE of PAL: the console is then a
// European one, which starts in PAL (kernel_init) and whose ROM says so
// (rom_file). Host state, the disc's.
disc_pal: bool

// Read the disc's files and sectors from a disc image (a .iso, or a .cue
// or .bin of 2048-byte data) in place of disc_dir. False, with the reason
// printed, when it holds no ISO9660 volume. An image open before is closed.
disc_image_open :: proc(path: string) -> bool {
	disc_image_close()
	d := disc.open(path, core.host_allocator) or_return
	if d.volume == 0 {
		fmt.eprintln("disc: no ISO9660 volume on", path)
		disc.close(&d)
		return false
	}
	image = d
	if cnf, has := disc.system_cnf(&image, context.temp_allocator); has && cnf.ps2 {
		s := cnf.serial
		sony := len(s) == 10 && s[0] == 'S' && (s[1] == 'L' || s[1] == 'C')
		disc_pal = s[2] == 'E' if sony else strings.equal_fold(cnf.vmode, "PAL")
	}
	return true
}

// Close the disc image disc_image_open opened; files are read from disc_dir
// again.
disc_image_close :: proc() {
	context.allocator = core.host_allocator
	for &found in image_found {
		for name in found {
			delete(name)
		}
		delete(found)
		found = nil
	}
	disc.close(&image)
	disc_pal = false
}

// Find a disc file by its IOP name (`cdrom0:\DIR\FILE.EXT;1`) in a layer's
// volume (1: a dual-layer image's second; disc_dir has only the first);
// path is its host path under disc_dir, "" on the image.
@(private)
disc_find :: proc(name: string, layer: u8 = 0) -> (file: Disc_File, path: string, ok: bool) {
	if layer > 1 {return {}, "", false}
	if image.volume == 0 {
		if layer != 0 {return {}, "", false}
		path = host_path(name) or_return
		if os.is_dir(path) {return {}, "", false}
		f, held, err := disc_open(path)
		if err != nil {return {}, "", false}
		size, _ := os.file_size(f)
		return {disc = true, path = held, size = size}, path, true
	}
	e := disc_lookup(name, layer) or_return
	t := disc.track_of(&image, e.lba)
	if e.dir || t == nil {return {}, "", false}
	return {disc = true, lba = e.lba, size = i64(e.size)}, "", true
}

// Read len(buf) bytes from byte pos of a disc file; the count read. The
// drive spins up, as a game's read spins it, unless `spin` is false (a read
// for the host's own use).
@(private)
disc_file_read :: proc(file: Disc_File, pos: i64, buf: []u8, spin := true) -> int {
	if file.rom != nil {return copy(buf, file.rom[min(pos, i64(len(file.rom))):])}
	if spin {cd_spin()}
	if image.volume != 0 {
		return disc.read_at(&image, file.lba, pos, buf)
	}
	h, open := disc_files[file.path]
	f := h.f
	if !open {
		err: os.Error
		f, _, err = disc_open(file.path) // a state file's, from another process
		if err != nil {
			if file.path not_in disc_reopen_failed {
				context.allocator = core.host_allocator
				disc_reopen_failed[strings.clone(file.path)] = {}
				fmt.eprintln("disc: cannot reopen", file.path)
			}
			return 0
		}
	}
	n, _ := os.read_at(f, buf, pos)
	return max(n, 0)
}

// The bytes of a file of the disc, by its IOP or ISO9660 name: how a port
// loads its executable (disc_boot) from the disc. `spin` as disc_file_read.
disc_file :: proc(name: string, allocator := context.allocator, spin := true) -> (data: []u8, ok: bool) {
	file, _ := disc_find(name) or_return
	data = make([]u8, file.size, allocator)
	if disc_file_read(file, 0, data, spin) != len(data) {
		delete(data, allocator)
		return nil, false
	}
	return data, true
}

// The PS2 executable the disc image's SYSTEM.CNF names (BOOT2), as a disc
// path for disc_file, and the BOOT2 value the ROM's loader passes on as the
// program's argv[0] (System_Cnf.argv). False with no image open or no BOOT2
// line.
disc_boot :: proc(allocator := context.allocator) -> (path, argv0: string, ok: bool) {
	if image.volume == 0 {return "", "", false}
	cnf := disc.system_cnf(&image, context.temp_allocator) or_return
	if !cnf.ps2 {return "", "", false}
	return strings.clone(cnf.boot, allocator), strings.clone(cnf.argv, allocator), true
}

// Map an IOP device path ("cdrom0:\DIR\FILE.EXT;1") to a file under
// disc_dir, matching each component case-insensitively as ISO9660 does.
@(private)
host_path :: proc(name: string) -> (string, bool) {
	rest := name
	if i := strings.index_byte(rest, ':'); i >= 0 {rest = rest[i + 1:]}
	if i := strings.index_byte(rest, ';'); i >= 0 {rest = rest[:i]}
	rest, _ = strings.replace_all(rest, "\\", "/", context.temp_allocator)
	dir := disc_dir
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." {continue}
		entries, err := core.read_dir(dir, context.temp_allocator)
		if err != nil {return "", false}
		found := false
		for e in entries {
			if strings.equal_fold(e.name, part) {
				dir = strings.clone(e.fullpath, context.temp_allocator)
				found = true
				break
			}
		}
		if !found {return "", false}
	}
	return dir, dir != disc_dir
}

// Replies are modelled on what Play!'s HLE modules return.

// Answers every call with zeros: "no device" or "nothing to do".
@(private)
zero_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	if cpu.debug >= 1 {fmt.eprintfln("sif: stub rpc fno %d send %d", fno, send_size)}
	for &b in buf[:64] {b = 0}
	return true
}

// IOP heap (sceSifAllocIopHeap, sceSifFreeIopHeap): low blocks of sysmem.
// With no frees, or only frees of the newest block, first-fit returns what
// the bump allocator that served this before did. The debug line names a
// free that allocator ignored, after which addresses can differ from it.
@(private = "file")
iop_heap_last: u32 // start of the newest block, 0 once it is freed

iop_heap_alloc :: proc(req: u32) -> u32 {
	a := sys_alloc(.Low, req)
	if a != 0 {iop_heap_last = a}
	if cpu.debug >= 1 {fmt.eprintfln("sif: iop heap alloc %x -> %x", (req + SYS_ALIGN - 1) &~ (SYS_ALIGN - 1), a)}
	return a
}

// The heap server's AllocSysMemory: kind is Sys_Alloc's number, addr is
// used only by .Addr. A kind past .Addr gets 0, as the IOP's own call does.
iop_heap_alloc_at :: proc(kind, req, addr: u32) -> u32 {
	if kind > u32(Sys_Alloc.Addr) {return 0}
	a := sys_alloc(Sys_Alloc(kind), req, addr & 0x1fffffff)
	if cpu.debug >= 1 {fmt.eprintfln("sif: iop heap alloc %d %x at %x -> %x", kind, req, addr, a)}
	return a
}

iop_heap_free :: proc(a: u32) {
	newest := a == iop_heap_last && a != 0
	if newest {iop_heap_last = 0}
	freed := sys_free(a)
	if cpu.debug >= 1 {fmt.eprintfln("sif: iop heap free %x", a)}
	if freed && !newest && cpu.debug >= 1 {fmt.eprintfln("sif: iop heap free %x not newest", a)}
}

@(private)
iop_heap_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	w := ([^]u32)(raw_data(buf))
	switch fno {
	case 1: // alloc {size} -> address, 0 when full
		w[0] = iop_heap_alloc(w[0])
	case 2: // free {address} -> 0
		iop_heap_free(w[0])
		w[0] = 0
	case 3: // load {address, path[252]}: the whole file there -> 0, -1 with no such file
		path := strings.truncate_to_byte(string(buf[4:][:252]), 0)
		data, ok := disc_file(path, context.temp_allocator)
		if cpu.debug >= 1 || !ok {fmt.eprintfln("sif: load \"%s\" to IOP memory %x: %v", path, w[0], ok ? "done" : "no such file")}
		if ok {copy(iop_mem(w[0], u32(len(data))), data)}
		w[0] = 0 if ok else 0xffffffff
	case 4: // alloc with a placement {size, type, address} -> address, 0 on failure
		w[0] = iop_heap_alloc_at(w[1], w[0], w[2])
	case:
		return false
	}
	return true
}

// cdvdfsv init: {result, cdvdfsv version, cdvdman version, 0xff}.
@(private)
cdvd_init_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	w := ([^]u32)(raw_data(buf))
	if fno != 0 {return false}
	w[0], w[1], w[2], w[3] = 1, 0, 0, 0xff
	return true
}

// cdvdfsv S-commands. Everything succeeds; the disc is ready, of the type
// cd_disk_type judges.
@(private)
cdvd_scmd_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	w := ([^]u32)(raw_data(buf))
	switch fno {
	case 0x01: // ReadClock {result, clock[CD_CLOCK]}
		w[0] = 1
		cd_clock_write(buf[4:][:CD_CLOCK])
	case 0x03: w[0] = cd_disk_type() // GetDiskType
	case 0x04: w[0] = 0 // GetError
	case 0x05: w[0], w[1] = 1, 0 // TrayReq {result, tray check}
	case 0x0c: w[0] = cd_status() // Status
	case 0x16, 0x22, 0x23: w[0] = 1 // Break, MMode, ChangeThreadPriority
	case 0x27: // ReadDvdDualInfo {result, on_dual, layer1_start}
		on_dual, layer1 := cd_dual_info()
		w[0], w[1], w[2] = 1, on_dual, layer1
	case: return false
	}
	return true
}

// cdvdfsv power-off: fn 1 answers once cdvdman's power-off event comes,
// which nothing sends here. The call stays open, no RPC_END and no row:
// served, as retail's still waiting. libcdvd calls it no-wait from its
// power-off callback setup, so the EE goes on.
@(private)
CDVD_POFF_SID :: 0x80000596

@(private)
cdvd_poff_held :: proc(sid, fno: u32) -> bool {
	return sid == CDVD_POFF_SID && fno == 1
}

// Every other fno of the power-off server, which fn 1 never reaches: refused.
@(private)
cdvd_poff_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	return false
}

// cdvdfsv DiskReady: 2 is ready.
@(private)
cdvd_ready_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	if fno != 0 {return false}
	(^u32)(raw_data(buf))^ = 2
	return true
}

// Sector reads: from the disc image when one is open, else over disc_dir,
// which has files but no LSNs: SearchFile places each file it finds at the
// next free LSN, and a read maps back to its file. A sector no search
// placed (a volume descriptor, a hard-coded LSN) reads as zeros. Host state
// like disc_files: a path keeps its LSN across rollbacks.
@(private)
DISC_SECTOR :: 2048
@(private)
DISC_FIRST_LSN :: 0x400 // past the system area and volume descriptors

@(private)
Disc_Extent :: struct {
	lsn, sectors: u32,
	path:         string,
}

@(private)
disc_extents: [dynamic]Disc_Extent

@(private)
disc_place :: proc(path: string, size: i64) -> u32 {
	context.allocator = core.host_allocator
	next: u32 = DISC_FIRST_LSN
	for e in disc_extents {
		if e.path == path {return e.lsn}
		next = max(next, e.lsn + e.sectors)
	}
	sectors := u32(max((size + DISC_SECTOR - 1) / DISC_SECTOR, 1))
	append(&disc_extents, Disc_Extent{next, sectors, strings.clone(path)})
	return next
}

// Reads `sectors` sectors from `lsn` into EE RAM at `dest`, through a host
// buffer as fileio's READ does.
@(private)
disc_read :: proc(lsn, sectors, dest: u32) {
	tmp := make([]u8, sectors * DISC_SECTOR, context.temp_allocator)
	disc_sectors(lsn, tmp)
	copy(mem.ram_slice(dest, u32(len(tmp))), tmp)
	gd_sector_load(.Ee, lsn, dest, tmp)
}

// Reads the sectors from `lsn` that fill buf, a whole number of them; what
// no file or image holds reads as zeros.
@(private)
disc_sectors :: proc(lsn: u32, buf: []u8) {
	sectors := len(buf) / DISC_SECTOR
	cd_spin()
	slice.zero(buf)
	if image.volume != 0 {
		if disc.read_at(&image, lsn, 0, buf) != len(buf) { // the rest stays zero
			fmt.eprintfln("cdvd: read of lsn %x (%d sectors) past the image", lsn, sectors)
		}
		return
	}
	found := false
	for e in disc_extents {
		if lsn < e.lsn || lsn >= e.lsn + e.sectors {continue}
		if f, _, err := disc_open(e.path); err == nil {
			_, _ = os.read_at(f, buf, i64(lsn - e.lsn) * DISC_SECTOR) // past the end stays zero
		}
		found = true
		break
	}
	if !found {fmt.eprintfln("cdvd: read of unplaced lsn %x (%d sectors)", lsn, sectors)}
}

// cdvdfsv N-commands. The EE library sends them without waiting and learns
// of completion from the RPC end callback. A read's data lands at once, but
// its RPC_END waits a read's time (CD_READ_EE): a game that
// starts a read and then records what it started must see the end after.
@(private)
cdvd_ncmd_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	w := ([^]u32)(raw_data(buf))
	switch fno {
	case 0x01: // Read {lsn, sectors, buffer, mode[4], align buffer, status}
		if buf[0xe] != 0 { // data pattern: 0x918- and 0x924-byte sectors
			fmt.eprintfln("cdvd: read with data pattern %d", buf[0xe])
			return false
		}
		if cpu.debug >= 1 {fmt.eprintfln("cdvd: read lsn %x sectors %d -> %08x", w[0], w[1], w[2])}
		disc_read(w[0], w[1], w[2])
		sif.call_hold = CD_READ_EE
		// The data went straight to the buffer: no unaligned head or tail
		// for the end callback to copy out of {size1, size2, dest1, dest2}.
		if w[4] != 0 {
			a := ([^]u32)(raw_data(mem.ram_slice(w[4], 8)))
			a[0], a[1] = 0, 0
		}
		w[0] = 1
	case 0x02: // CddaRead, packet as Read
		// ps2sdk's libcdvd reads no sectors, twice, before its first
		// command, to learn how large a block cdvdfsv writes back: it
		// goes on only if {size1, size2, dest1, dest2} are 0 each time.
		if w[1] != 0 {return false}
		if w[4] != 0 {slice.zero(mem.ram_slice(w[4], 16))}
		w[0] = 1
	case 0x05, 0x06, 0x08: // Seek {lsn}, Standby, Pause
		cd_spin()
		w[0] = 1
	case 0x07: // Stop
		iop_cd.stopped = true
		w[0] = 1
	case 0x09: w[0] = cd_stream(w[3], w[0], w[1], w[2]) // Stream {lsn, sectors, buffer, cmd, mode[3]}
	case 0x0d: // ReadIOPm {lsn, sectors, IOP buffer, mode[4]}: a Read into IOP memory
		if buf[0xe] != 0 {
			fmt.eprintfln("cdvd: IOP read with data pattern %d", buf[0xe])
			return false
		}
		if cpu.debug >= 1 {fmt.eprintfln("cdvd: IOP read lsn %x sectors %d -> %x", w[0], w[1], w[2])}
		cd_read_iop(w[0], w[1], w[2])
		sif.call_hold = CD_READ_EE
		w[0] = 1
	case 0x0e: w[0] = 2 // DiskReady (non-blocking): 2 is ready, 6 not ready
	case 0x0f:
		// ReadChain {{lsn, sectors, buffer}[65], mode[4], EE address of the
		// bytes read so far}: reads up to the first entry with a word of all
		// ones, 64 at most. A buffer's bit 0 set is one in IOP memory.
		if len(buf) < 788 {return false}
		if buf[782] != 0 {
			fmt.eprintfln("cdvd: read chain with data pattern %d", buf[782])
			return false
		}
		done: u32
		for k in 0 ..< 64 {
			e := w[k * 3:][:3]
			if e[0] == 0xffffffff || e[1] == 0xffffffff || e[2] == 0xffffffff {break}
			if cpu.debug >= 1 {fmt.eprintfln("cdvd: chain read lsn %x sectors %d -> %08x", e[0], e[1], e[2])}
			if e[2] & 1 != 0 {cd_read_iop(e[0], e[1], e[2] &~ 1)} else {disc_read(e[0], e[1], e[2])}
			done += e[1] * DISC_SECTOR
		}
		if w[196] != 0 {([^]u32)(raw_data(mem.ram_slice(w[196], 4)))[0] = done}
		sif.call_hold = CD_READ_EE
		w[0] = 1
	case: return false
	}
	return true
}

// Disc sectors into IOP memory.
@(private = "file")
cd_read_iop :: proc(lsn, sectors, at: u32) {
	sector: [DISC_SECTOR]u8
	for k in 0 ..< min(sectors, IOP_RAM_SIZE / DISC_SECTOR) {
		disc_sectors(lsn + k, sector[:])
		copy(iop_ram_at(at + k * DISC_SECTOR, DISC_SECTOR), sector[:])
	}
}

// cdvdfsv SearchFile {file[0x24], path[256], EE address of the request,
// layer}: the IOP writes the sceCdlFILE {lsn, size, name[16], date[8], flag}
// back over the start of the EE's request and returns 1 found, 0 not. The
// layout follows the size sent, as cdvdfsv's switch does: 0x12c adds the
// layer word; 0x128 has the flag and searches the first layer; any other
// size is the old library's {file[0x20], path[256], EE address}, written
// back without the flag word. Any nonzero layer is the second: cdvdfsv
// passes it on unchecked, and cdvdman's CD_newmedia and CdSearchFileInner
// add the second layer's start for every nonzero layer.
@(private)
cdvd_search_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	w := ([^]u32)(raw_data(buf))
	if fno != 0 || len(buf) < 0x12c {return false}
	file_size: u32 = 0x20
	layer := false
	switch send_size {
	case 0x12c:
		file_size, layer = CD_FILE, w[0x128 / 4] != 0
	case 0x128:
		file_size = CD_FILE
	}
	path := buf[file_size:][:0x100]
	file, found := cdvd_search(strings.truncate_to_byte(string(path), 0), u8(layer))
	if found {copy(mem.ram_slice(w[(file_size + 0x100) / 4], file_size), file[:file_size])}
	w[0] = u32(found)
	return true
}

// The sceCdlFILE {lsn, size, name[16], date[8], flag} of the disc file by
// its IOP name in a layer's volume, as sceCdSearchFile (layer 0) and
// sceCdLayerSearchFile write it; false when there is none.
@(private)
cdvd_search :: proc(name: string, layer: u8 = 0) -> (file: [0x24]u8, ok: bool) {
	found, path, has := disc_find(name, layer)
	if !has {
		fmt.eprintfln("cdvd: search \"%s\" not found", name)
		return {}, false
	}
	size := found.size
	fw := ([^]u32)(&file)
	fw[0], fw[1] = image.volume != 0 ? found.lba : disc_place(path, size), u32(size)
	gd_note(found, fw[0], name)
	// The ISO9660 name of the last component, version included.
	base := name[strings.last_index_any(name, "\\/") + 1:]
	copy(file[8:0x17], base)
	if cpu.debug >= 1 {fmt.eprintfln("cdvd: search \"%s\" -> lsn %x size %d", name, fw[0], size)}
	return file, true
}

// Emulated state, saved and restored by snapshots (snap.odin).
sif_snap :: proc() {
	core.snap_add(&sif)
	core.snap_add(&fileio)
	{
		context.allocator = core.host_allocator
		append(&core.state_checks, core.State_Check{&fileio, fileio_state_check})
	}
	core.snap_add(&iop_heap_last)
	core.snap_add(&sys_blocks)
	core.snap_add(&iop_loader)
	core.snap_add(&iop_sched)
	core.snap_add(&iop_sifcmd)
	core.snap_add(&iop_sd)
	core.snap_add(&iop_sdr)
	core.snap_add(&iop_timr)
	core.snap_add(&iop_cd)
	core.snap_add(&iop_vbl)
	core.snap_add(&iop_rpc)
	core.snap_add(&iop_wake_ee)
	iop_cpu_snap()
	th_snap()
	adx_snap()
}
