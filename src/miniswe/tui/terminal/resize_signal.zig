//! SIGWINCH (ronda 4): el handler solo marca que hubo un resize (una
//! escritura atómica, nada más: async-signal-safe) y la sonda de tamaño del
//! binario lo consume en cada frame. Una ráfaga de resizes que vuelve al
//! tamaño de antes entre dos lecturas de TIOCGWINSZ no se ve de otro modo,
//! y el terminal igual movió la pantalla (tmux se come las filas bajo el
//! cursor al encoger y baja otras del historial al crecer).
const std = @import("std");

var pending: std.atomic.Value(bool) = .init(false);

fn onWinch(_: std.posix.SIG) callconv(.c) void {
    pending.store(true, .release);
}

/// Instala el handler (SA_RESTART: las lecturas y esperas no se cortan).
pub fn install() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onWinch },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.WINCH, &act, null);
}

/// Hubo un SIGWINCH desde la última vez (y se consume).
pub fn take() bool {
    return pending.swap(false, .acq_rel);
}

test "take consume la marca" {
    pending.store(true, .release);
    try std.testing.expect(take());
    try std.testing.expect(!take());
}
