// PS2 debug session test (ps2/host/record.odin): a session replayed gives
// the emulated pads, vblank by vblank, the record had, and a record that
// lost one entry does not.
//
// The test runs itself as a child, headless, which drives the host's vblank
// (as tests/host_frames does) and prints the pads after each one. Headless
// runs read no host input, so a child's pads come from its replay alone:
//   1. replay SOURCE (button, stick and plug changes for 2 players) while
//      recording the session to <tmp>/a;
//   2. replay <tmp>/a/input.rec: its pads must equal step 1's, which must
//      show SOURCE's changes;
//   3. replay <tmp>/a/input.rec without its first button entry: its pads
//      must differ.
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "ps:core"
import "ps:ps2/iop"
import ps2_host "ps:ps2/host"
import "ps:ps2/kernel"
import "ps:tests/capture"

@(private = "file")
FRAMES :: 30

// The session the first child replays: player 1 presses, holds and lets go
// of buttons and moves its sticks; player 2 plugs in at vblank 15.
@(private = "file")
SOURCE :: "V 1\nN 1 1\nI 3 1\nI 7 0\nI 9 5 2\nS 12 3f000000 00000000 00000000 bf800000\nN 15 3\nI 20 4000\nS 22 00000000 00000000 00000000 00000000\nI 25 0 2\nE 30 0\n"

main :: proc() {
	if len(os.args) == 2 {
		child(os.args[1])
	}
	if !run_all() {
		os.exit(1)
	}
	fmt.println("ok ps2_record")
}

@(private = "file")
run_all :: proc() -> bool {
	tmp, err := os.make_directory_temp("", "ps2_record", context.temp_allocator)
	if err != nil {
		fmt.eprintln("FAIL ps2_record: no temp dir:", err)
		return false
	}
	defer os.remove_all(tmp)
	source, _ := filepath.join({tmp, "source.rec"}, context.temp_allocator)
	session, _ := filepath.join({tmp, "a"}, context.temp_allocator)
	rec, _ := filepath.join({session, "input.rec"}, context.temp_allocator)
	cut, _ := filepath.join({tmp, "cut.rec"}, context.temp_allocator)
	if os.write_entire_file(source, transmute([]u8)string(SOURCE)) != nil {
		fmt.eprintln("FAIL ps2_record: cannot write", source)
		return false
	}
	first := run(source, session) or_return
	// SOURCE's changes reach the pads: player 1 presses a button from
	// vblank 3 to 6, player 2 is plugged in from vblank 15.
	lines := strings.split_lines(strings.trim_space(first), context.temp_allocator)
	pads := proc(line: string) -> string {_, _, p := strings.partition(line, " "); return p}
	if len(lines) != FRAMES - 1 || pads(lines[2]) == pads(lines[1]) || pads(lines[6]) != pads(lines[1]) ||
	   strings.contains(lines[13], " 2:") || !strings.contains(lines[14], " 2:") {
		fmt.eprintfln("FAIL ps2_record: the replay of the source left no mark on the pads:\n%s", first)
		return false
	}
	again := run(rec, "") or_return
	if again != first {
		fmt.eprintfln("FAIL ps2_record: the session's replay differs from its record\nrecord:\n%s\nreplay:\n%s", first, again)
		return false
	}
	text, rerr := os.read_entire_file(rec, context.temp_allocator)
	if rerr != nil {
		fmt.eprintln("FAIL ps2_record: no record made:", rerr)
		return false
	}
	at := strings.index(string(text), "\nI ")
	if at < 0 || !strings.contains(string(text), "\nE 30 0\n") {
		fmt.eprintfln("FAIL ps2_record: the record has no button entry or no end:\n%s", text)
		return false
	}
	end := strings.index_byte(string(text[at + 1:]), '\n') + at + 1
	lost := strings.concatenate({string(text[:at]), string(text[end:])}, context.temp_allocator)
	if os.write_entire_file(cut, transmute([]u8)lost) != nil {
		fmt.eprintln("FAIL ps2_record: cannot write", cut)
		return false
	}
	if mutated := run(cut, "") or_return; mutated == first {
		fmt.eprintln("FAIL ps2_record: a record without its first button entry replays the same")
		return false
	}
	return true
}

// Run a child replaying replay, recording to record unless it is "", and
// return what it printed.
@(private = "file")
run :: proc(replay, record: string) -> (string, bool) {
	os.set_env(core.env_name("HEADLESS"), "1")
	os.set_env(core.env_name("FRAMES"), fmt.tprint(FRAMES))
	os.set_env(core.env_name("SW"), "1") // no Vulkan device needed
	os.set_env(core.env_name("REPLAY"), replay)
	os.set_env(core.env_name("DEBUG_DIR"), record)
	self, err := os.get_executable_path(context.temp_allocator)
	state: os.Process_State
	out, errs: []u8
	if err == nil {
		state, out, errs, err = capture.exec({command = {self, "child"}}, context.temp_allocator)
	}
	if err != nil || !state.exited || state.exit_code != 0 {
		fmt.eprintfln("FAIL ps2_record: child replaying %s: status %d %v, stderr:\n%s", replay, state.exit_code, err, errs)
		return "", false
	}
	return string(out), true
}

// Drive the host's vblank, printing the pads after each; the host exits
// at FRAMES.
@(private = "file")
child :: proc(name: string) -> ! {
	if name != "child" || !ps2_host.platform_init("ps2_record") {os.exit(2)}
	for i in 1 ..= FRAMES + 3 {
		kernel.vblank_hook()
		fmt.print(i)
		for p, n in iop.pads {
			if !p.connected {continue}
			fmt.printf(" %d:%04x:%02x%02x%02x%02x", n + 1, transmute(u16)p.buttons, p.axes[0], p.axes[1], p.axes[2], p.axes[3])
		}
		fmt.println()
		os.flush(os.stdout)
	}
	os.exit(1)
}
