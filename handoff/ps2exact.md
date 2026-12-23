# ps2exact status (15:55 UTC)

Branch claude/phone-ps2exact, worktree ps2exact.

Done, one commit each: PAL timing; fileio ROM protocol; kernel threads and handlers; SA; perf counters, FCR31, BC0; VIF registers, SPR DMA; --compat subfolders; IOP pools and more; EFU (vu_efu); VCLIP; FPU overflow and PS_FPU_EXACT; IOP batch (disc streams, modules by name); GS ALPHA 3,3,3,3; EE syscalls (ResetEE and others; the rest no longer fatal); cdvd read chains; ROM MCSERV, PADMAN, MTAPMAN protocols; LOADFILE searches and values, file into IOP memory.

ps2autotests: 66 of 78 programs, 9451 of 9556 lines (25954f9: 39, 8580). Native x64: 65 of 78. tests/ps2autotests/run.py has the reasons (KNOWN).

Running: wasm autotests ((cloud session) ps2exact/o_wasm, (cloud session) ps2exact/o_wasm--native), tests/run.py part ((cloud session) ps2exact/o_suite).

Not done: FMAC hazard stalls; a stalled VIF's FIFO fill; RSQRT.S and some EFU last bits; FPU flags from arithmetic; ioman AddDrv and directories; sceCdGetToc, CDDA reads; raw sifman DMA; low-level sio2man; progressive and non-interlaced line rates.

## Final (16:47 UTC), head a25da7a

SetGsCrt sets SMODE2: 8 free discs keep pictures and state; homebrew/discs/field.iso (no SMODE2 write of its own) 512x448 -> 512x224. No progressive disc here.
Autotests, 78 programs, 9556 lines: interpreter and wasm interpreter 66/9451, native x64 65/9463, wasm native 66/9463.
tests/run.py part: only tests/ps2_iop fails, "mc2 flush" (needs a user that is not root). tests/gs_hw not run.
EFU cost: length ops about 40 ns each under load (host floats about 3).
