//! CONTRATO integration:tui-boot (v2, endurecido) — boot completo del
//! cascarón fx sobre un PTY real: TerminalState (isatty → termios → raw),
//! layout por TIOCGWINSZ, event loop abstracto con el Host de Thrifty y
//! restauración de termios. Cero features de fx-app: la conversación es con
//! el modelo determinista.
//!
//! v2 (PLAN_TUI.md §3.7 y §4) AÑADE sobre el flujo PTY existente:
//!   - ESC[A enviado por el master: la línea llega limpia al submit porque
//!     el decoder verbatim consume el escape antes de la línea.
//!   - Ctrl+C (0x03) por el master tras la conversación: salida limpia con
//!     requested_exit.
//! Nota: ya NO se exige frame tras la salida — el event loop verbatim de fx
//! no commitea frame después de requested_exit (contrato unit:tui-shell v2);
//! el commit final de EOF queda cubierto por unit:tui-hosting.
const std = @import("std");
const builtin = @import("builtin");
const miniswe = @import("miniswe");

const tui = miniswe.tui;

const supports_pty = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const c = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
    extern "c" fn tcgetattr(fd: c_int, termios_p: *std.posix.termios) c_int;
    extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
    // Zig 0.17 no expone dup/dup2 en std.posix: mismo patrón extern "c".
    extern "c" fn dup(fd: c_int) c_int;
    extern "c" fn dup2(old_fd: c_int, new_fd: c_int) c_int;
};

const o_rdwr: c_int = 0x2;

/// IOCTL para fijar el tamaño de la ventana: mismo switch de plataforma que
/// fx usa en core/terminal/native_session.zig (ioctl_set_window_size).
const tiocswinsz: c_int = switch (builtin.target.os.tag) {
    .macos => @bitCast(@as(u32, 0x80087467)),
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => 0,
};

/// Cierra un fd crudo con la API de Zig 0.17 (Io.File.close), el mismo
/// patrón que fx usa en core/terminal/native_session.zig (closeFd).
fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = false },
    }).close(threaded.io());
}

test "boot del cascarón sobre PTY: raw real, layout real, conversación, flechas, Ctrl+C, restauración" {
    if (!supports_pty) return error.SkipZigTest;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();

    // --- fixture PTY 24x80 ---
    const master_fd = c.posix_openpt(o_rdwr);
    try std.testing.expect(master_fd >= 0);
    defer closeFd(&threaded, master_fd);
    try std.testing.expectEqual(@as(c_int, 0), c.grantpt(master_fd));
    try std.testing.expectEqual(@as(c_int, 0), c.unlockpt(master_fd));
    const slave_name = c.ptsname(master_fd) orelse return error.PtsnameFailed;
    const slave_fd = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    defer closeFd(&threaded, slave_fd);

    var ws: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master_fd, tiocswinsz, &ws);

    // fx shell_runtime:88 (verbatim): ensureInteractive exige isatty(stdin_fd)
    // Y isatty(STDOUT_FILENO). Bajo `zig build test` el fd 1 del proceso no
    // es un TTY, así que stdout se apunta al esclavo del PTY mientras corre
    // el cascarón y se restaura al salir (sin debilitar ningún pin).
    const saved_stdout_fd = c.dup(std.posix.STDOUT_FILENO);
    try std.testing.expect(saved_stdout_fd >= 0);
    defer closeFd(&threaded, saved_stdout_fd);
    try std.testing.expect(c.dup2(slave_fd, std.posix.STDOUT_FILENO) >= 0);
    defer _ = c.dup2(saved_stdout_fd, std.posix.STDOUT_FILENO);

    // --- cascarón: estado de terminal sobre el esclavo ---
    var state: tui.shell_runtime.TerminalState = .{ .stdin_fd = slave_fd };
    try state.ensureInteractive();
    try state.captureOriginalTermios();
    const original = state.original_termios;
    try state.enableRawMode();
    try std.testing.expect(state.raw_enabled);

    // El raw mode de verdad: ECHO e ICANON apagados en el fd.
    var raw_attrs: std.posix.termios = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.tcgetattr(slave_fd, &raw_attrs));
    try std.testing.expect(raw_attrs.lflag.ECHO == false);
    try std.testing.expect(raw_attrs.lflag.ICANON == false);

    // Geometría leída del terminal real (TIOCGWINSZ vía queryLayout).
    const layout = try state.queryLayout(4);
    try std.testing.expectEqual(@as(u16, 24), layout.rows);
    try std.testing.expectEqual(@as(u16, 80), layout.cols);
    try std.testing.expectEqual(@as(u16, 20), layout.content_bottom);
    try std.testing.expectEqual(@as(u16, 22), layout.input_row);

    // --- huésped: conversación con flecha y salida por Ctrl+C ---
    // "hola" con flechas arriba intercaladas y Enter crudo: la flecha
    // (ESC[A) la consume el decoder verbatim, así que la línea llega limpia
    // al submit. Después, Ctrl+C (0x03) en reposo pide salir.
    const script_input = "hola\x1b[A\x1b[A\n\x03";
    _ = c.write(master_fd, script_input.ptr, script_input.len);

    var host = try tui.app.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{"listo desde el modelo"},
        .cwd = "/tmp",
    });
    defer host.deinit();

    var should_exit = false;
    const cause = try tui.event_loop.run(state, &should_exit, 100, host.callbacks(&should_exit));
    try std.testing.expectEqual(tui.event_loop.ExitCause.requested_exit, cause);
    try std.testing.expect(host.exitRequested());
    try std.testing.expect(should_exit);

    // La conversación se completó y la línea quedó limpia: el escape de la
    // flecha nunca llegó a la línea. Ledger #27 (golden v3): el transcript
    // lo escribe el TranscriptRuntime real de fx (prompt card estilizada +
    // writeTranscript), así que el pin es de CONTENIDO — el turno "hola" y
    // su respuesta — no del formato improvisado v2 ("> x\n< y\n").
    const text = try host.transcriptTextForTesting(a);
    try std.testing.expect(std.mem.indexOf(u8, text, "hola") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "listo desde el modelo") != null);

    // --- restauración: el cascarón devuelve el termios original ---
    state.disableRawMode();
    var restored: std.posix.termios = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.tcgetattr(slave_fd, &restored));
    try std.testing.expectEqual(original.lflag.ECHO, restored.lflag.ECHO);
    try std.testing.expectEqual(original.lflag.ICANON, restored.lflag.ICANON);
    try std.testing.expectEqual(original.iflag, restored.iflag);
    try std.testing.expectEqual(original.cflag, restored.cflag);
}

test "ensureInteractive rechaza fds que no son terminal" {
    if (!supports_pty) return error.SkipZigTest;

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();

    // /dev/null es un character device pero jamás un TTY.
    const devnull_fd = try std.posix.openatZ(std.posix.AT.FDCWD, "/dev/null", .{
        .ACCMODE = .RDWR,
    }, 0);
    defer closeFd(&threaded, devnull_fd);

    var state: tui.shell_runtime.TerminalState = .{ .stdin_fd = devnull_fd };
    try std.testing.expectError(error.NotATerminal, state.ensureInteractive());
}
