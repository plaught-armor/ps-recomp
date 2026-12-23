// Runs one IOP program of ps2autotests (an .irx, tests/ps2autotests/run.py)
// on the HLE's IOP and prints to stdout what it prints: the module is loaded
// and started as LOADFILE does it, and the machine then idles, its vblanks
// and the IOP's events run as they come, to the program's end marker or
// FRAMES vblanks.
package ps2autotests

import "core:fmt"
import "core:os"
import "core:strings"
import "ps:ps2"
import cpu "ps:ps2/cpu"
import iop "ps:ps2/iop"
import kernel "ps:ps2/kernel"

FRAMES :: 600

ended: bool

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintln("usage: ps2autotests <program.irx>")
		os.exit(2)
	}
	data, err := os.read_entire_file(os.args[1], context.allocator)
	if err != nil {
		fmt.eprintln("cannot read", os.args[1])
		os.exit(2)
	}
	ps2.init()
	iop.iop_irx = true
	iop.stdio_hook = proc(s: string) {
		fmt.print(s)
		if strings.contains(s, "-- TEST END") {ended = true}
	}
	path := fmt.tprint("host:", os.args[1], sep = "")
	id, _ := iop.iop_load(data, path, transmute([]u8)path)
	if id < 0 {fmt.eprintln("not loaded")}
	for !ended && kernel.k.frame < FRAMES {
		cpu.state.cycles = max(cpu.state.cycles, cpu.state.next_event)
		kernel.run_events()
	}
	os.exit(0 if ended else 1)
}
