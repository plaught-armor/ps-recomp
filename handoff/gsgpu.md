# gsgpu status, 2026-12-23 16:55 UTC
Branch claude/phone-gsgpu, head 38d51dbf6d540bb8e9d0c635af5c07ef423c35f3, claude/phone-gsstream (84c81dc) merged. All on SwiftShader in Chromium.
- phone/gss: 592 of 592 files exact (346 exact_, 246 interp_), 19,610,848 changed words, 192 of 192 pictures; generic pipelines
- edge streams (tests/gsgpu/edge.mjs): 30 of 30 exact, generic; 10 of 10 specialised (sync); 8 of 8 gss files async
- soft f32 arithmetic (--soft): 11 of 11 exact
- a dropped rounding bit in the shader fails all 3 files tried, so the harness sees last-bit errors
- 8,192 PSMT8-over-CT32 sprites: 13 batches, 13 dispatches, 0 serial, 8 ms of CPU
- discs on the play page, gpu=exact against software, PS_SHOT pictures: ct16, rtt, field, pal, fill (2 vblanks each), windward (vblank 20): 0 bytes differ
- GPU lost mid-run (requested, not a real loss) and no WebGPU: software draws on
- feedback "fast" (gpu=1): 8 of 24 Feedback files differ, 10,139 of 496,417 changed words (2.0%), by up to 242 of 255
- not tested: a real GPU, any phone, Safari or WebKit's WebGPU, a commercial game, speed on a GPU, tile size 8
