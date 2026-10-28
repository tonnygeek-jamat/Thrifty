//! Guardia de salida del terminal (Thrifty): lo que se escribe al cerrar la
//! sesión para que el shell del usuario vuelva limpio. terminal.zig es
//! VERBATIM de fx y su test in-file está firmado como contrato (ledger #30),
//! así que lo que agrega Thrifty vive aquí y se compone sobre sus
//! constantes sin tocarlas.
const std = @import("std");
const terminal = @import("terminal.zig");

/// Limpieza final de fx (emitShutdownCleanupAndResume): SGR reset, autowrap
/// on y cursor visible. El arranque apaga el autowrap (`?7l` de
/// interactive_mode_enable_sequence) y el último frame puede dejar el cursor
/// oculto o un color abierto; sin esto el shell corta las líneas largas en
/// el borde derecho hasta un `reset`.
pub const exit_cleanup_sequence = "\x1b[0m\x1b[?7h\x1b[?25h";

/// Restauración COMPLETA de la salida inline: el normal_exit_restore de fx
/// (inline_exit_restore_sequence, sin ?1049l) más la limpieza final. El
/// `?7h` queda siempre después del último `?7l` de la sesión.
pub const inline_exit_full_restore = terminal.inline_exit_restore_sequence ++ exit_cleanup_sequence;

/// Restauración cuando el arranque falla con el terminal ya armado (modos
/// del teclado, bracketed paste, ?7l): la misma de la salida normal y un
/// salto de línea para que el «Error: …» quede al principio de su fila.
pub const startup_abort_restore = inline_exit_full_restore ++ "\r\n";
