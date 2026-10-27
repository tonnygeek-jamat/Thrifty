//! Stub no-op de la cinta de grabacion de sesiones de fx.
//!
//! En fx, `recordStdin` (fx/src/core/workspace/record_tape.zig:334) escribe
//! cada lectura de stdin en una cinta binaria enmarcada (TX_RECORD /
//! TX_DEBUG_RECORD, bajo `~/.tx/recordings/`) para reproducir sesiones
//! despues; arrastra mutex, estado global y E/S de archivos que este cascaron
//! no necesita (PLAN_TUI.md §3.6). Este stub conserva la firma exacta para
//! que los call sites del event loop portado verbatim no cambien:
//! fx/src/ui/event_loop.zig:52 y :101
//! (`record_tape.recordStdin(buf[0..read_len])`).

pub fn recordStdin(bytes: []const u8) void {
    _ = bytes;
}
