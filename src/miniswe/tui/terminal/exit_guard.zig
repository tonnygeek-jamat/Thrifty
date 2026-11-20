//! Guardia de salida del terminal (Thrifty): lo que se escribe al cerrar la
//! sesión para que el shell del usuario vuelva limpio. terminal.zig es
//! VERBATIM de fx y su test in-file está firmado como contrato (ledger #30),
//! así que lo que agrega Thrifty vive aquí y se compone sobre sus
//! constantes sin tocarlas.
//!
//! También guarda lo que el handler de señales fatales necesita para dejar
//! el shell limpio (termios original, modos armados, borde de la franja,
//! pantalla alterna) y mata los grupos de procesos vivos de procrun.
const std = @import("std");
const terminal = @import("terminal.zig");
const shell_runtime = @import("../shell_runtime.zig");
const procrun = @import("../../procrun.zig");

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

/// Prefijo común de la salida normal inline. La rama tmux corta aquí y sólo
/// apaga modifyOtherKeys: tmux no reenvía el pop kitty (`CSI < u`) y fx lo
/// omite a propósito para no dejar un byte extra en el panel.
const inline_restore_prefix = terminal.theme_notification_disable_sequence ++
    "\x1b[?2026l" ++
    "\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l" ++
    "\x1b[?1l\x1b>" ++
    "\x1b[4l\x1b[?6l" ++
    "\x1b[?2004l" ++
    "\x1b]7501;state=clear\x1b\\";

/// Restauración normal dentro de tmux: sin `CSI < u`.
pub const tmux_inline_exit_full_restore = inline_restore_prefix ++ "\x1b[>4;0m" ++ exit_cleanup_sequence;

pub fn normalExitRestoreSequence(tmux: bool) []const u8 {
    return if (tmux) tmux_inline_exit_full_restore else inline_exit_full_restore;
}

/// Restauración cuando el arranque falla con el terminal ya armado (modos
/// del teclado, bracketed paste, ?7l): la misma de la salida normal y un
/// salto de línea para que el «Error: …» quede al principio de su fila.
pub const startup_abort_restore = inline_exit_full_restore ++ "\r\n";

pub fn startupAbortRestoreSequence(tmux: bool) []const u8 {
    return if (tmux) tmux_inline_exit_full_restore ++ "\r\n" else startup_abort_restore;
}

// ---------- señales fatales (fx abnormalExitHandlerWithRestore) ----------
//
// El estado que lee el handler vive en globales atómicas que se escriben
// FUERA de contexto de señal (arranque, cada frame, salida). El handler solo
// llama write(2), tcsetattr(3), kill(2), poll(2) y unlink(2), todas
// async-signal-safe: nada de allocator, locks ni CliIo.

var in_fd = std.atomic.Value(std.posix.fd_t).init(0);
var out_fd = std.atomic.Value(std.posix.fd_t).init(1);
var saved_termios: std.posix.termios = undefined;
var termios_saved = std.atomic.Value(bool).init(false);
var raw_active = std.atomic.Value(bool).init(false);
var modes_active = std.atomic.Value(bool).init(false);
var band_top = std.atomic.Value(u16).init(0);
var alt_screen = std.atomic.Value(bool).init(false);
var frozen_flag = std.atomic.Value(bool).init(false);
var seq_written = std.atomic.Value(bool).init(false);
var tmux_active = std.atomic.Value(bool).init(false);

/// Termios original del tty (captureOriginalTermios) y su fd: el handler lo
/// repone si el raw mode sigue activo.
pub fn armTermios(fd: std.posix.fd_t, termios: std.posix.termios) void {
    saved_termios = termios;
    in_fd.store(fd, .release);
    termios_saved.store(true, .release);
}

pub fn noteRawMode(active: bool) void {
    raw_active.store(active, .release);
}

/// Los modos interactivos (kitty keyboard, modifyOtherKeys, bracketed
/// paste, ?7l) quedaron armados sobre `fd`.
pub fn armModes(fd: std.posix.fd_t) void {
    armModesFor(fd, false);
}

pub fn armModesFor(fd: std.posix.fd_t, tmux: bool) void {
    out_fd.store(fd, .release);
    seq_written.store(false, .release);
    modes_active.store(true, .release);
    tmux_active.store(tmux, .release);
}

/// La salida (normal o de arranque fallido) ya restauró el terminal: una
/// señal posterior no vuelve a escribir.
pub fn noteNormalRestoreDone() void {
    modes_active.store(false, .release);
    seq_written.store(true, .release);
}

/// Fila superior de la franja propia en el último frame (la que la salida
/// borra con CUP + ED 0).
pub fn noteBandTop(row: u16) void {
    band_top.store(row, .release);
}

/// El visor de detalle (ctrl+o) entró o salió de la pantalla alterna.
pub fn noteAltScreen(active: bool) void {
    alt_screen.store(active, .release);
}

/// Tras una señal o un crash nadie más pinta: un frame de otro hilo no cae
/// encima de la restauración.
pub fn frozen() bool {
    return frozen_flag.load(.acquire);
}

/// Estado global de vuelta a cero (contratos: cada test arma lo suyo).
pub fn resetForTesting() void {
    in_fd.store(0, .release);
    out_fd.store(1, .release);
    termios_saved.store(false, .release);
    raw_active.store(false, .release);
    modes_active.store(false, .release);
    band_top.store(0, .release);
    alt_screen.store(false, .release);
    frozen_flag.store(false, .release);
    seq_written.store(false, .release);
    tmux_active.store(false, .release);
}

pub const Snapshot = struct {
    modes: bool,
    alt_screen: bool = false,
    band_top: u16 = 0,
    tmux: bool = false,
};

pub fn snapshot() Snapshot {
    return .{
        .modes = modes_active.load(.acquire),
        .alt_screen = alt_screen.load(.acquire),
        .band_top = band_top.load(.acquire),
        .tmux = tmux_active.load(.acquire),
    };
}

/// CUP a la columna 1 de `row` (el borde vivo del documento) para después
/// de la restauración: su `?6l` (DECOM) lleva el cursor a home en tmux,
/// xterm y Ghostty, y el shell escribiría su prompt (o «suspended») encima
/// del transcript visible.
fn writeBackToBand(w: *std.Io.Writer, row: u16) !void {
    if (row > 0) try w.print("\x1b[{d};1H", .{row});
}

/// Restauración de una salida ANORMAL, pura (cabe en 256 bytes): cierra el
/// synchronized update que pudo quedar abierto, sale del visor si estaba en
/// la pantalla alterna, borra la franja propia como prepareInlineExit,
/// escribe la restauración inline completa y deja el cursor en el borde del
/// documento, donde el shell retoma. Sin modos armados no hay nada que
/// revertir.
pub fn buildAbnormalRestore(buf: []u8, s: Snapshot) []const u8 {
    if (!s.modes) return "";
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("\x1b[?2026l") catch return "";
    if (s.alt_screen) w.writeAll(terminal.alternate_screen_leave_sequence) catch return "";
    if (s.band_top > 0) {
        w.print("\x1b[{d};1H\x1b[0J", .{s.band_top}) catch return "";
    } else {
        w.writeAll("\r\n") catch return "";
    }
    w.writeAll(normalExitRestoreSequence(s.tmux)) catch return "";
    if (s.band_top > 0) {
        writeBackToBand(&w, s.band_top) catch return "";
        // Lo último sigue siendo autowrap y cursor visibles.
        w.writeAll("\x1b[?7h\x1b[?25h") catch return "";
    }
    return w.buffered();
}

/// Ciclo Ctrl-Z del proceso: deja el terminal en modo cocido, entrega TSTP al
/// proceso (o al stub del test), y al volver con CONT relee el termios,
/// rearma raw + los modos interactivos y marca el frame para reconciliar.
/// Tras la restauración el cursor vuelve al borde del documento (la app ya
/// borró la franja con prepareInlineExit): el «suspended» del shell cae bajo
/// la conversación, como en fx.
pub fn suspendCycle(
    state: *shell_runtime.TerminalState,
    out: anytype,
    tmux: ?[]const u8,
    stop: *const fn () void,
) void {
    out.write(normalExitRestoreSequence(tmux != null));
    var cup: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&cup);
    writeBackToBand(&w, band_top.load(.acquire)) catch {};
    if (w.buffered().len > 0) out.write(w.buffered());
    noteNormalRestoreDone();
    state.disableRawMode();
    noteRawMode(false);
    stop();

    state.captureOriginalTermios() catch {};
    state.enableRawMode() catch {};
    noteRawMode(state.raw_enabled);
    out.write(terminal.interactiveModeEnableSequence(tmux));
    armModesFor(1, tmux != null);
}

fn writeAllFd(fd: std.posix.fd_t, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n <= 0) {
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            return;
        }
        rest = rest[@intCast(n)..];
    }
}

/// Restaura escape sequences y termios original sin tocar procesos hijos.
fn restoreTerminalOnly() void {
    frozen_flag.store(true, .release);
    if (!seq_written.swap(true, .acq_rel)) {
        const snap = snapshot();
        if (snap.modes) {
            var buf: [256]u8 = undefined;
            const fd = out_fd.load(.acquire);
            writeAllFd(fd, buildAbnormalRestore(&buf, snap));
            writeAllFd(fd, "\x1b]9;4;0\x07\x1b]2;\x07");
        }
    }
    if (raw_active.load(.acquire) and termios_saved.load(.acquire)) {
        _ = std.c.tcsetattr(in_fd.load(.acquire), .NOW, &saved_termios);
    }
}

/// Lo que hace una salida anormal antes de morir: congela los frames,
/// restaura el terminal (escape sequences + termios) ANTES de terminar los
/// grupos de comandos vivos (por si ese wait tarda o llega SIGKILL), y
/// finalmente mata los grupos de procrun y borra sus temporales.
pub fn restoreAbnormal() void {
    restoreTerminalOnly();
    procrun.terminateLiveGroups();
}

/// Handler de TERM/HUP/INT/QUIT: restaura, repone la disposición por
/// defecto y re-levanta la señal (el proceso muere por ella, como fx).
pub fn onFatalSignal(sig: std.posix.SIG) callconv(.c) void {
    restoreAbnormal();
    var dfl: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(sig, &dfl, null);
    std.posix.raise(sig) catch {};
}

fn onCrashSignal(sig: std.posix.SIG) callconv(.c) void {
    restoreTerminalOnly();
    var dfl: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(sig, &dfl, null);
    var unmask = std.posix.sigemptyset();
    std.posix.sigaddset(&unmask, sig);
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &unmask, null);
    std.posix.raise(sig) catch {};
}

pub const fatal_signals = [_]std.posix.SIG{ .TERM, .HUP, .INT, .QUIT };
pub const crash_signals = [_]std.posix.SIG{ .SEGV, .BUS, .ABRT, .ILL, .FPE };

/// Instala onFatalSignal. Va al principio del binario: un Ctrl-C (tty
/// cocido) o cerrar la pestaña durante el preflight de Grepy también mata
/// los grupos de npm, codegraph o zg. La máscara bloquea las demás señales
/// fatales mientras corre el handler, para que no se aniden.
pub fn installSignalHandlers() void {
    var mask = std.posix.sigemptyset();
    for (fatal_signals) |sig| std.posix.sigaddset(&mask, sig);
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onFatalSignal },
        .mask = mask,
        .flags = 0,
    };
    for (fatal_signals) |sig| std.posix.sigaction(sig, &act, null);

    const crash_act: std.posix.Sigaction = .{
        .handler = .{ .handler = onCrashSignal },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESETHAND,
    };
    for (crash_signals) |sig| std.posix.sigaction(sig, &crash_act, null);
}
