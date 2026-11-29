//! Porte tallado desde fx: src/ui/shell_runtime.zig (archivo fx completo:
//! 737 lineas). PLAN_TUI.md §2 (modo TALLADO) y §3.1.
//!
//! Este archivo es el arnes de terminal del cascaron: `PollResult`,
//! `TerminalState` (termios real + poll + read + layout) y los tests PTY
//! que garantizan que enableRawMode no pierde input encolado ni CR.
//!
//! Verbatim conservado (lineas fx):
//!   - supports_test_pty (fx:22-30) y los extern "c" de PTY (fx:32-35),
//!     soporte de los tests in-file.
//!   - PollResult (fx:45-53).
//!   - TerminalState: campos stdin_fd/original_termios/raw_enabled
//!     (fx:65-67), ensureInteractive (fx:86-91), captureOriginalTermios
//!     (fx:93-96), enableRawMode (fx:98-130, con vminIndex/vtimeIndex
//!     fx:573-589), disableRawMode (fx:132-138), read (fx:242-247).
//!   - TestPty (fx:603-634), closeTestFd (fx:636-638) y los tests PTY
//!     "enableRawMode preserves already queued input" (fx:640-681) y
//!     "enableRawMode preserves carriage return input" (fx:683-722).
//!
//! Tallado (lo que se quita, con lineas fx y por que; PLAN_TUI.md §3.1 y §5):
//!   - Imports de modulos tallados: activity_runtime (fx:2),
//!     transcript_runtime (fx:7) con su alias TranscriptRuntime (fx:17),
//!     frame_layout (fx:8), cursor_probe (fx:9), resize_runtime (fx:10) y
//!     el bloque wasm condicional (fx:12).
//!   - Alias huerfanos del tallado: Allocator (fx:14) y Metrics (fx:16);
//!     solo los usaban los helpers tmux, detect* y las funciones libres de
//!     activity/transcript/resize, todos tallados. Layout (fx:15) se
//!     conserva porque queryLayout lo devuelve.
//!   - Runner inyectable de tests tmux (fx:19-20).
//!   - Re-exports de resize: supports_resize_signal, ResizeHandler,
//!     ResizeApprovalInterlock, RedrawMode (fx:37-43).
//!   - AlternateScreenOwner (fx:57-62), sus metodos de consulta
//!     (fx:74-84) y los campos alternate_screen_owner y
//!     alternate_frame_layout (fx:68-69) mas alternate_mouse_tracking_active,
//!     signal_handler_installed y old_winch_action (fx:70-72): pantalla
//!     alterna y senales de resize son features de fx-app (PLAN_TUI.md §5).
//!   - installResizeSignal/uninstallResizeSignal (fx:140-161).
//!   - queryCursorPosition (fx:170-198) y requestResizeCursorPosition
//!     (fx:214-220): cursor probe de fx.
//!   - clearTmuxScreenAndHistory (fx:200-212), los helpers tmux
//!     (fx:273-326) y sus tests (fx:328-365).
//!   - Metodos de theme protocol (fx:222-240): theme monitor de fx.
//!   - detectSyncUpdatesEnabled/detectHistoryResetUsesRis (fx:367-385),
//!     sus helpers syncUpdatesEnabledForValues/historyResetUsesRisForValues
//!     (fx:544-571) y sus tests (fx:591-601): decisiones del motor VT de fx
//!     (fase 2); en fx solo las consumen ask_presentation.zig y
//!     app_lifecycle.zig, excluidos por PLAN_TUI.md §5.
//!   - Las funciones libres de activity/transcript/resize (fx:387-542).
//!   - Tests finales que importan resize_tests/terminal_diff/engine/
//!     cli_replay (fx:724-737).
//!
//! Desviaciones del verbatim (las unicas):
//!   - queryLayout (fx:163-168) pierde la rama wasm
//!     (`wasm_terminal.queryLayout`) y pollInput (fx:249-270) pierde la suya
//!     (`wasm_terminal.pollInput`): el import wasm_terminal se talla y Zig
//!     resuelve los identificadores tambien dentro de ramas comptime
//!     falsas. El resto de ambos metodos es byte-identico.
//!   - Las ramas comptime `.wasi` de ensureInteractive,
//!     captureOriginalTermios, enableRawMode, disableRawMode y read se
//!     conservan verbatim: no referencian wasm_terminal y compilan sin el
//!     import tallado.
//!   - El import de debug_trace se conserva reescrito tal como ordena la
//!     fase B1, aunque el tallado deja sus usos (logf en los helpers tmux,
//!     fx:207, fx:275-294) sin cuerpo.
//!
//! Superficie para B2 (integrador):
//!   - queryLayout devuelve `!Layout` donde `Layout = types.Layout` de
//!     tui/shared/types.zig (via terminal/terminal.zig verbatim). NO es el
//!     `Layout` del tui/terminal.zig plano viejo: src/bin/mini_tui.zig:73
//!     (`state.queryLayout(4) catch tui.terminal.Layout{...}`) deja de
//!     compilar con este porte (tipos struct incompatibles en el catch,
//!     verificado) y B2 debe actualizar ese fallback al Layout compartido.
//!     Los demas consumidores viejos (host.zig, event_loop.zig via anytype,
//!     tests/integration/tui_boot_test.zig) usan la superficie por
//!     nombres/campos y siguen compilando.
//!   - ensureInteractive exige isatty(stdin_fd) Y isatty(STDOUT_FILENO)
//!     (fx:88), a diferencia del cascaron anterior que solo miraba stdin.
//!   - io_mod usado aqui: getIo (rama wasi de read), tcgetattr,
//!     tcsetattr; en los tests PTY ademas getIo. getenv/milliTimestamp/
//!     sleep quedaron sin uso tras el tallado (los consumian
//!     queryCursorPosition, clearTmux y los helpers tmux).

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("shared/debug_trace.zig");
const io_mod = @import("shared/io.zig");
const types = @import("shared/types.zig");
const ui_terminal = @import("terminal/terminal.zig");
const resize_signal = @import("terminal/resize_signal.zig");

const Layout = types.Layout;

const supports_test_pty = switch (builtin.target.os.tag) {
    .linux,
    .macos,
    .freebsd,
    .netbsd,
    .openbsd,
    => true,
    else => false,
};

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]u8;

pub const PollResult = struct {
    readable: bool = false,
    hung_up: bool = false,
    has_error: bool = false,

    pub fn closed(self: PollResult) bool {
        return self.hung_up or self.has_error;
    }
};

pub const TerminalState = struct {
    stdin_fd: std.posix.fd_t = std.posix.STDIN_FILENO,
    original_termios: std.posix.termios = undefined,
    raw_enabled: bool = false,

    pub fn ensureInteractive(self: TerminalState) !void {
        if (comptime builtin.target.os.tag == .wasi) return;
        if (std.c.isatty(self.stdin_fd) == 0 or std.c.isatty(std.posix.STDOUT_FILENO) == 0) {
            return error.NotATerminal;
        }
    }

    pub fn captureOriginalTermios(self: *TerminalState) !void {
        if (comptime builtin.target.os.tag == .wasi) return;
        self.original_termios = try io_mod.tcgetattr(self.stdin_fd);
    }

    pub fn enableRawMode(self: *TerminalState) !void {
        if (comptime builtin.target.os.tag == .wasi) {
            self.raw_enabled = true;
            return;
        }
        var raw = self.original_termios;

        raw.iflag.BRKINT = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INLCR = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.iflag.IXOFF = false;

        raw.cflag.CSIZE = .CS8;

        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;

        const vmin_idx = vminIndex();
        const vtime_idx = vtimeIndex();
        if (vmin_idx < raw.cc.len and vtime_idx < raw.cc.len) {
            raw.cc[vmin_idx] = 1;
            raw.cc[vtime_idx] = 0;
        }

        try io_mod.tcsetattr(self.stdin_fd, .NOW, raw);
        self.raw_enabled = true;
    }

    pub fn disableRawMode(self: *TerminalState) void {
        if (!self.raw_enabled) return;
        if (comptime builtin.target.os.tag != .wasi) {
            io_mod.tcsetattr(self.stdin_fd, .FLUSH, self.original_termios) catch {};
        }
        self.raw_enabled = false;
    }

    pub fn queryDimensions(self: TerminalState) !ui_terminal.TerminalSize {
        return ui_terminal.queryTerminalSize(self.stdin_fd);
    }

    pub fn queryLayout(self: TerminalState, footer_rows: u16) !Layout {
        return ui_terminal.queryLayout(self.stdin_fd, footer_rows);
    }

    pub fn read(self: TerminalState, out: []u8) !usize {
        if (comptime builtin.target.os.tag == .wasi) {
            return std.Io.File.stdin().readStreaming(io_mod.getIo(), &.{out});
        }
        return std.posix.read(self.stdin_fd, out);
    }

    pub fn pollInput(self: TerminalState, timeout_ms: i32) !PollResult {
        if (timeout_ms > 0) {
            if (resize_signal.wakeReadFd()) |wfd| {
                var fds2 = [_]std.posix.pollfd{
                    .{ .fd = self.stdin_fd, .events = std.posix.POLL.IN, .revents = 0 },
                    .{ .fd = wfd, .events = std.posix.POLL.IN, .revents = 0 },
                };
                _ = try std.posix.poll(&fds2, timeout_ms);
                if ((fds2[1].revents & std.posix.POLL.IN) != 0) resize_signal.drainWakePipe();
                const revents = fds2[0].revents;
                return .{
                    .readable = (revents & std.posix.POLL.IN) != 0,
                    .hung_up = (revents & std.posix.POLL.HUP) != 0,
                    .has_error = (revents & std.posix.POLL.ERR) != 0,
                };
            }
        }
        var fds = [_]std.posix.pollfd{.{
            .fd = self.stdin_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};

        _ = try std.posix.poll(&fds, timeout_ms);
        const revents = fds[0].revents;
        return .{
            .readable = (revents & std.posix.POLL.IN) != 0,
            .hung_up = (revents & std.posix.POLL.HUP) != 0,
            .has_error = (revents & std.posix.POLL.ERR) != 0,
        };
    }
};

fn vminIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 6,
        .macos, .ios, .tvos, .watchos, .visionos => 16,
        .freebsd, .netbsd, .dragonfly, .openbsd => 16,
        else => 16,
    };
}

fn vtimeIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 5,
        .macos, .ios, .tvos, .watchos, .visionos => 17,
        .freebsd, .netbsd, .dragonfly, .openbsd => 17,
        else => 17,
    };
}

const TestPty = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,

    fn open() !TestPty {
        const flags = std.posix.O{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        };
        const flags_int: c_int = @bitCast(flags);
        const master_fd = posix_openpt(flags_int);
        if (master_fd < 0) return error.PtyUnavailable;
        errdefer closeTestFd(master_fd);

        if (grantpt(master_fd) != 0) return error.PtyUnavailable;
        if (unlockpt(master_fd) != 0) return error.PtyUnavailable;
        const slave_name = ptsname(master_fd) orelse return error.PtyUnavailable;
        const slave_fd = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, flags, 0);
        errdefer closeTestFd(slave_fd);

        return .{
            .master = master_fd,
            .slave = slave_fd,
        };
    }

    fn close(self: TestPty) void {
        closeTestFd(self.master);
        closeTestFd(self.slave);
    }
};

fn closeTestFd(fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(io_mod.getIo());
}

test "enableRawMode preserves already queued input" {
    if (!supports_test_pty) return error.SkipZigTest;

    const pty = try TestPty.open();
    defer pty.close();

    var original = try io_mod.tcgetattr(pty.slave);
    original.lflag.ECHO = false;
    original.lflag.ICANON = false;
    original.lflag.ISIG = false;
    const vmin_idx = vminIndex();
    const vtime_idx = vtimeIndex();
    if (vmin_idx < original.cc.len and vtime_idx < original.cc.len) {
        original.cc[vmin_idx] = 1;
        original.cc[vtime_idx] = 0;
    }
    try io_mod.tcsetattr(pty.slave, .NOW, original);

    var terminal = TerminalState{ .stdin_fd = pty.slave };
    try terminal.captureOriginalTermios();

    const queued = [_]u8{3};
    try (std.Io.File{
        .handle = pty.master,
        .flags = .{ .nonblocking = false },
    }).writeStreamingAll(io_mod.getIo(), &queued);

    try terminal.enableRawMode();
    defer terminal.disableRawMode();

    var fds = [_]std.posix.pollfd{.{
        .fd = pty.slave,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 100));
    try std.testing.expect((fds[0].revents & std.posix.POLL.IN) != 0);

    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.read(pty.slave, &buf));
    try std.testing.expectEqual(@as(u8, 3), buf[0]);
}

test "enableRawMode preserves carriage return input" {
    if (!supports_test_pty) return error.SkipZigTest;

    const pty = try TestPty.open();
    defer pty.close();

    var original = try io_mod.tcgetattr(pty.slave);
    original.iflag.IGNCR = true;
    original.iflag.ICRNL = true;
    original.iflag.INLCR = true;
    try io_mod.tcsetattr(pty.slave, .NOW, original);

    var terminal = TerminalState{ .stdin_fd = pty.slave };
    try terminal.captureOriginalTermios();
    try terminal.enableRawMode();
    defer terminal.disableRawMode();

    const raw = try io_mod.tcgetattr(pty.slave);
    try std.testing.expect(!raw.iflag.IGNCR);
    try std.testing.expect(!raw.iflag.ICRNL);
    try std.testing.expect(!raw.iflag.INLCR);

    const enter = [_]u8{'\r'};
    try (std.Io.File{
        .handle = pty.master,
        .flags = .{ .nonblocking = false },
    }).writeStreamingAll(io_mod.getIo(), &enter);

    var fds = [_]std.posix.pollfd{.{
        .fd = pty.slave,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 100));
    try std.testing.expect((fds[0].revents & std.posix.POLL.IN) != 0);

    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.read(pty.slave, &buf));
    try std.testing.expectEqual(@as(u8, '\r'), buf[0]);
}
