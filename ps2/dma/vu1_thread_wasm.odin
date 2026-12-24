#+build wasm32
package ps2_dma

vu1_thread_start :: proc() {}
vu1_thread_print :: proc() {}
vu1_thread_vblank :: proc() {}
@(private)
vu1_thread_take :: proc() -> bool {return false}
@(private)
job_finish :: proc() {}
