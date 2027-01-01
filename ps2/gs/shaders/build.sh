#!/bin/sh
# Compile the GS shaders to the SPIR-V that ../gpu.odin embeds.
set -e
cd "$(dirname "$0")"
for f in prim.vert prim.frag upload.comp copy.comp scanout.comp clut.comp clut_list.comp decode.comp fsr.comp fill.comp overlay.vert overlay.frag; do
	glslc -O --target-env=vulkan1.3 "$f" -o "$f.spv"
done
glslc -O --target-env=vulkan1.3 -DVRAM_DESCRIPTOR -DLANE_LOCAL_STATE prim.frag -o prim_nvidia.frag.spv
glslc -O --target-env=vulkan1.3 -DUNORDERED prim.frag -o prim_add.frag.spv
glslc -O --target-env=vulkan1.3 -DUNORDERED -DVRAM_DESCRIPTOR -DLANE_LOCAL_STATE prim.frag -o prim_add_nvidia.frag.spv
