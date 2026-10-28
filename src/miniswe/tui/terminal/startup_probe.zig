//! Sonda CPR del arranque inline (fx main.zig): pregunta al terminal dónde
//! quedó el cursor para sembrar la fila viva de la sesión. Vivía en el
//! binario (mini_tui.zig); está en la librería para poder probarla con una
//! PTY, con la salida y el fd de entrada inyectables.
const std = @import("std");
const cursor_probe = @import("cursor_probe.zig");
const io_mod = @import("../shared/io.zig");

/// Presupuesto de la sonda: pasado este tiempo sin respuesta se usa el
/// respaldo (SSH lento, consola sin DSR).
pub const probe_budget_ms: i64 = 250;

/// Fila de respaldo cuando el terminal no contesta: el arranque deja el
/// cursor en home (`\x1b[H` + borrado), así que la sesión arranca en la
/// fila 1. Antes se asumía la última fila y el header de bienvenida
/// (título, modelo y cwd) subía fuera de la pantalla.
pub const fallback_row_after_clear: u16 = 1;

pub const ProbeSeed = struct {
    row: u16,
    forwarded: [128]u8 = undefined,
    forwarded_len: usize = 0,
    /// El terminal contestó la sonda (row es la fila real del cursor).
    answered: bool = false,
};

/// Escribe la sonda CPR (DSR 6n, verbatim del cursor_probe de fx) en `out`
/// y lee la respuesta de `in_fd` con presupuesto de tiempo; la fila
/// devuelta es donde está el cursor. Los bytes que llegan y NO son
/// respuesta de la sonda (teclas del usuario durante el arranque) se
/// devuelven para reinyectarlos al app. `out` necesita `write([]const u8)`.
pub fn probeLiveRow(out: anytype, in_fd: std.posix.fd_t, fallback: u16) ProbeSeed {
    var seed = ProbeSeed{ .row = fallback };
    out.write(cursor_probe.queryBytes(.ansi_tagged));
    var parser: cursor_probe.Parser = .{};
    const t0 = io_mod.milliTimestamp();
    parser.begin(.ansi_tagged, t0 + probe_budget_ms) catch return seed;
    const deadline = t0 + probe_budget_ms;
    while (true) {
        const now = io_mod.milliTimestamp();
        if (now >= deadline) break;
        var fds = [_]std.posix.pollfd{.{ .fd = in_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const wait_ms: i32 = @intCast(@min(deadline - now, 20));
        const n = std.posix.poll(&fds, wait_ms) catch break;
        if (n == 0) {
            if (parser.poll(now) == .probe_timed_out) break;
            continue;
        }
        var buf: [64]u8 = undefined;
        const got = std.posix.read(in_fd, &buf) catch break;
        if (got == 0) break;
        for (buf[0..got]) |b| {
            switch (parser.feed(b)) {
                .position => |p| {
                    seed.row = p.row;
                    seed.answered = true;
                    return seed;
                },
                .forward => |f| {
                    for (f.slice()) |fb| {
                        if (seed.forwarded_len < seed.forwarded.len) {
                            seed.forwarded[seed.forwarded_len] = fb;
                            seed.forwarded_len += 1;
                        }
                    }
                },
                .pending, .late_response => {},
            }
        }
    }
    parser.cancel();
    return seed;
}
