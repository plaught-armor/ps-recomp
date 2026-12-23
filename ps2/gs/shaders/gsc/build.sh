#!/bin/sh
# Compile web/gs-gpu-*.wgsl to the SPIR-V that ../../gsc_vulkan.odin embeds,
# and ../../gsc_fields.odin. Needs Rust (naga comes from crates.io, pinned by
# Cargo.lock) and SPIRV-Tools. Run it after a change to those shaders or to
# SPEC in web/gs-gpu.js. No spirv-opt: it inlines everything before a
# pipeline's constants are known, four times the size for the driver to
# undo.
set -e
cd "$(dirname "$0")"
cargo run --release --locked -q -- ../../../../web . ../../gsc_fields.odin
for f in raster8 raster16 one setup bins mem probe; do spirv-val --target-env vulkan1.1 $f.spv; done
