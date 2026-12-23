// WGSL to SPIR-V for the compute GS (ps2/gs/gsc.odin). The shaders are the
// WebGPU GS's own files, web/gs-gpu-*.wgsl, unchanged, so what one learns
// the other has.
//
// web/gs-gpu.js puts a prelude before them that says which state fields a
// pipeline has compiled in, and makes a module a pipeline. Vulkan compiles
// from SPIR-V, made here once, so the prelude's constants are
// specialization constants instead: ids 0 and 1 the fields' values, 2 and 3
// the bits the pipeline's states disagree on, 4 the FLAG_ bits. naga writes
// no specialization constants, so the prelude returns numbers found nowhere
// else, whose OpConstant is made an OpSpecConstant afterwards.
//
//     gsc-shaders <web dir> <out dir> <gsc_fields.odin>
use naga::back::spv;
use naga::proc::{BoundsCheckPolicies, BoundsCheckPolicy};
use naga::valid::{Capabilities, ValidationFlags, Validator};
use std::fmt::Write;
use std::fs;

const MARKS: [u32; 5] = [0xe5c0_a001, 0xe5c0_b003, 0xe5c0_d007, 0xe5c0_c00b, 0xe5c0_f00d];
// WIDE says which module a batch's pipeline is made from: no shader asks.
const FLAGS: [&str; 9] = ["SOFT", "BIGTRI", "HAS_TRI", "SNAP", "NEEDF", "NEEDZ", "GENERIC", "ORDERED", "WIDE"];

struct Field {
	name: String,
	word: u32,
	shift: u32,
	bits: u32,
}

// The SPEC table of gs-gpu.js: lines of NAME: [word, shift, bits].
fn fields(js: &str) -> Vec<Field> {
	let from = js.find("const SPEC = {").expect("gs-gpu.js has no SPEC");
	let body = &js[from..];
	let body = &body[..body.find("};").unwrap()];
	let mut out = Vec::new();
	for line in body.lines().skip(1) {
		let line = line.split("//").next().unwrap().trim();
		if line.is_empty() {
			continue;
		}
		let (name, rest) = line.split_once(": [").expect("a SPEC line this does not know");
		let n: Vec<u32> = rest.trim_end_matches([']', ',']).split(',').map(|v| v.trim().parse().unwrap()).collect();
		assert_eq!(n.len(), 3, "{line}");
		out.push(Field { name: name.into(), word: n[0], shift: n[1], bits: n[2] });
	}
	assert!(out.len() > 20);
	out
}

fn prelude(fields: &[Field]) -> String {
	let mut s = String::new();
	for (i, m) in MARKS.iter().enumerate() {
		writeln!(s, "fn SP{i}() -> u32 {{return {m}u;}}").unwrap();
	}
	for (i, f) in FLAGS.iter().enumerate() {
		if *f != "NEEDF" && *f != "NEEDZ" {
			writeln!(s, "fn {f}() -> bool {{return (SP4() & {}u) != 0u;}}", 1 << i).unwrap();
		}
	}
	for f in fields {
		let (w, sh, m) = (f.word, f.shift, (1u32 << f.bits) - 1);
		// A batch's frame and depth formats are its own, not a state's.
		let batch = f.name == "FPSM" || f.name == "ZPSM";
		let live = if batch { "U.a" } else { ["gA", "gB"][w as usize] };
		writeln!(
			s,
			"fn F_{}() -> u32 {{if (((SP{} >> {sh}u) & {m}u) != 0u) {{return ({live} >> {sh}u) & {m}u;}} return (SP{} >> {sh}u) & {m}u;}}",
			f.name,
			format!("{}()", w + 2),
			format!("{w}()"),
		)
		.unwrap();
	}
	s += "fn F_FB32() -> u32 {return u32((F_FPSM() & 2u) == 0u);}\n";
	s += "fn F_FB24() -> u32 {return u32((F_FPSM() & 3u) == 1u);}\n";
	for (f, bit, u) in [("NEEDF", 4, 1), ("NEEDZ", 5, 2)] {
		writeln!(s, "fn {f}() -> bool {{if (GENERIC()) {{return (U.b & {u}u) != 0u;}} return (SP4() & {}u) != 0u;}}", 1 << bit).unwrap();
	}
	s
}

// The names gs-gpu.js declares as constants, called instead.
fn calls(src: &str) -> String {
	let mut out = String::new();
	for line in src.lines() {
		let code = line.split("//").next().unwrap();
		let mut word = String::new();
		for c in code.chars().chain(['\n']) {
			if c.is_ascii_alphanumeric() || c == '_' {
				word.push(c);
				continue;
			}
			out += &word;
			if ["SOFT", "BIGTRI", "HAS_TRI", "SNAP", "ORDERED"].contains(&word.as_str()) {
				out += "()";
			}
			word.clear();
			out.push(c);
		}
	}
	out
}

fn compile(name: &str, src: &str, zero: bool) -> Vec<u32> {
	let module = naga::front::wgsl::parse_str(src).unwrap_or_else(|e| panic!("{name}: {}", e.emit_to_string(src)));
	let info = Validator::new(ValidationFlags::all(), Capabilities::empty())
		.validate(&module)
		.unwrap_or_else(|e| panic!("{name}: {}", e.emit_to_string(src)));
	let options = spv::Options {
		lang_version: (1, 3),
		flags: spv::WriterFlags::empty(),
		// Every index is masked to local memory or the host's own offset.
		bounds_check_policies: BoundsCheckPolicies {
			index: BoundsCheckPolicy::Unchecked,
			buffer: BoundsCheckPolicy::Unchecked,
			image_load: BoundsCheckPolicy::Unchecked,
			binding_array: BoundsCheckPolicy::Unchecked,
		},
		// The tiles' halves are written before they are read; copy's words
		// are not.
		zero_initialize_workgroup_memory: if zero {
			spv::ZeroInitializeWorkgroupMemoryMode::Polyfill
		} else {
			spv::ZeroInitializeWorkgroupMemoryMode::None
		},
		..Default::default()
	};
	layouts(&spv::write_vec(&module, &info, &options, None).unwrap_or_else(|e| panic!("{name}: {e}")))
}

// The shaders' bindings by gsc_vulkan.odin's layout. WGSL wants one for each
// way a buffer is declared: the arena as words and as fours (1 and 5), what
// the setup makes (6 and 8) and the bins' lists (9 and 10) written and read.
const BINDINGS: [u32; 11] = [0, 1, 2, 3, 4, 1, 5, 6, 5, 7, 7];

// naga gives every array and struct a buffer's layout, which is only valid
// on a type that is in a buffer (VUID-StandaloneSpirv-None-10684); drivers
// that check refuse the module. Drops it from the others.
fn layouts(words: &[u32]) -> Vec<u32> {
	const TYPE_ARRAY: u32 = 28;
	const TYPE_RUNTIME_ARRAY: u32 = 29;
	const TYPE_STRUCT: u32 = 30;
	const TYPE_POINTER: u32 = 32;
	const DECORATE: u32 = 71;
	const MEMBER_DECORATE: u32 = 72;
	const LAYOUT: [u32; 4] = [4, 5, 6, 7]; // RowMajor, ColMajor, ArrayStride, MatrixStride
	const OFFSET: u32 = 35;
	const BINDING: u32 = 33;
	const BUFFERS: [u32; 2] = [2, 12]; // Uniform, StorageBuffer
	let mut ops = Vec::new();
	let mut at = 5;
	while at < words.len() {
		let n = (words[at] >> 16) as usize;
		ops.push(&words[at..at + n]);
		at += n;
	}
	let mut parts = std::collections::HashMap::new();
	let (mut inside, mut outside) = (Vec::new(), Vec::new());
	for op in &ops {
		match op[0] & 0xffff {
			TYPE_ARRAY | TYPE_RUNTIME_ARRAY => drop(parts.insert(op[1], &op[2..3])),
			TYPE_STRUCT => drop(parts.insert(op[1], &op[2..])),
			TYPE_POINTER if BUFFERS.contains(&op[2]) => inside.push(op[3]),
			TYPE_POINTER => outside.push(op[3]),
			_ => {}
		}
	}
	let reach = |mut todo: Vec<u32>| {
		let mut seen = std::collections::HashSet::new();
		while let Some(t) = todo.pop() {
			if parts.contains_key(&t) && seen.insert(t) {
				todo.extend_from_slice(parts[&t]);
			}
		}
		seen
	};
	let (inside, outside) = (reach(inside), reach(outside));
	assert!(inside.is_disjoint(&outside), "a type both in a buffer and out of one");
	let mut out = words[..5].to_vec();
	for op in ops {
		let layout = match op[0] & 0xffff {
			DECORATE => LAYOUT.contains(&op[2]),
			MEMBER_DECORATE => LAYOUT.contains(&op[3]) || op[3] == OFFSET,
			_ => false,
		};
		if op[0] & 0xffff == DECORATE && op[2] == BINDING {
			out.extend_from_slice(&[op[0], op[1], op[2], BINDINGS[op[3] as usize]]);
		} else if !layout || inside.contains(&op[1]) {
			out.extend_from_slice(op);
		}
	}
	out
}

// MARKS' constants made specialization constants.
fn specialize(words: &[u32]) -> Vec<u32> {
	const DECORATE: u32 = 71;
	const MEMBER_DECORATE: u32 = 72;
	const CONSTANT: u32 = 43;
	const SPEC_CONSTANT: u32 = 50;
	const SPEC_ID: u32 = 1;
	let mut out = words[..5].to_vec();
	let mut ids = Vec::new();
	let mut at = 5;
	let mut put = None;
	while at < words.len() {
		let (op, n) = (words[at] & 0xffff, (words[at] >> 16) as usize);
		if put.is_none() && (op == DECORATE || op == MEMBER_DECORATE) {
			put = Some(out.len());
		}
		let from = out.len();
		out.extend_from_slice(&words[at..at + n]);
		if op == CONSTANT && n == 4 {
			if let Some(i) = MARKS.iter().position(|m| *m == words[at + 3]) {
				out[from] = 4 << 16 | SPEC_CONSTANT;
				out[from + 3] = 0;
				ids.push((words[at + 2], i as u32));
			}
		}
		at += n;
	}
	ids.sort_by_key(|i| i.1);
	assert!(ids.iter().map(|i| i.1).eq(0..MARKS.len() as u32), "a mark is missing or there twice: {ids:?}");
	let put = put.unwrap();
	out.splice(put..put, ids.iter().flat_map(|(id, i)| [4 << 16 | DECORATE, *id, SPEC_ID, *i]));
	out
}

fn odin(fields: &[Field]) -> String {
	let mut s = String::from(
		"// Made by shaders/gsc (build.sh) from web/gs-gpu.js's SPEC: not by hand.\npackage ps2_gs\n\n\
		// A state's fields a pipeline may have compiled in.\n@(private)\nGsc_Field :: enum u8 {\n",
	);
	for f in fields {
		writeln!(s, "\t{},", f.name).unwrap();
	}
	s += "}\n\n// Each field's word (0: a, 1: b), shift and width.\n@(private, rodata)\ngsc_fields := [Gsc_Field][3]u8 {\n";
	for f in fields {
		writeln!(s, "\t.{} = {{{}, {}, {}}},", f.name, f.word, f.shift, f.bits).unwrap();
	}
	s += "}\n\n// The bits of specialization constant 4.\n@(private)\nGsc_Flag :: enum u32 {\n";
	for f in FLAGS {
		writeln!(s, "\t{f},").unwrap();
	}
	s += "}\n";
	s
}

fn main() {
	let args: Vec<String> = std::env::args().skip(1).collect();
	let [web, out, table] = &args[..] else { panic!("gsc-shaders <web dir> <out dir> <gsc_fields.odin>") };
	let read = |n: &str| fs::read_to_string(format!("{web}/{n}")).unwrap_or_else(|e| panic!("{n}: {e}"));
	let wgsl = |n: &str| calls(&read(&format!("gs-gpu-{n}.wgsl")));
	let fields = fields(&read("gs-gpu.js"));
	let core = wgsl("core");
	let save = |n: &str, w: Vec<u32>| {
		let b: Vec<u8> = w.iter().flat_map(|w| w.to_le_bytes()).collect();
		fs::write(format!("{out}/{n}.spv"), b).unwrap();
	};
	// A workgroup's size cannot be a specialization constant in naga's WGSL,
	// so there is a module a tile size, as gs-gpu.js picks them.
	let base = |one: bool| format!("const ONE = {one};\n{}{core}{}", prelude(&fields), wgsl("pixel"));
	for (name, wide) in [("raster8", 8), ("raster16", 16)] {
		let src = format!("const TW = {wide}u;\nconst TH = 8u;\nconst CELL = 4u;\nconst LATE = true;\nconst PART = 0u;\n{}{}", base(false), wgsl("raster"));
		save(name, specialize(&compile(name, &src, false)));
	}
	save("bins", specialize(&compile("bins", &format!("const CELL = 4u;\n{}{}", base(false), wgsl("bin")), false)));
	save("one", specialize(&compile("one", &format!("const CELL = 4u;\n{}{}{}", base(true), wgsl("serial"), wgsl("ordered")), false)));
	let hard = "fn SOFT() -> bool {return false;}\n";
	save("mem", compile("mem", &format!("{hard}{core}{}", wgsl("mem")), true));
	save("setup", compile("setup", &format!("{hard}{core}{}", wgsl("setup")), true));
	save("probe", compile("probe", &format!("{hard}{core}{}", wgsl("probe")), true));
	fs::write(table, odin(&fields)).unwrap();
}
