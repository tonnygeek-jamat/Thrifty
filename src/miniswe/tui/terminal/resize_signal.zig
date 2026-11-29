//! SIGWINCH (ronda 4): el handler solo marca que hubo un resize (una
//! escritura atómica, nada más: async-signal-safe) y la sonda de tamaño del
//! binario lo consume en cada frame. Una ráfaga de resizes que vuelve al
//! tamaño de antes entre dos lecturas de TIOCGWINSZ no se ve de otro modo,
//! y el terminal igual movió la pantalla (tmux se come las filas bajo el
//! cursor al encoger y baja otras del historial al crecer).
const std = @import("std");

var pending: std.atomic.Value(bool) = .init(false);
var signal_pipe: [2]std.c.fd_t = .{ -1, -1 };

fn onWinch(_: std.posix.SIG) callconv(.c) void {
    pending.store(true, .release);
    if (signal_pipe[1] >= 0) {
        const one: [1]u8 = .{1};
        _ = std.c.write(signal_pipe[1], &one, 1);
    }
}

/// Instala el handler (SA_RESTART: las lecturas y esperas no se cortan) y crea
/// un self-pipe no bloqueante para despertar cualquier `poll` en reposo al
/// instante cuando llega SIGWINCH.
pub fn install() void {
    if (signal_pipe[0] < 0) {
        var fds: [2]std.c.fd_t = .{ -1, -1 };
        if (std.c.pipe(&fds) == 0) {
            const o_nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
            for (fds) |fd| {
                _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
                const fl = std.c.fcntl(fd, std.c.F.GETFL);
                if (fl >= 0) _ = std.c.fcntl(fd, std.c.F.SETFL, fl | o_nonblock);
            }
            signal_pipe = fds;
        }
    }
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onWinch },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.WINCH, &act, null);
}

pub fn wakeReadFd() ?std.c.fd_t {
    return if (signal_pipe[0] >= 0) signal_pipe[0] else null;
}

pub fn drainWakePipe() void {
    if (signal_pipe[0] < 0) return;
    var buf: [64]u8 = undefined;
    while (true) {
        if (std.c.read(signal_pipe[0], &buf, buf.len) <= 0) break;
    }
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
