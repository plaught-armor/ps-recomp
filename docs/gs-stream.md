# The GS stream

`ps2/gs/gsstream.odin` turns the draws and transfers the GS is given into
a stream of records, for a consumer that draws them on a GPU: the web page's
WebGPU GS. In a wasm build with `PS_GSGPU=1` the software GS then draws
nothing. The host says it has a consumer by returning 1 from
`ps_band.gs_attach(ctl)`; `web/band.js`'s default returns 0, and the
software GS draws as without the setting.

The consumer's 4 MiB of local memory is the true one. The producer keeps a
shadow, `vram`, and a bit for each block a draw may have changed since.
It asks for pages back (READBACK) only when the CPU needs them: a
local-to-host transfer, a CLUT load from drawn memory, a local-to-local
copy that COPY cannot say, a snapshot, a screenshot. It waits for the
answer. It also waits when the consumer is more than two frames behind.
A consumer that says it is lost, or takes and answers nothing for 20
seconds, is given up: the software GS goes on from the shadow. What was drawn since
the last READBACK is lost with the consumer, so a frame or more can show
wrong until the game draws it again.

On the play page `?gpu=1` attaches `web/gs-gpu-worker.js`, a Worker the page
makes (`web/gs-gpu-page.js`) that draws on a canvas over the player's
(`web/gs-gpu.js`). Without WebGPU, when its shaders take over 30 seconds or
when the device is lost, the player's own canvas and the software GS are
back. Every primitive is drawn exactly, those included that sample what
their own earlier pixels wrote or whose frame overlaps their depth buffer.

With `PS_GSGPU=later` a run does not wait for the consumer: the software GS
draws until `gs_attach(0)` says there is one (the page's
`CONTROL.GPU_WORD`), and between two frames all of local memory goes to it as
UPLOADs. A test version of the page (`web/try.js`) plays PS2 discs so. There a
consumer lost while the page was out of sight comes back the same way.

A save state brings local memory back first (a READBACK), and one that is
loaded sends all of it again.

Before the WebGPU GS draws a game nobody asked it to draw, it draws the
scenes of `web/gs-gpu-check.js`, whose local memory and picture must be the
software GS's; `web/gs-gpu-trust.js` keeps what came of it for the device,
the browser and the page's version. A game's start waits for that, and for
the shaders on later starts, but 6 seconds at most: then it begins on the
software GS and changes over. While the game is not paused and the page is in
sight, a consumer that owes frames or readbacks and moves on nothing for 2
seconds is given up, and the software GS draws.

Native builds write streams to files (`.gss`, below) from the software GS,
for a consumer's tests: `gs_stream write <dir>`, and `write <dir>` of
`gs_hw`, `gs_pixel`, `gs_scanout`, `gs_tex` and `gs_upload`.
`tests/gs_stream/gs.mjs` is a slow consumer in plain JavaScript, and
`node tests/gs_stream/gss.mjs <files>` checks it against files.

## Records

- total_words in a header counts the header itself. `w[k]` below = word k of the record, w[0] = the header. "xN" = N words.
- Op 0 is NOP/PAD: skip total_words. Skip an unknown op by its total_words too. A record is never longer than 32768 words and never straddles the end of the ring (the producer pads with op 0).
- f32 are IEEE bits, i32 two's complement. bool = a flag bit.
- Block = 256 bytes = 64 words, page = 32 blocks = 2048 words. bp fields are in BLOCKS (0..16383; FBP/ZBP already times 32), bw fields in units of 64 pixels.

### 1 STATE

Total 66 words. w[1] = state index 0..63 (a slot; a new STATE for a slot replaces it, and draws already in the stream keep the old one, so copy it when you read it). w[2+i] = S[i]:

| i | field | i | field |
|---|---|---|---|
| 0 | FLAGS (below) | 32 | minu (0..1023) |
| 1 | fbp (blocks) | 33 | maxu |
| 2 | fbw | 34 | minv |
| 3 | fpsm | 35 | maxv |
| 4 | fbmsk, raw 32-bit register value | 36 | ta0 (0..255) |
| 5 | fmsk: fbmsk in the frame pixel's own bits (5551 for 16-bit frames) | 37 | ta1 |
| 6 | zbp (blocks) | 38 | mxl (0..6) |
| 7 | zpsm (0x30, 0x31, 0x32, 0x3a; other values are possible garbage: reads give 0, writes nothing) | 39 | mmin (0..7) |
| 8 | sx0 (inclusive, 0..2047) | 40 | l (0..3) |
| 9 | sx1 (inclusive) | 41 | k, i32, 1/16ths (sign-extended 12 bits) |
| 10 | sy0 (inclusive) | 42..48 | mtbp[0..6] (blocks; [0] = TBP) |
| 11 | sy1 (inclusive) | 49..55 | mtbw[0..6] ([0] = TBW) |
| 12 | atst 0..7 | 56 | zmax: 0xffffffff Z32, 0xffffff Z24, 0xffff Z16/Z16S |
| 13 | aref 0..255 | 57 | tidx: 1 when the texture is indexed (goes through the CLUT), else 0 |
| 14 | afail 0..3 | 58 | DTHE bit, INFORMATION ONLY (software GS does not dither; do not apply it) |
| 15 | ztst 0..3 (0 = NEVER arrives only with zte off, where it means nothing: the producer drops NEVER draws) | 59, 60 | DIMX low, high, information only |
| 16..19 | blend a, b, c, d (0..3 each) | 61 | tex_self: 1 when the texture's pages can meet pages this state writes (conservative) |
| 20 | fix 0..255 | 62, 63 | 0 |
| 21 | scan (SCANMSK): 2 = even rows not drawn, 3 = odd rows not drawn, 0/1 = all | | |
| 22 | fogcol r \| g<<8 \| b<<16 | | |
| 23 | ctxt/prim info, 0 | | |
| 24 | tpsm | | |
| 25 | tw = texture width in texels, 1..1024 (power of two) | | |
| 26 | th | | |
| 27 | tfx: 0 MODULATE 1 DECAL 2 HIGHLIGHT 3 HIGHLIGHT2 | | |
| 28 | cpsm: 0 = 32-bit CLUT, anything else = 16-bit entries | | |
| 29 | csa (0..31) | | |
| 30 | wms: 0 REPEAT 1 CLAMP 2 REGION_CLAMP 3 REGION_REPEAT | | |
| 31 | wmt | | |

With TME off, words 24..57 and 61 are 0.
FLAGS bits: 0 iip, 1 tme, 2 fge, 3 abe, 4 fst (1 = UV, 0 = STQ), 5 ate, 6 date, 7 datm, 8 zte, 9 zmsk, 10 pabe, 11 fba, 12 colclamp, 13 dst_read (the frame word is needed), 14 z_read (zte && ztst>=2), 15 z_write (some pixel can write Z), 16 tcc, 17 bilinear (TEX1.MMAG), 18 flat (LOD cannot matter: use level 0 with the MMAG filter, LOD taken as 0), 19 aem, 20 lcm, 21 fb32 (fpsm is 0, 1, 0x30 or 0x31).

### 2 CLUT

Total 514. w[1] = clut index 0..15 (a slot, as for STATE), w[2..513] = 512 entries: whole 32-bit colours, or a 16-bit colour in the low half. An indexed texel `raw` takes entry (csa*16 + raw) & 511.

### 3 DRAW

Total 5 + 10*n. w[1] kind: 0 point, 1 line, 3 triangle, 6 sprite (strips and fans are already cut into separate primitives). w[2] state slot. w[3] clut slot (valid only when tidx = 1, else 0). w[4] n = vertices = primitives * (1, 2, 3, 2). Then per vertex 10 words:
 x i32, y i32 (1/16 pixel, already minus XYOFFSET; range -65535..65535), z u32, rgba (r low byte), s, t, q f32, u, v f32 (texels, exact multiples of 1/16), fog f32 (0..255, an integer).
Vertex order is the queue order. FLAT colour (iip = 0) is the LAST vertex's. A sprite takes z, rgba, q and fog of the LAST vertex for every pixel (iip is ignored).

### 4 UPLOAD

Total 2 + 129*n. w[1] = n (1..254), then n times { block, data x64, mask x64 }: word = (old & ~mask) | (data & mask). Blocks inside one record are distinct. Word order inside a block is vram order (already swizzled): vram word = block*64 + i.

### 5 READBACK

Total 18. w[1..16] = page bitmap (page p = bit p&31 of w[1 + (p>>5)]), w[17] = seq.

### 6 SCANOUT

Total 26. w[1] flags: bit 0 = a circuit is on (0: no picture, keep or blank the screen; other fields 0), bit 1 = interlaced frame mode (the window shows the mean of this picture and the previous one; compare pictures UNBLENDED), bit 2 = same rect as the last SCANOUT. w[2] psm, w[3] fbp (blocks), w[4] fbw, w[5] dbx, w[6] dby, w[7] w (<=640), w[8] h (<=512), w[9] frame number, w[10..23] raw privileged registers, low word then high word: PMODE, SMODE2, DISPFB1, DISPLAY1, DISPFB2, DISPLAY2, BGCOLOR (information; the software GS shows ONE circuit: 1 if on, else 2, with no merge, blend or background), w[24], w[25] = 0.
 Pixel (x, y) = raw(psm, fbp, fbw, dbx + x, dby + y) (no 2048 wrap); psm 2 and 0x0a: 5551 widened as (c&0x1f)<<3 | (c&0x3e0)<<6 | (c&0x7c00)<<9; others: raw as it is; then | 0xff000000. RGBA8888, r low byte.

### 7 FRAME

Total 2. w[1] = seq.

### 8 COPY

Total 13. w[1..12] = sbp, sbw, spsm, dbp, dbw, dpsm, sx, sy, dx, dy, w, h. For every pixel: write_raw(d.., (dx+x)&2047, (dy+y)&2047, read_raw(s.., (sx+x)&2047, (sy+y)&2047)). The producer sends it only when source and destination pages are disjoint, so order inside the copy does not matter (two destination pixels on one word part can only happen when w > 64*dbw; those are not sent either). bpp of source and destination are equal (32 to 24 also counts as equal: write_raw masks); w, h <= 2048. Otherwise the producer does READBACK + UPLOAD.

## The ring

Control block of 32 u32 words in the shared memory, all Atomics:
 [0] magic 0x31525347 ("GSR1"), [1] version 1, [2] ring byte address, [3] ring size in words (power of two), [4] HEAD: words produced, wraps mod 2^32 (index = HEAD & (size-1)), [5] TAIL: words consumed, [6] READBACK reply: seq of the last one finished (futex, notify it), [7] FRAME reply: seq of the last frame finished on the GPU (notify it), [8] byte address of the shadow vram, [9] vram words (1048576), [10] consumer state: 0 none, 1 attached, 2 lost (device lost or error; the producer goes back to the software GS), [11] producer state: 1 streaming, 0 stopped, [12] last FRAME seq produced, [13] last READBACK seq produced, [14] 1 while the producer waits, [15] address of the control block, [16..31] 0.
 The producer notifies HEAD after a batch of records, the consumer notifies TAIL after it copied records out (as soon as it copied them, not when the GPU is done). At attach the first records are UPLOADs of every non-zero block: the consumer starts with zeroed memory.
 The consumer must set [10] = 2 and notify [5], [6] and [7] when it dies, so the producer never waits forever.

## .gss files

U32 words, little endian: "GSS1" (0x31535347), 1048576, vram x1048576, stream length in words, stream, final vram x1048576, number of pictures, then per picture w, h, w*h RGBA words (row by row, no padding). One picture per SCANOUT with flag bit 0, in order. Initial vram is whatever the file holds. Files ending in .gss.gz are the same gzipped (DecompressionStream / zlib). READBACK in a file: just reply/ignore; the final vram is the check.
 File names start with a class: `exact_` = no result depends on how f32/f64 rounds (integer or exactly representable interpolation), every word MUST match. `interp_` = perspective, gouraud, sloped Z and the like: matches only if you reproduce the rounding below. Report both separately.

## What a DRAW does

The reference is `raster` and `pixel` in ps2/gs/draw.odin, with `read_raw`, `write_raw` and the swizzle tables of ps2/gs/mem.odin.
Order: primitive by primitive, and inside a primitive row by row top to bottom, left to right; a texture read sees every earlier pixel's write, even of the same primitive.
Formats: read_raw returns 0 and write_raw does nothing for an unknown psm. All addresses are masked to 4 MiB (they wrap). A 24-bit write keeps the top byte.
Coordinates: X = x/16 etc. (f32, exact). 
- Point: pixel floor(X), floor(Y), inside the scissor.
- Line: n = int(max(|dx|,|dy|)) pixels (dx, dy in pixels, f32), i = 0..n-1, f = f32(i)/f32(n), every attribute a + (b-a)*f (f32; z in f64), pixel floor(x), floor(y); flat colour = vertex b.
- Sprite: box x0=min, x1=max, no area = nothing. Pixels ceil(x0) .. ceil(x1)-1 (same in y) within the scissor. If a.x > b.x swap the U and S ends; if a.y > b.y swap the V and T ends. fx = (x - x0)/(x1 - x0), s = sa + (sb - sa)*fx, u likewise; rows the same with y for t, v. All f32. The sample point is the pixel's integer corner, not its centre.
- Triangle: area = cross(b-a, d-a) with a,b,d = v0,v1,v2; 0 = nothing; negative = swap b and d. Edge e(p,q)(P) = (q.x-p.x)(P.y-p.y) - (q.y-p.y)(P.x-p.x) at integer pixel P; inside when > 0, or = 0 and the edge is top-left (dy < 0, or dy == 0 and dx > 0). In 1/16 units all of this is exact integer maths (needs up to 36 bits). Weights: a: e(b,d), b: e(d,a), d: e(a,b). l_i = w_i * (1/area) in f64; z = za*l0 + zb*l1 + zd*l2 in f64 (left to right), truncated, min with 0xffffffff. NOTE a triangle with equal z on all three corners can come out 1 low because of that rounding; that is the reference. Other attributes: f_i = f32(l_i), A = a*f0 + b*f1 + d*f2 in f32.
- Texel coordinates: FST: U, V as they are. STQ: S / Q * tw, T / Q * th (f32, divide first; Q == 0 divides by 1).
- LOD (i32, 1/2^23): 0 when `flat`. x = lcm ? 0 : clamp((127<<23) - i32(bits(|Q|)), -16<<23, 16<<23) << l (Q = 1 for FST); lod = x + (k << 19). lod <= 0: level 0 with MMAG (`bilinear`). Else bil = mmin == 1 or >= 4; mmin 2, 4: level min((lod + (1<<22)) >> 23, mxl); mmin 3, 5: n = min(lod>>23, mxl), and when n < mxl: c = c_n + ((c_{n+1} - c_n) * ((lod>>15)&0xff)) / 256, the division rounding toward 0; other mmin: level 0 with bil.
- Level n: u*2^-n, v*2^-n. Nearest: floor. Bilinear: u = u - 0.5 + 1/512 (UV_EPS), v too; x0 = floor(u), x1 = x0+1, weight = int((u - floor(u))*256); top = c00 + ((c10-c00)*au)/256, bottom likewise, then between them with av; every /256 rounds toward 0, per channel, alpha included.
- Wrap per axis at level n, size = max(tw>>n, 1): REPEAT i & (size-1); CLAMP clamp(i, 0, size-1); REGION_CLAMP min(max(i, min>>n), max>>n); REGION_REPEAT (i & MIN) | MAX, not scaled by the level.
- Texel: CT32 raw; CT24 raw | (aem && raw == 0 ? 0 : ta0) << 24; CT16/16S expand: 5 bits << 3, alpha = bit15 ? ta1 : (aem && (c&0x7fff) == 0 ? 0 : ta0); indexed (0x13, 0x14, 0x1b, 0x24, 0x2c and any other value, Z formats included): CLUT entry, whole for cpsm 0, else its low half expanded the same way.
- Colour to integer: trunc(c + 1/256) per channel (COL_EPS). Fog factor: trunc(fog).
- Texture function (t texel, s colour): MODULATE min((t*s)>>7, 255), alpha the same with tcc else s.a; DECAL rgb = t, a = tcc ? t.a : s.a; HIGHLIGHT rgb = min(((t*s)>>7) + s.a, 255), a = tcc ? min(t.a + s.a, 255) : s.a; HIGHLIGHT2 the same rgb, a = tcc ? t.a : s.a.
- Fog: (f*c + (255-f)*fogcol) >> 8.
- Alpha test on the resulting a: 0 never 1 always 2 < 3 <= 4 == 5 >= 6 > 7 !=. Fail: 0 drop the pixel, 1 frame only, 2 Z only, 3 frame RGB only (keep the stored alpha; a 24-bit frame's stored alpha counts as 0x80, not written anyway).
- Then DATE: frame bit 31 (fb32, 24-bit reads 0 there) or bit 15 must equal datm, else the pixel is dropped. Then depth: only when zte: z = min(z, zmax); GEQUAL drops z < stored, GREATER drops z <= stored; Z is written unless zmsk or the alpha fail said no. (Z is written before the frame; if frame and Z share a word the frame write wins and dst was read BEFORE the Z write.)
- Blend: Cd = stored pixel (16-bit: 5 bits << 3, alpha 0x80 or 0; 24-bit alpha 0x80). When abe and not (pabe and a < 0x80): ((A - B) * C >> 7) + D, arithmetic shift, A/B/D: 0 Cs 1 Cd 2,3 zero; C: 0 As 1 Ad 2,3 FIX. colclamp ? clamp(0,255) : & 0xff. fba sets a |= 0x80 (after blending). 
- Pack: 32-bit as it is; 16-bit >> 3 per channel, bit 15 = a & 0x80. No dithering. v = (out & ~fmsk) | (stored & fmsk).
Non-finite or huge (>= 2^31) texel coordinates: the result is not defined between native and wasm; the test files avoid them.
Tip: WGSL f32 divide is not correctly rounded and may fuse a*b+c; f64 does not exist. `exact_` files only need values where that does not matter; for `interp_` files integer arithmetic (soft division, 64-bit from u32 pairs) is the way to exactness if you want it.
