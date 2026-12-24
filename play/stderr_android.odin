#+build linux:android
// stderr on Android goes to logcat through a pipe of the app's own, which
// keeps its last lines: a game that fails to start shows them in a dialog
// (main_android.odin) before the activity closes, as the app has no
// console to read them on.
package play

import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sys/android"
import "core:sys/posix"
import "core:thread"
import "core:time"

// The lines kept, each cut to TAIL_WIDTH bytes.
@(private = "file")
TAIL_LINES :: 3
@(private = "file")
TAIL_WIDTH :: 256
// And those kept for a report: a game's first lines and its last.
@(private = "file")
LOG_FIRST :: 60
@(private = "file")
LOG_LAST :: 100

// A line stderr_tail writes to learn when every line before it has been
// read: counted, not logged or kept.
@(private = "file")
TAIL_MARK :: "\x01"

@(private = "file")
tail: struct {
	lock:  sync.Mutex,
	lines: [TAIL_LINES][TAIL_WIDTH]u8,
	lens:  [TAIL_LINES]int,
	next:  int, // the slot the next line goes in, the oldest kept
	marks: int, // TAIL_MARK lines read (atomic)
	log:   [LOG_FIRST + LOG_LAST][TAIL_WIDTH]u8,
	width: [LOG_FIRST + LOG_LAST]int,
	n:     int, // lines in all: the first LOG_FIRST stay, the others take turns
	slow:  int, // lines naming code left to the interpreter: a game has over a thousand, so they are counted only
}

// Replace stderr (logcat's pipe, android.redirect_stdio_to_logcat) with a
// pipe a thread reads into logcat, at .WARN as that one does, keeping the
// last lines; false, with stderr left as it was, when it cannot.
stderr_tail_init :: proc() -> bool {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK {return false}
	if thread.create_and_start_with_poly_data(fds[0], stderr_forward, self_cleanup = true) == nil {
		posix.close(fds[0])
		posix.close(fds[1])
		return false
	}
	posix.dup2(fds[1], 2)
	posix.close(fds[1])
	return true
}

// stderr's last lines, oldest first, once every line written before the
// call has been read (waiting at most a second; "" when nothing keeps them).
stderr_tail :: proc(allocator := context.temp_allocator) -> string {
	want := sync.atomic_load(&tail.marks) + 1
	fmt.eprintln(TAIL_MARK)
	for _ in 0 ..< 100 {
		if sync.atomic_load(&tail.marks) >= want {break}
		time.sleep(10 * time.Millisecond)
	}
	sync.guard(&tail.lock)
	b := strings.builder_make(allocator)
	for i in 0 ..< TAIL_LINES {
		s := (tail.next + i) % TAIL_LINES
		if tail.lens[s] == 0 {continue}
		if strings.builder_len(b) > 0 {strings.write_byte(&b, '\n')}
		strings.write_bytes(&b, tail.lines[s][:tail.lens[s]])
	}
	return strings.to_string(b)
}

// Read the pipe until it closes, a line at a time; a line longer than the
// buffer goes in pieces.
@(private = "file")
stderr_forward :: proc(fd: posix.FD) {
	buf: [1024]u8
	n := 0
	for {
		got := posix.read(fd, raw_data(buf[n:]), c.size_t(len(buf) - 1 - n))
		if got <= 0 {break}
		n += int(got)
		start := 0
		for i in 0 ..< n {
			if buf[i] != '\n' {continue}
			buf[i] = 0
			stderr_line(buf[start:i])
			start = i + 1
		}
		if start == 0 && n == len(buf) - 1 {
			buf[n] = 0
			stderr_line(buf[:n])
			n = 0
			continue
		}
		copy(buf[:], buf[start:n])
		n -= start
	}
	posix.close(fd)
}

// One line, NUL-terminated just past its end: logged and kept, or counted
// when it is TAIL_MARK.
@(private = "file")
stderr_line :: proc(line: []u8) {
	if string(line) == TAIL_MARK {
		sync.atomic_add(&tail.marks, 1)
		return
	}
	android.__android_log_write(.WARN, "ps-recomp", cstring(raw_data(line)))
	sync.guard(&tail.lock)
	k := min(len(line), TAIL_WIDTH)
	copy(tail.lines[tail.next][:], line[:k])
	tail.lens[tail.next] = k
	tail.next = (tail.next + 1) % TAIL_LINES
	if strings.contains(string(line), "interpreting ") {
		tail.slow += 1
		return
	}
	at := tail.n if tail.n < LOG_FIRST else LOG_FIRST + (tail.n - LOG_FIRST) % LOG_LAST
	copy(tail.log[at][:], line[:k])
	tail.width[at] = k
	tail.n += 1
}

// The lines kept for a report (report_log).
stderr_log :: proc(allocator := context.temp_allocator) -> string {
	sync.guard(&tail.lock)
	b := strings.builder_make(allocator)
	for i in 0 ..< min(tail.n, LOG_FIRST) {
		strings.write_bytes(&b, tail.log[i][:tail.width[i]])
		strings.write_byte(&b, '\n')
	}
	rest := tail.n - LOG_FIRST
	if rest > LOG_LAST {fmt.sbprintfln(&b, "(%d lines left out)", rest - LOG_LAST)}
	for i in max(rest - LOG_LAST, 0) ..< max(rest, 0) {
		at := LOG_FIRST + i % LOG_LAST
		strings.write_bytes(&b, tail.log[at][:tail.width[at]])
		strings.write_byte(&b, '\n')
	}
	if tail.slow > 0 {fmt.sbprintfln(&b, "(and %d functions named that ran in the interpreter)", tail.slow)}
	return strings.to_string(b)
}
