#+build windows, wasi
package ps2_host

// STOP_AT has no effect where there is no SIGSTOP (the web, Windows).
@(private)
stop_self :: proc() {}
