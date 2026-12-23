// A port of one game on play (docs/porting.md, "On the web"): play's own
// run of a disc, with the port's setup and hooks when the disc is the
// port's, and none when it is not, which it says. The web build of a port is
// play's with a main package that calls run_port, so it carries no code or
// data of the game: both come from the player's disc, which play converts in
// the page. A native port recompiles the game instead (psx.run).
package play

import "core:crypto/legacy/sha1"
import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:strings"
import "ps:core"
import "ps:core/disc"
import "ps:recomp/mips"

// What run_port needs from a port of a PS1 game.
Port :: struct {
	// The game's name, and the disc it is for: the serial (SLUS-01324) and
	// what to call that release in a message ("the US release").
	name, serial, release: string,
	// The executable's SHA-1, in lower-case hex; "" takes any with the serial.
	exe_sha1:              string,
	// The recompiler's tables, as text (`#load(..., string)`): its options
	// file, of which the web takes code_lo and code_hi, and its funcs and
	// patches files; "" none. They hold addresses, not the game's code. The
	// functions the port hooks belong in funcs, so that each starts a
	// function of the converted code.
	recomp:                string,
	funcs, patches:        string,
	// As psx.Boot's.
	setup, hooks:          proc() -> bool,
}

// run's exit status for a disc that is not the port's: the page says so and
// starts nothing else.
PORT_REFUSED :: 3

// The port this process runs, nil for play itself.
@(private)
port: ^Port

@(private = "file")
port_disc_dir: string

// run (main.odin), as the port p.
run_port :: proc(args: []string, p: ^Port) -> int {
	port = p
	return run(args)
}

// The disc's directory, where the player's data for it is kept: the port's
// own files (its settings, say) go there too. Set before setup runs.
port_dir :: proc() -> string {return port_disc_dir}

// The settings the page's form gave this run (PORT_SET, web/port.js), one
// `key=value` a line, what the keys mean being the port's. Temp allocated.
port_settings :: proc() -> [][2]string {
	out := make([dynamic][2]string, context.temp_allocator)
	text := core.env("PORT_SET")
	for l in strings.split_lines_iterator(&text) {
		k, _, v := strings.partition(l, "=")
		if k != "" {append(&out, [2]string{k, v})}
	}
	return out[:]
}

// Whether the disc in image, of serial, is the port's; a message when it is
// not. PORT_ANY_EXE=1 takes any executable of the serial (the tests').
@(private)
port_takes :: proc(p: ^Port, image: string, cnf: disc.System_Cnf) -> bool {
	what := "has no serial" if cnf.serial == "" else fmt.tprintf("is %s", cnf.serial)
	if cnf.serial != p.serial {
		fmt.eprintfln("port: this page plays %s, %s (%s). The disc you picked %s.", p.name, p.release, p.serial, what)
		return false
	}
	if p.exe_sha1 == "" || core.env("PORT_ANY_EXE") == "1" {return true}
	d, opened := disc.open(image)
	if !opened {return false}
	defer disc.close(&d)
	exe, read := disc.read_file(&d, cnf.boot, context.temp_allocator)
	if !read {
		fmt.eprintfln("port: cannot read %s from the disc.", cnf.boot)
		return false
	}
	ctx: sha1.Context
	digest: [sha1.DIGEST_SIZE]u8
	sha1.init(&ctx)
	sha1.update(&ctx, exe)
	sha1.final(&ctx, digest[:])
	b := strings.builder_make(context.temp_allocator)
	for x in digest {fmt.sbprintf(&b, "%02x", x)}
	if strings.to_string(b) != p.exe_sha1 {
		fmt.eprintfln("port: the disc you picked is a %s, but not %s of %s: its program differs (a patched or damaged copy?).", p.serial, p.release, p.name)
		return false
	}
	return true
}

// The part of the native blob's key set that names the port's tables, so a
// port that changes them converts again; "" for play itself.
@(private)
port_key :: proc() -> string {
	if port == nil {return ""}
	h := xxhash.XXH3_64_default(transmute([]u8)strings.concatenate({port.recomp, "\x00", port.funcs, "\x00", port.patches}, context.temp_allocator))
	return fmt.tprintf("port %016x", h)
}

// The port's tables into the conversion's options o, each a file beside
// out; port_options_done removes them.
@(private)
port_options :: proc(o: ^mips.Options, out: string) -> bool {
	if port == nil {return true}
	for text, i in ([3]string{port.recomp, port.funcs, port.patches}) {
		if text == "" {continue}
		path := strings.concatenate({out, PORT_FILES[i]})
		if err := os.write_entire_file(path, transmute([]u8)text); err != nil {
			fmt.eprintln("play: cannot write", path, err)
			return false
		}
		switch i {
		case 0:
			t := mips.load_options(path)
			for key in ([2]string{"code_lo", "code_hi"}) {
				if v, ok := t.values[key]; ok {o.values[key] = v}
			}
		case 1: o.values["funcs"] = path
		case 2: o.values["patches"] = path
		}
	}
	return true
}

@(private)
port_options_done :: proc(out: string) {
	if port == nil {return}
	for s in PORT_FILES {os.remove(strings.concatenate({out, s}, context.temp_allocator))}
}

@(private = "file", rodata)
PORT_FILES := [3]string{".recomp.tsv", ".funcs.tsv", ".patches.tsv"}

// Where the port's files for this disc are (port_dir).
@(private)
port_begin :: proc(dir: string) {port_disc_dir = dir}
