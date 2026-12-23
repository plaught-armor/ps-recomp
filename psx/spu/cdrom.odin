// CD-ROM controller (0x1f801800-0x1f801803) reading raw 2352-byte sectors
// from the disc image.
package psx_spu

import "core:mem"
import "core:fmt"
import "core:os"
import "core:strings"

import "ps:core"
import "ps:core/disc"
import io "../io"
import cpu "../cpu"

@(private)
SECTOR_SIZE :: 2352
@(private)
PREGAP :: 150

// Command timings in CPU cycles.
@(private)
ACK_DELAY :: 25_000
@(private)
READ_RETRY :: 2_000

// Second response (INT2) times, counted from the first response's
// acknowledge. psx-spx's measured values where it has them; for commands
// that seek or spin the motor up psx-spx measured none, and PCSX-Redux's
// values stand in.
@(private)
GETID_DELAY :: 0x4a00
// Stop: the disc spins down, longer from double speed; a stopped drive
// answers at once.
@(private)
STOP_SINGLE_DELAY :: 0xd38aca
@(private)
STOP_DOUBLE_DELAY :: 0x18a6076
@(private)
STOPPED_DELAY :: 0x1d7b

// Milliseconds in CPU cycles.
@(private)
ms_cycles :: #force_inline proc(ms: u64) -> u64 {return io.CPU_HZ * ms / 1000}

// The head's move from LBA from to LBA to, PCSX-Redux's model: 3 us a
// sector of distance, plus 1 ms to settle for a read, or 167 ms for SeekL
// and SeekP, which settle and then read the position from the disc.
@(private)
seek_cycles :: proc(from, to: u32, reading: bool) -> u64 {
	distance := u64(from > to ? from - to : to - from)
	return distance * 3 * io.CPU_HZ / 1_000_000 + ms_cycles(1 if reading else 167)
}

@(private)
Cd_Int :: struct {
	kind:  u8,
	bytes: [dynamic]u8,
	delay: u64,
}

@(private)
cd: struct {
	disc:     disc.Disc,
	index:    u32,
	params:   [dynamic]u8,
	response: [dynamic]u8,
	resp_pos: int,
	queue:    [dynamic]Cd_Int,
	// The BIOS boot leaves every drive interrupt enabled and the game never
	// sets them, so the drive starts that way (zero made
	// libcd's first command time out, a black screen of about 950 frames).
	int_en:   u8,
	int_flag: u8,
	busy:     bool,
	motor:    bool,
	reading:  bool,
	playing:  bool,
	mode:     u8,
	setloc:   u32,
	// Setloc came after the last command that went to its position: Play and
	// ReadN with none go on from where the head is.
	located:  bool,
	// The next sector the head comes to.
	lba:      u32,
	sector:   [SECTOR_SIZE]u8,
	// The last read sector's header and subheader, for GetlocL; not valid
	// after a seek or a sector of audio.
	header:   [8]u8,
	header_ok: bool,
	// When the head came to rest (io's cycles), for GetlocP: it hovers over
	// the sectors before cd.lba, further from it after a SeekP.
	rest:     u64,
	rough:    bool,
	// Forward or Backward: the next jump's sectors, and the audio sectors
	// played since the last one.
	skip:     i32,
	skipped:  u32,
	// The report's side to give the peak of.
	side:     u32,
	// The door was opened since the last Getstat; the time it closes at.
	opened:   bool,
	closes:   u64,
	region:   u8,
	// The last sector whose subchannel Q was good (bad_q).
	last_q:   u32,
	// Sector being read out through the data FIFO.
	fifo:     [SECTOR_SIZE]u8,
	data:     []u8,
	data_pos: int,
	// A sector arrived since the data FIFO was last loaded.
	// Cycles a sector has waited for the CPU to take the one before.
	untaken: u64,
	fresh:    bool,
	// The last movie (STR) video sector read: its LBA and frame number.
	movie_lba:   u32,
	movie_frame: u32,
}

// Sectors whose subchannel Q fails its check, as an .sbi file next to the
// image lists them: GetlocP keeps the last good one. The disc's, not the
// drive's state.
@(private)
bad_q: map[u32]struct{}

// Open the disc image: a .cue sheet, or a single-track .bin or .iso.
cdrom_open :: proc(path: string) -> bool {
	cd.int_en = 0x1f
	return load_disc(path)
}

@(private)
load_disc :: proc(path: string) -> bool {
	d := disc.open(path) or_return
	if d.volume == 0 {
		fmt.eprintln("cdrom: no ISO9660 volume on", path)
		disc.close(&d)
		return false
	}
	if len(cd.disc.tracks) > 0 {disc.close(&cd.disc)}
	cd.disc = d
	cd.region = disc_region()
	load_sbi(path)
	return true
}

// How long the door stays open for a disc change, in milliseconds.
@(private)
DOOR_MS :: 1500

// Change the disc: the door opens, the disc at path goes in and the door
// closes, as a game that spans discs waits for. False, and the old disc
// stays, when path cannot be read.
cdrom_change :: proc(path: string) -> bool {
	busy := cd.reading || cd.playing
	load_disc(path) or_return
	fmt.eprintln("cdrom: changed to", path)
	cd.reading, cd.playing, cd.motor = false, false, false
	cd.skip = 0
	cd.lba, cd.setloc, cd.located, cd.header_ok = 0, 0, false, false
	cd.opened = true
	cd.closes = cpu.state.cycles + ms_cycles(DOOR_MS) * io.clock_mul
	io.unschedule(.Cdrom_Read)
	if busy {queue_int(5, 0, 0x16, 0x08)}
	return true
}

@(private)
door_open :: proc() -> bool {return cd.closes > cpu.state.cycles}

// The letter of the disc's region in GetID's string: A America, E Europe,
// I Japan. The licence text in sector 4 has it; a disc with none is taken by
// its executable's name, and one with neither is American.
@(private)
disc_region :: proc() -> u8 {
	buf: [2048]u8
	if disc.read(&cd.disc, 4, buf[:]) {
		text := string(buf[:128])
		if strings.contains(text, "Sony Computer") {
			switch {
			case strings.contains(text, "Euro"): return 'E'
			case strings.contains(text, "Amer"): return 'A'
			case strings.contains(text, "Inc"): return 'I'
			}
		}
	}
	if c, ok := disc.system_cnf(&cd.disc, context.temp_allocator); ok && len(c.serial) > 3 {
		switch c.serial[2] {
		case 'E': return 'E'
		case 'P', 'J': return 'I'
		}
	}
	return 'A'
}

// The .sbi next to an image: "SBI\0", then for each sector its time in BCD,
// a 1 and ten bytes of Q.
@(private)
load_sbi :: proc(path: string) {
	clear(&bad_q)
	dot := strings.last_index_byte(path, '.')
	if dot < 0 {return}
	f, err := disc.open_file(strings.concatenate({path[:dot], ".sbi"}, context.temp_allocator))
	if err != nil {return}
	defer os.close(f)
	buf: [4 + 14 * 1024]u8
	n, _ := os.read_at(f, buf[:], 0)
	if n < 4 || string(buf[:4]) != "SBI\x00" {return}
	for at := 4; at + 14 <= n; at += 14 {
		if lba := (unbcd(buf[at]) * 60 + unbcd(buf[at + 1])) * 75 + unbcd(buf[at + 2]); lba >= PREGAP {
			bad_q[lba - PREGAP] = {}
		}
	}
	fmt.eprintfln("cdrom: %d sectors in the .sbi", len(bad_q))
}

// The open disc image, for reading its files (disc.read_file).
disc_image :: proc() -> ^disc.Disc {
	return &cd.disc
}

// User data of a Mode 2 Form 1 sector: 2048 bytes after the 24-byte header.
DISC_DATA :: 2048
@(private = "file")
DISC_DATA_AT :: 24

// Read the user data of whole sectors from lba on into buf, a multiple of
// DISC_DATA long, outside of the drive's emulated timing (for port features
// that read game files themselves).
disc_read :: proc(lba: u32, buf: []u8) -> bool {
	assert(len(buf) % DISC_DATA == 0, "disc read not in whole sectors")
	raw: [SECTOR_SIZE]u8
	for i in 0 ..< len(buf) / DISC_DATA {
		if !read_sector(lba + u32(i), raw[:]) {
			return false
		}
		copy(buf[i * DISC_DATA:(i + 1) * DISC_DATA], raw[DISC_DATA_AT:DISC_DATA_AT + DISC_DATA])
	}
	return true
}

@(private)
read_sector :: proc(lba: u32, buf: []u8) -> bool {
	return disc.read_raw(&cd.disc, lba, buf)
}

@(private)
bcd :: #force_inline proc(v: u32) -> u8 {return u8((v / 10) << 4 | (v % 10))}
@(private)
unbcd :: #force_inline proc(v: u8) -> u32 {return u32(v >> 4) * 10 + u32(v & 0xf)}

@(private)
stat_byte :: proc() -> u8 {
	s: u8 = 0
	if cd.opened {
		s |= 0x10
	}
	if cd.motor {
		s |= 0x02
	}
	if cd.reading {
		s |= 0x20
	}
	if cd.playing {
		s |= 0x80
	}
	return s
}

@(private)
queue_int :: proc(kind: u8, delay: u64, bytes: ..u8) {
	it := Cd_Int {
		kind  = kind,
		delay = delay,
	}
	append(&it.bytes, ..bytes)
	if .Cdrom in core.trace.active {
		core.tracef(.Cdrom, "queue int%d delay %d %x", kind, delay, bytes)
	}
	append(&cd.queue, it)
	if len(cd.queue) == 1 && cd.int_flag == 0 {
		io.schedule(.Cdrom, delay)
	}
}

cdrom_event :: proc() {
	if len(cd.queue) == 0 || cd.int_flag != 0 {
		return
	}
	it := cd.queue[0]
	ordered_remove(&cd.queue, 0)
	clear(&cd.response)
	append(&cd.response, ..it.bytes[:])
	delete(it.bytes)
	cd.resp_pos = 0
	cd.int_flag = it.kind
	cd.busy = false
	if cd.int_en & it.kind != 0 {
		io.irq_raise(.Cdrom)
	}
}

// The movie (STR) frame most recently read from disc, and the LBA of its
// sector, which tells the movies apart; meaningful while movie_playing.
// Frames are read a little ahead of being shown.
movie_position :: proc() -> (lba, frame: u32) {
	return cd.movie_lba, cd.movie_frame
}

// Run when the drive starts reading at lba (data or XA); the game
// uses it to see which game file is being loaded.
read_start_hook: proc(lba: u32)

// Run after the drive's data is moved into RAM by DMA: the RAM address and
// byte count; the game uses it to see where a map's files land.
dma_cdrom_hook: proc(addr, size: u32)

@(private)
start_read :: proc() {
	// The first sector comes after the seek and one sector's read.
	to := cd.setloc if cd.located else cd.lba
	first := seek_cycles(cd.lba, to, true) + sector_cycles()
	cd.lba = to
	cd.located = false
	cd.skip = 0
	if read_start_hook != nil {
		read_start_hook(cd.lba)
	}
	cd.reading = true
	cd.playing = false
	io.unschedule(.Cdrom_Read)
	io.schedule(.Cdrom_Read, first)
}

// The drive is reading data for the CPU. Real-time XA audio does not count.
cd_loading :: proc() -> bool {
	return cd.reading && cd.mode & 0x40 == 0
}

// The drive plays sound: a CD-DA track, or a read of real-time XA audio.
cd_audio :: proc() -> bool {
	return cd.playing || cd.reading && cd.mode & 0x40 != 0
}

@(private)
sector_cycles :: proc() -> u64 {
	return cd.mode & 0x80 != 0 ? io.CPU_HZ / 150 : io.CPU_HZ / 75
}

// Pause's second response time, psx-spx's measured values: a drive that
// reads or plays takes far longer to stop at single speed than at double,
// and one already paused answers at once.
// Breath of Fire IV restarts its sound stream with Pause, Setloc and ReadN
// and runs its main loop every two vblanks, so this delay sets where the
// stream's sectors land against that loop. With a flat 30000 cycles the
// last body sector of a VAB arrived just after the loop had sent the ring
// to the SPU; the next VAB opened while that transfer was still unchecked,
// failed, and the stream restarted forever behind a white screen.
@(private)
pause_cycles :: proc() -> u64 {
	if !cd.reading && !cd.playing {
		return 0x1df2
	}
	return cd.mode & 0x80 != 0 ? 0x10bd93 : 0x21181c
}

// How long a read that plays XA audio waits for the CPU to take a sector.
@(private)
UNTAKEN_MAX :: io.CPU_HZ / 5

cdrom_read_event :: proc() {
	if cd.playing {
		play_sector()
		return
	}
	if !cd.reading {
		return
	}
	raw: [SECTOR_SIZE]u8 = ---
	if !read_sector(cd.lba, raw[:]) {
		if cd.int_flag != 0 || len(cd.queue) != 0 {
			io.schedule(.Cdrom_Read, READ_RETRY)
			return
		}
		fmt.eprintfln("cdrom: read past end of disc at LBA %d", cd.lba)
		cd.reading = false
		queue_int(5, 0, stat_byte() | 0x01, 0x04)
		return
	}
	t := disc.track_of(&cd.disc, cd.lba)
	if t != nil && t.audio && cd.mode & 0x01 != 0 {
		// Setmode's CD-DA bit: a read in an audio track plays it.
		cdda_sector(raw[:])
		next_sector()
		cd.header_ok = false
		return
	}
	// Real-time XA audio goes to the SPU, not the CPU, whether or not the
	// CPU has taken the last sector. With the filter on, an audio sector of
	// another file or channel goes nowhere.
	submode := raw[18]
	if (t == nil || !t.audio) && raw[15] == 2 && submode & 0x44 == 0x44 {
		adpcm := cd.mode & 0x40 != 0 && xa_wanted(raw[:])
		if adpcm {xa_sector(raw[:])}
		if adpcm || cd.mode & 0x08 != 0 {
			copy(cd.header[:], raw[12:20])
			cd.header_ok = true
			next_sector()
			return
		}
	}
	if cd.int_flag != 0 || len(cd.queue) != 0 {
		// The drive waits for the CPU here, so that no sector is lost to a
		// slow host. One that plays XA audio between sectors nobody takes
		// goes on past them, as the console's does past all.
		cd.untaken += READ_RETRY
		if cd.mode & 0x40 != 0 && cd.untaken >= UNTAKEN_MAX {
			next_sector()
			return
		}
		io.schedule(.Cdrom_Read, READ_RETRY)
		return
	}
	cd.untaken = 0
	cd.sector = raw
	if .Cdrom in core.trace.active {
		core.tracef(.Cdrom, "sector lba %d", cd.lba)
	}
	// A movie's video sectors (data sectors to the drive) begin 60 01 01 80,
	// with the frame number at +8.
	data := cd.sector[DISC_DATA_AT:]
	if (^u32le)(&data[0])^ == 0x80010160 {
		cd.movie_lba = cd.lba
		cd.movie_frame = u32((^u32le)(&data[8])^)
	}
	copy(cd.header[:], cd.sector[12:20])
	cd.header_ok = t == nil || !t.audio
	cd.fresh = true
	next_sector()
	queue_int(1, 0, stat_byte())
}

// The head is past the sector at cd.lba; the next one comes in its time.
@(private)
next_sector :: proc() {
	cd.lba += 1
	// From the due cycle: counted from the handling one, audio came a little
	// slower than the SPU takes it, and ran dry with a click now and then.
	io.schedule_period(.Cdrom_Read, sector_cycles())
}

// ---------------------------------------------------------------- CD-DA

// Sectors a Forward or Backward jumps over, and the sectors it plays between
// two jumps, for the 2200 forward and 2500 backward a second pcsx-redux's
// hardware tests measured.
@(private)
FORWARD_JUMP :: 195
@(private)
BACKWARD_JUMP :: 220
@(private)
SKIP_PLAYS :: 6

// The track the head is over: its place in cd.disc.tracks, and whether the
// head is still in the gap before its start.
@(private)
track_at :: proc(lba: u32) -> (i: int, gap: bool) {
	for t, k in cd.disc.tracks {
		if lba < t.start + t.sectors {return k, lba < t.start}
	}
	return len(cd.disc.tracks) - 1, false
}

// The time the disc took to play one sector.
@(private)
play_sector :: proc() {
	raw: [SECTOR_SIZE]u8
	last := cd.disc.tracks[len(cd.disc.tracks) - 1]
	if cd.lba >= last.start + last.sectors {
		play_end()
		return
	}
	i, gap := track_at(cd.lba)
	// Autopause: the head left the track it was in.
	if cd.mode & 0x02 != 0 && cd.skip == 0 && cd.lba > 0 {
		if was, was_gap := track_at(cd.lba - 1); was != i && !was_gap && cd.skipped > 0 {
			play_end()
			return
		}
	}
	// A data sector plays as silence.
	if gap || !cd.disc.tracks[i].audio || !read_sector(cd.lba, raw[:]) {raw = {}}
	if cd.skip != 0 {
		// Skipping plays its bits of sound at a quarter of the level.
		for k in 0 ..< SECTOR_SIZE / 2 {
			v := (^i16le)(&raw[k * 2])
			v^ /= 4
		}
	}
	peak := cdda_sector(raw[:])
	cd.header_ok = false
	report(peak)
	cd.skipped += 1
	if cd.skip != 0 && cd.skipped % SKIP_PLAYS == 0 {
		to := i64(cd.lba) + i64(cd.skip)
		cd.skip = FORWARD_JUMP if cd.skip > 0 else -BACKWARD_JUMP
		cd.lba = u32(clamp(to, i64(cd.disc.tracks[0].start), i64(last.start + last.sectors)))
	}
	next_sector()
}

// Play ran into the track's or the disc's end: the drive pauses and says so.
@(private)
play_end :: proc() {
	cd.playing = false
	cd.skip = 0
	rest(cd.lba, false)
	queue_int(4, 0, stat_byte())
}

// Play(track): from the track's start, or without one from Setloc's
// position or where the head is.
@(private)
play_start :: proc(track: u32) {
	to := cd.setloc if cd.located else cd.lba
	if track != 0 {
		to = cd.disc.tracks[min(int(track), len(cd.disc.tracks)) - 1].start
	}
	first := seek_cycles(cd.lba, to, true) + sector_cycles()
	cd.lba = to
	cd.located = false
	cd.skip, cd.skipped = 0, 0
	xa_clear()
	cd.playing, cd.reading, cd.motor = true, false, true
	io.unschedule(.Cdrom_Read)
	io.schedule(.Cdrom_Read, first)
}

// Setmode's report bit: every sixteenth of the frame count, the sector's time
// on the disc and in its track by turns, and one side's peak.
@(private)
report :: proc(peak: [2]u16) {
	cd.side ~= 1
	_, _, f := msf(cd.lba)
	if cd.mode & 0x04 == 0 || f & 0x0f != 0 || cd.int_flag != 0 || len(cd.queue) != 0 {
		return
	}
	track, index, rel := position(cd.lba)
	m, s, r := msf(cd.lba)
	if f & 0x10 != 0 {
		m, s, r = time_bcd(rel)
		s |= 0x80
	}
	p := peak[cd.side] | u16(cd.side) << 15
	queue_int(1, 0, stat_byte(), track, index, m, s, r, u8(p), u8(p >> 8))
}

// The head stops over lba.
@(private)
rest :: proc(lba: u32, rough: bool) {
	cd.lba = lba
	cd.rest = cpu.state.cycles
	cd.rough = rough
}

// The sector under the head: the one last read, or at rest one of the few
// it hovers over, before the target and a little past it, as a real head
// goes round and jumps back.
@(private)
head_at :: proc() -> u32 {
	if cd.reading || cd.playing {
		return cd.lba > 0 ? cd.lba - 1 : 0
	}
	turn := cpu.state.cycles - min(cd.rest, cpu.state.cycles)
	n := u32(turn / (u64(sector_cycles()) * io.clock_mul))
	back, span: u32 = 5, 10
	if cd.rough {back, span = 20, 20}
	at := i64(cd.lba) - i64(back) + i64(n % span)
	return u32(max(at, 0))
}

@(private)
cdrom_command :: proc(c: u8) {
	p := cd.params[:]
	if .Cdrom in core.trace.active {
		core.tracef(.Cdrom, "command %02x params %x", c, p)
	}
	cd.busy = true
	defer clear(&cd.params)
	if n := PARAMS[c] if c < len(PARAMS) else -1; n >= 0 && n != len(p) {
		cd_error(0x20)
		return
	}
	if door_open() {
		// No disc under the head: only the drive's own state answers.
		switch c {
		case 0x03, 0x06 ..= 0x09, 0x10, 0x11, 0x13 ..= 0x16, 0x1a, 0x1b, 0x1d, 0x1e:
			cd.opened = true
			queue_int(5, ACK_DELAY, stat_byte() | 0x01, 0x80)
			return
		}
	}
	switch c {
	case 0x01:
		queue_int(3, ACK_DELAY, stat_byte())
		if cd.opened && !door_open() {
			// Said once more, then the closed door shows.
			cd.opened = false
			cd.motor = true
		}
	case 0x02:
		if !is_bcd(p[0], 0x99) || !is_bcd(p[1], 0x59) || !is_bcd(p[2], 0x74) {
			cd_error(0x10)
			return
		}
		at := (unbcd(p[0]) * 60 + unbcd(p[1])) * 75 + unbcd(p[2])
		cd.setloc = at - PREGAP if at >= PREGAP else 0
		cd.located = true
		queue_int(3, ACK_DELAY, stat_byte())
	case 0x03:
		if len(p) > 1 || len(p) == 1 && !is_bcd(p[0], 0x99) {
			cd_error(0x20 if len(p) > 1 else 0x10)
			return
		}
		play_start(unbcd(p[0]) if len(p) == 1 else 0)
		queue_int(3, ACK_DELAY, stat_byte())
	case 0x04, 0x05:
		// Forward and Backward: only while playing.
		if !cd.playing {
			cd_error(0x80)
			return
		}
		queue_int(3, ACK_DELAY, stat_byte())
		jump: i32 = FORWARD_JUMP if c == 0x04 else -BACKWARD_JUMP
		again := cd.skip != 0 && (cd.skip > 0) == (jump > 0)
		cd.skip = cd.skip + jump if again else jump
		cd.skipped = 0 if !again else cd.skipped
	case 0x06, 0x1b:
		cd.motor = true
		queue_int(3, ACK_DELAY, stat_byte())
		// A read already under way goes on.
		if !cd.reading || cd.located {start_read()}
	case 0x07:
		// Spinning up from stopped takes PCSX-Redux's 2 s; a drive already
		// spinning has nothing to do and answers as a stopped drive's Stop.
		done: u64 = STOPPED_DELAY if cd.motor else ms_cycles(2000)
		cd.motor = true
		queue_int(3, ACK_DELAY, stat_byte())
		queue_int(2, done, stat_byte())
	case 0x08:
		done: u64 = STOPPED_DELAY
		if cd.motor {
			done = STOP_DOUBLE_DELAY if cd.mode & 0x80 != 0 else STOP_SINGLE_DELAY
		}
		queue_int(3, ACK_DELAY, stat_byte())
		cd.reading, cd.playing = false, false
		cd.motor = false
		cd.skip = 0
		rest(0, false)
		queue_int(2, done, stat_byte())
	case 0x09:
		queue_int(3, ACK_DELAY, stat_byte())
		done := pause_cycles()
		if cd.reading || cd.playing {rest(cd.lba, false)}
		if cd.playing {xa_clear()}
		cd.reading, cd.playing = false, false
		cd.skip = 0
		queue_int(2, done, stat_byte())
	case 0x0a:
		cd.mode = 0x20
		cd.reading, cd.playing = false, false
		cd.motor = true
		cd.skip = 0
		xa_set_muted(false)
		rest(0, false)
		// The spin-up reads the disc's first sectors.
		cd.header, cd.header_ok = {0x00, 0x02, 0x00, 0x02, 0, 0, 0x08, 0}, true
		cd.setloc, cd.located = 0, false
		queue_int(3, ACK_DELAY, stat_byte())
		queue_int(2, ms_cycles(120), stat_byte())
	case 0x0b, 0x0c:
		xa_set_muted(c == 0x0b)
		queue_int(3, ACK_DELAY, stat_byte())
	case 0x0d:
		xa_set_filter(p[0], p[1])
		queue_int(3, ACK_DELAY, stat_byte())
	case 0x0e:
		cd.mode = p[0]
		queue_int(3, ACK_DELAY, stat_byte())
	case 0x0f:
		queue_int(3, ACK_DELAY, stat_byte(), cd.mode, 0, xa.file, xa.chan)
	case 0x10:
		if !cd.header_ok {
			cd_error(0x80)
			return
		}
		h := cd.header
		queue_int(3, ACK_DELAY, h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
	case 0x11:
		cdrom_getlocp()
	case 0x12:
		// SetSession: the discs here have one session.
		switch p[0] {
		case 0:
			cd_error(0x10)
		case 1:
			queue_int(3, ACK_DELAY, stat_byte())
			cd.reading, cd.playing = false, false
			rest(0, false)
			queue_int(2, ms_cycles(1900), stat_byte())
		case:
			queue_int(3, ACK_DELAY, stat_byte())
			queue_int(5, ms_cycles(4000), stat_byte() | 0x04, 0x20)
		}
	case 0x13:
		queue_int(3, ACK_DELAY, stat_byte(), 1, bcd(u32(len(cd.disc.tracks))))
	case 0x14:
		if !is_bcd(p[0], 0x99) {
			cd_error(0x10)
			return
		}
		cdrom_gettd(unbcd(p[0]))
	case 0x15, 0x16:
		cd.reading, cd.playing = false, false
		cd.motor = true
		// PCSX-Redux waits 15 ms before the seek starts.
		done := ms_cycles(15) + seek_cycles(cd.lba, cd.setloc, false)
		rest(cd.setloc, c == 0x16)
		cd.located, cd.header_ok = false, false
		cd.skip = 0
		queue_int(3, ACK_DELAY, stat_byte())
		queue_int(2, done, stat_byte())
	case 0x19:
		sub := p[0] if len(p) > 0 else 0x20
		switch sub {
		case 0x04: // read the SCEx string, which restarts its counters
			cd.motor = true
			queue_int(3, ACK_DELAY, stat_byte())
		case 0x05: // the SCEx counters: total reads, then those that matched
			// A drive reads the SCEx string off the lead-in's wobble only;
			// the emulated head is always in the program area, so no read
			// matches. Anti-modchip checks (Legend of Dragoon's loader) ask
			// for this there and take a match for a modchip's injected one.
			// The attempts' rate is not modelled, so total stays 0 too.
			queue_int(3, ACK_DELAY, 0, 0)
		case 0x22: // the console's region, the disc's so that any game runs
			text := "for US/AEP" if cd.region == 'E' else "for Japan" if cd.region == 'I' else "for U/C"
			queue_int(3, ACK_DELAY, ..transmute([]u8)text)
		case: // 20h and the rest: the controller's version date
			queue_int(3, ACK_DELAY, 0x94, 0x09, 0x19, 0xc0)
		}
	case 0x1a:
		queue_int(3, ACK_DELAY, stat_byte())
		queue_int(2, GETID_DELAY, 0x02, 0x00, 0x20, 0x00, 'S', 'C', 'E', cd.region)
	case 0x1c:
		queue_int(3, ACK_DELAY, stat_byte())
	case 0x1d:
		cdrom_getq(p[0], p[1])
	case 0x1e:
		queue_int(3, ACK_DELAY, stat_byte())
		queue_int(2, ms_cycles(760), stat_byte())
	case:
		fmt.eprintfln("cdrom: unknown command %#02x", c)
		cd_error(0x40)
	}
}

// Parameters each command takes, -1 any.
@(private, rodata)
PARAMS := [0x20]int {
	0x01 = 0, 0x02 = 3, 0x03 = -1, 0x04 = 0, 0x05 = 0, 0x06 = 0, 0x07 = 0, 0x08 = 0, 0x09 = 0,
	0x0a = 0, 0x0b = 0, 0x0c = 0, 0x0d = 2, 0x0e = 1, 0x0f = 0, 0x10 = 0, 0x11 = 0, 0x12 = 1,
	0x13 = 0, 0x14 = 1, 0x15 = 0, 0x16 = 0, 0x19 = -1, 0x1a = 0, 0x1b = 0, 0x1c = 0, 0x1d = 2, 0x1e = 0,
	0x00 = -1, 0x17 = -1, 0x18 = -1, 0x1f = -1,
}

@(private)
cd_error :: proc(code: u8) {
	queue_int(5, ACK_DELAY, stat_byte() | 0x01, code)
}

@(private)
is_bcd :: proc(v, top: u8) -> bool {return v & 0x0f <= 9 && v <= top}

// GetQ(adr, point): an entry of the table of contents, in the lead-in.
@(private)
cdrom_getq :: proc(adr, point: u8) {
	last := cd.disc.tracks[len(cd.disc.tracks) - 1]
	q: [3]u8
	audio := false
	found := adr & 0x0f == 1
	switch {
	case point >= 1 && point <= 0x99 && is_bcd(point, 0x99) && int(unbcd(point)) <= len(cd.disc.tracks):
		t := cd.disc.tracks[unbcd(point) - 1]
		q[0], q[1], q[2] = msf(t.start)
		audio = t.audio
	case point == 0xa0: q = {0x01, 0x20, 0}
	case point == 0xa1: q = {bcd(u32(len(cd.disc.tracks))), 0, 0}
	case point == 0xa2:
		q[0], q[1], q[2] = msf(last.start + last.sectors)
		audio = last.audio
	case: found = false
	}
	queue_int(3, ACK_DELAY, stat_byte())
	cd.reading, cd.playing = false, false
	rest(0, false)
	if !found {
		queue_int(5, ms_cycles(8000), stat_byte() | 0x04, 0x04)
		queue_int(5, ms_cycles(2000), stat_byte() | 0x04, 0x40)
		return
	}
	queue_int(2, ms_cycles(1500), 0x01 if audio else 0x41, 0, point, 0, 0, 0, 0, q[0], q[1], q[2], 0)
}

@(private)
msf :: proc(lba: u32) -> (u8, u8, u8) {
	a := lba + PREGAP
	return bcd(a / 4500), bcd((a / 75) % 60), bcd(a % 75)
}

// A length of sectors as minutes, seconds and frames in BCD.
@(private)
time_bcd :: proc(n: u32) -> (u8, u8, u8) {
	return bcd(n / 4500), bcd((n / 75) % 60), bcd(n % 75)
}

// What subchannel Q says at lba: the track, its index (0 in the gap before
// it) and the time from its start, which counts down in the gap.
@(private)
position :: proc(lba: u32) -> (track, index: u8, rel: u32) {
	i, gap := track_at(lba)
	t := cd.disc.tracks[i]
	return bcd(u32(i + 1)), 0 if gap else 1, t.start - lba if gap else lba - t.start
}

@(private)
cdrom_getlocp :: proc() {
	cur := head_at()
	if cur not_in bad_q {cd.last_q = cur} else {cur = cd.last_q}
	track, index, rel := position(cur)
	rm, rs, rf := time_bcd(rel)
	am, as_, af := msf(cur)
	queue_int(3, ACK_DELAY, track, index, rm, rs, rf, am, as_, af)
}

@(private)
cdrom_gettd :: proc(track: u32) {
	lba: u32
	switch {
	case track == 0:
		last := cd.disc.tracks[len(cd.disc.tracks) - 1]
		lba = last.start + last.sectors
	case int(track) <= len(cd.disc.tracks):
		lba = cd.disc.tracks[track - 1].start
	case:
		queue_int(5, ACK_DELAY, stat_byte() | 0x01, 0x10)
		return
	}
	m, s, _ := msf(lba)
	queue_int(3, ACK_DELAY, stat_byte(), m, s)
}

@(private)
load_data_fifo :: proc(want: bool) {
	if !want {
		cd.data = nil
		cd.data_pos = 0
		return
	}
	// Requesting data while the FIFO still holds bytes continues where the
	// last transfer stopped: libcd reads the header and the payload with
	// separate DMAs. A new sector loads only once the FIFO is drained.
	if cd.data != nil && cd.data_pos < len(cd.data) {
		return
	}
	if !cd.fresh && cd.data != nil {
		return
	}
	cd.fresh = false
	// The FIFO is its own buffer: the drive keeps reading into cd.sector
	// while the CPU drains the previous sector.
	cd.fifo = cd.sector
	if cd.mode & 0x20 != 0 {
		cd.data = cd.fifo[12:SECTOR_SIZE]
	} else {
		cd.data = cd.fifo[24:24 + 2048]
	}
	cd.data_pos = 0
}

@(private)
data_byte :: proc() -> u8 {
	if cd.data_pos >= len(cd.data) {
		return 0
	}
	b := cd.data[cd.data_pos]
	cd.data_pos += 1
	return b
}

cdrom_read :: proc(reg: u32) -> u32 {
	switch reg {
	case 0:
		s := u8(cd.index)
		if len(cd.params) == 0 {
			s |= 0x08
		}
		if len(cd.params) < 16 {
			s |= 0x10
		}
		if cd.resp_pos < len(cd.response) {
			s |= 0x20
		}
		if cd.data_pos < len(cd.data) {
			s |= 0x40
		}
		if cd.busy {
			s |= 0x80
		}
		return u32(s)
	case 1:
		if cd.resp_pos < len(cd.response) {
			b := cd.response[cd.resp_pos]
			cd.resp_pos += 1
			return u32(b)
		}
		return 0
	case 2:
		return u32(data_byte())
	}
	if cd.index & 1 == 0 {
		return 0xe0 | u32(cd.int_en)
	}
	return 0xe0 | u32(cd.int_flag)
}

cdrom_write :: proc(reg, v: u32) {
	b := u8(v)
	switch reg {
	case 0:
		cd.index = v & 3
		return
	case 1:
		switch cd.index {
		case 0:
			cdrom_command(b)
		case 3:
			xa_set_volume(2, b)
		}
	case 2:
		switch cd.index {
		case 0:
			if len(cd.params) < 16 {
				append(&cd.params, b)
			}
		case 1:
			cd.int_en = b & 0x1f
		case 2:
			xa_set_volume(0, b)
		case 3:
			xa_set_volume(3, b)
		}
	case 3:
		switch cd.index {
		case 0:
			load_data_fifo(b & 0x80 != 0)
		case 1:
			cdrom_ack(b)
		case 2:
			xa_set_volume(1, b)
		case 3:
			xa_apply(b)
		}
	}
}

@(private)
cdrom_ack :: proc(b: u8) {
	cd.int_flag &= ~(b & 0x1f)
	if b & 0x40 != 0 {
		clear(&cd.params)
	}
	// A queued response comes its own delay after the acknowledge; one
	// queued without a delay (a sector's INT1) still waits 500 cycles.
	if cd.int_flag == 0 && len(cd.queue) > 0 {
		io.schedule(.Cdrom, max(cd.queue[0].delay, 500))
	}
}

dma_cdrom :: proc(c: ^io.Dma_Channel) {
	n := io.dma_words(c)
	a := c.madr & 0x1ffffc
	for _ in 0 ..< n {
		w := u32(data_byte()) | u32(data_byte()) << 8 | u32(data_byte()) << 16 | u32(data_byte()) << 24
		cpu.w32(a, w)
		a += 4
	}
	if dma_cdrom_hook != nil {
		dma_cdrom_hook(0x80000000 | c.madr & 0x1ffffc, n * 4)
	}
}

// The sound's and the drive's part of a PS1 state (psx/state.odin). The disc
// itself is the host's.
state_stream :: proc(s: ^core.State_Stream) {
	spu_sync()
	core.stream_plain(s, &spu)
	core.stream_plain(s, &xa)
	core.stream_plain(s, &reverb)
	// data is a part of fifo or nothing.
	data := [2]i64{i64(uintptr(raw_data(cd.data)) - uintptr(&cd.fifo)) if len(cd.data) > 0 else 0, i64(len(cd.data))}
	core.stream_plain(s, &data)
	queued := u32(len(cd.queue))
	core.stream_plain(s, &queued)
	core.stream_struct(s, &cd, mem.ptr_to_bytes(&cd.disc), mem.ptr_to_bytes(&cd.params), mem.ptr_to_bytes(&cd.response), mem.ptr_to_bytes(&cd.queue), mem.ptr_to_bytes(&cd.data))
	core.stream_dyn(s, &cd.params)
	core.stream_dyn(s, &cd.response)
	if s.load {
		if s.bad || data[0] < 0 || data[1] < 0 || data[0] + data[1] > SECTOR_SIZE {
			s.bad = true
			return
		}
		cd.data = cd.fifo[data[0]:][:data[1]]
		for &it in cd.queue {delete(it.bytes)}
		clear(&cd.queue)
		for _ in 0 ..< queued {append(&cd.queue, Cd_Int{})}
	}
	for &it in cd.queue {
		core.stream_plain(s, &it.kind)
		core.stream_plain(s, &it.delay)
		core.stream_dyn(s, &it.bytes)
	}
}
