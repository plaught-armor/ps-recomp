# gsgpu status (15:08)
Tree 6f54603 for web/, SwiftShader in Chromium, words of local memory compared.
- phone/gss, generic pipelines: running, full.log (exact_*) and full-interp.log; 138 of 138 so far exact
- edge streams (tests/gsgpu/edge.mjs, results from gsstream's gs.mjs): 30 of 30 exact
- specialised pipelines: sync 10 of 10 edge files, async 8 of 8 recorded; Worker and ring 2 of 2
- 8,192 PSMT8-over-CT32 sprites: 13 batches, 13 dispatches, 0 serial; 8 ms of CPU here
- feedback "fast" (the Worker's default) on 24 Feedback files: 8 differ, 10,139 of 496,417 changed words (2.0%), up to 242 of 255
- not tested: a real GPU, Safari or WebKit's WebGPU, any phone, a game
