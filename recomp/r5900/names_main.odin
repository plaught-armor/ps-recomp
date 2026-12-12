package r5900

// recomp --names: the map and report of names.odin's matcher.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "ps:core/coldsort"
import "core:strings"
import "../mips"

// Names the target (options o, an ELF or a disc's boot ELF) from the
// reference ELFs; writes the map to out ("" for none) and the report to
// stdout. check scores the map against the target's own symbols.
names_main :: proc(o: mips.Options, ref_paths: []string, out: string, check: bool) {
	t := name_target_load(o)
	refs := make([]Name_Ref, len(ref_paths))
	for p, i in ref_paths {
		refs[i] = name_ref_load(p)
		if len(refs[i].order) == 0 {mips.fail("%s: no FUNC symbols in its code", p)}
	}
	m := matcher_make(&t, refs)
	run_exact(&m)
	for round := 0; round < len(t.starts) + 1; round += 1 {
		if run_calls(&m) + run_groups(&m) == 0 {break}
	}
	b := strings.builder_make()
	raw_target, target_name := mips.read_exe(o)
	versions_line(&b, filepath.base(target_name), raw_target)
	for p in ref_paths {versions_line(&b, filepath.base(p), mips.read_file(p))}
	report(&b, &m, check ? raw_target : nil)
	fmt.print(strings.to_string(b))
	if out != "" {write_map(out, filepath.base(target_name), &m)}
}

@(private = "file")
versions_line :: proc(b: ^strings.Builder, name: string, raw: []u8) {
	v := mips.sdk_versions(raw)
	fmt.sbprintf(b, "sdk %s: %s\n", name, len(v) > 0 ? strings.join(v, ", ") : "no PsIIlib strings")
}

@(private = "file")
sorted_named :: proc(m: ^Matcher) -> []u32 {
	out := make([dynamic]u32, 0, len(m.named))
	for a in m.named {append(&out, a)}
	coldsort.sort(out[:])
	return out[:]
}

@(private = "file")
write_map :: proc(path, target: string, m: ^Matcher) {
	b := strings.builder_make()
	fmt.sbprintf(&b, "# Symbol map of %s: recomp --names, %d functions.\n", target, len(m.named))
	for a in sorted_named(m) {
		fmt.sbprintf(&b, "%s 0x%x\n", m.named[a].name, a)
	}
	if err := os.write_entire_file(path, transmute([]u8)strings.to_string(b)); err != nil {
		mips.fail("%s: %v", path, err)
	}
}

@(private = "file")
report :: proc(b: ^strings.Builder, m: ^Matcher, truth_raw: []u8) {
	tiers: map[string]int
	defer delete(tiers)
	for _, n in m.named {tiers[n.how] += 1}
	fmt.sbprintf(b, "identified: %d (exact %d, calls %d)\n", len(m.named), tiers["exact"], tiers["calls"])
	if truth_raw != nil {check_lines(b, m, truth_raw)}
	amb := make([dynamic]string, 0, len(m.ambiguous))
	for n in m.ambiguous {append(&amb, n)}
	coldsort.sort(amb[:])
	fmt.sbprintf(b, "ambiguous: %d\n", len(amb))
	for n in amb {
		u := m.ambiguous[n]
		fmt.sbprintf(b, "  %-40s %s:", n, u.reason)
		for c, i in u.cands {
			if i == 8 {break}
			fmt.sbprintf(b, " 0x%06x", c)
		}
		fmt.sbprintln(b)
	}
	fmt.sbprintln(b, "every identified function:")
	for a in sorted_named(m) {
		n := m.named[a]
		fmt.sbprintf(b, "  0x%06x %-40s %s: %s\n", a, n.name, n.how, n.detail)
	}
}

// The map against the target's own FUNC symbols, right and wrong per tier.
// Renamed: the SDK gave a static function a library prefix between
// versions (cd_callback in 2.2 is _sceCd_cd_callback in 2.7), so one name
// is the other behind "sce<Lib>_"; same function, other name.
@(private = "file")
check_lines :: proc(b: ^strings.Builder, m: ^Matcher, raw: []u8) {
	truth: map[u32][dynamic]string
	for s in mips.elf_symtab(raw) {
		if s.kind != mips.STT_FUNC {continue}
		if s.value not_in truth {truth[s.value] = {}}
		append(&truth[s.value], mips.canonical(s.name))
	}
	fmt.sbprintln(b, "check against the target's symbols:")
	for how in ([]string{"exact", "calls"}) {
		right := 0
		wrong, renamed: [dynamic]string
		for a in sorted_named(m) {
			n := m.named[a]
			if n.how != how {continue}
			if a in truth && slice.contains(truth[a][:], mips.canonical(n.name)) {
				right += 1
				continue
			}
			is := strings.join(truth[a][:], ", ") if a in truth else "no symbol"
			line := fmt.aprintf("0x%06x %s (is %s)", a, n.name, is)
			if a in truth && sdk_renamed(truth[a][:], mips.canonical(n.name)) {
				append(&renamed, line)
			} else {
				append(&wrong, line)
			}
		}
		fmt.sbprintf(b, "  %s: %d right, %d renamed, %d wrong\n", how, right, len(renamed), len(wrong))
		for w in renamed {fmt.sbprintf(b, "    renamed %s\n", w)}
		for w in wrong {fmt.sbprintf(b, "    wrong %s\n", w)}
	}
}

@(private = "file")
sdk_renamed :: proc(truth: []string, name: string) -> bool {
	prefixed :: proc(long, short: string) -> bool {
		return strings.has_prefix(long, "sce") && strings.has_suffix(long, short) && len(long) > len(short) && long[len(long) - len(short) - 1] == '_' && strings.index_byte(long[:len(long) - len(short) - 1], '_') < 0
	}
	for t in truth {
		if prefixed(t, name) || prefixed(name, t) {return true}
	}
	return false
}
