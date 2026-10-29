//! Secuencias de control y geometria del terminal del cascaron fx.
//! VERBATIM de fx/src/ui/terminal/terminal.zig:1-142, tests in-file incluidos.
//! Unica edicion autorizada (PLAN_TUI.md §2): el import
//! `../../core/shared/types.zig` (fx:2) pasa a `../shared/types.zig`, porque
//! `Layout` vive en `tui/shared/types.zig` en el layout espejo.

const std = @import("std");
const types = @import("../shared/types.zig");

pub const interactive_mode_enable_sequence = "\x1b[>4;2m\x1b[>1u\x1b[?2004h\x1b[?7l";
const tmux_interactive_mode_enable_sequence = "\x1b[>4;2m\x1b[?2004h\x1b[?7l";
pub const theme_notification_enable_sequence = "\x1b[?2031h";
pub const theme_notification_disable_sequence = "\x1b[?2031l";
pub const theme_color_scheme_query = "\x1b[?996n";
pub const theme_background_query = "\x1b]11;?\x1b\\";
pub const theme_response_fence_query = "\x1b[c";
pub const theme_background_query_with_fence = theme_background_query ++ theme_response_fence_query;
pub const alternate_screen_leave_sequence = "\x1b[?1049l";
pub const alternate_mouse_tracking_leave_sequence = "\x1b[?1000l\x1b[?1006l";

pub fn alternateScreenLeaveSequence(mouse_tracking_active: bool) []const u8 {
    return if (mouse_tracking_active)
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence
    else
        alternate_screen_leave_sequence;
}

pub fn alternateScreenFrameRestoreSequence(mouse_tracking_active: bool) []const u8 {
    return if (mouse_tracking_active)
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence ++ "\x1b[?25l"
    else
        alternate_screen_leave_sequence ++ "\x1b[?25l";
}

/// Thrifty (post-entrega 14): restauración COMPLETA al cerrar la sesión.
/// El binario habilita con interactiveModeEnableSequence `>4;2m`, `>1u`,
/// `?2004h`, `?7l` y entra a `?1049h`; al salir se revierten TODAS: sale
/// de la pantalla alterna, bracketed-paste off, kitty keyboard pop (`<u`),
/// modifyOtherKeys off (`>4;0m`), autowrap on y cursor visible (es la forma
/// del normal_exit_restore de fx app_lifecycle aplicada a lo que abrimos).
pub const session_exit_restore_sequence = alternate_screen_leave_sequence ++
    "\x1b[?2004l\x1b[<u\x1b[>4;0m\x1b[?7h\x1b[?25h";

/// Thrifty (FIX POST-ENTREGA 25, inline): restauración de la sesión INLINE.
/// VERBATIM del normal_exit_restore de fx app_lifecycle: la sesión inline vive
/// en el buffer primario (la conversación queda en el scrollback nativo), así
/// que NO lleva ?1049l — la pantalla alterna es solo de pantallas de excepción
/// (aprobaciones, transcript completo, catálogo) y aquí nunca se entró.
/// Restaura: notificación de tema, sync updates, ratón, cursor keys appmode,
/// insert/origin mode, bracketed-paste, program status (7501 clear), kitty
/// keyboard pop y modifyOtherKeys off.
pub const inline_exit_restore_sequence = theme_notification_disable_sequence ++
    "\x1b[?2026l" ++
    "\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l" ++
    "\x1b[?1l\x1b>" ++
    "\x1b[4l\x1b[?6l" ++
    "\x1b[?2004l" ++
    "\x1b]7501;state=clear\x1b\\" ++
    "\x1b[<u\x1b[>4;0m" ++
    "\x1b[?7h\x1b[0m\x1b[?25h";

/// Re-export del probe de cursor (DSR/CPR) verbatim de fx: el arranque inline
/// lo usa para sembrar la fila viva (dónde está el prompt del shell).
pub const cursor_probe = @import("cursor_probe.zig");

test "inline exit restore keeps the conversation in native scrollback" {
    // fx app_lifecycle: la salida NORMAL de una sesión inline jamás sale de la
    // pantalla alterna (nunca se entró); solo el restore ANORMAL (señales) la
    // incluye como catch-all de pantallas de excepción a medias.
    try std.testing.expect(std.mem.find(u8, inline_exit_restore_sequence, "?1049") == null);
    try std.testing.expect(std.mem.find(u8, inline_exit_restore_sequence, "\x1b[?2004l") != null);
    try std.testing.expect(std.mem.find(u8, inline_exit_restore_sequence, "\x1b[<u") != null);
    try std.testing.expect(std.mem.find(u8, inline_exit_restore_sequence, "\x1b[>4;0m") != null);
    try std.testing.expect(std.mem.find(u8, inline_exit_restore_sequence, "\x1b[?7h") != null);
    try std.testing.expect(std.mem.find(u8, inline_exit_restore_sequence, "\x1b[?25h") != null);
    try std.testing.expect(std.mem.find(u8, inline_exit_restore_sequence, "\x1b]7501;state=clear\x1b\\") != null);
    try std.testing.expect(std.mem.find(u8, inline_exit_restore_sequence, "\x1b[?2026l") != null);
}

test "session exit restore leaves the shell clean" {
    // Todo lo que el arranque habilita queda revertido al salir.
    try std.testing.expectEqualStrings(
        "\x1b[?1049l\x1b[?2004l\x1b[<u\x1b[>4;0m\x1b[?7h\x1b[?25h",
        session_exit_restore_sequence,
    );
    try std.testing.expect(std.mem.find(u8, session_exit_restore_sequence, "?25l") == null);
    try std.testing.expect(std.mem.find(u8, session_exit_restore_sequence, "?2004h") == null);
    try std.testing.expect(std.mem.find(u8, session_exit_restore_sequence, "?7l") == null);
}

pub fn interactiveModeEnableSequence(tmux: ?[]const u8) []const u8 {
    return if (tmux == null)
        interactive_mode_enable_sequence
    else
        tmux_interactive_mode_enable_sequence;
}

pub const TerminalSize = struct { rows: u16, cols: u16 };

pub fn queryTerminalSize(fd: std.posix.fd_t) !TerminalSize {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const req: c_int = @intCast(std.c.T.IOCGWINSZ);
    const rc = std.c.ioctl(fd, req, &ws);
    if (rc == -1 or ws.row == 0 or ws.col == 0) {
        return error.UnableToReadTerminalSize;
    }
    return .{ .rows = ws.row, .cols = ws.col };
}

pub fn queryLayout(fd: std.posix.fd_t, footer_rows: u16) !types.Layout {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };

    const req: c_int = @intCast(std.c.T.IOCGWINSZ);
    const rc = std.c.ioctl(fd, req, &ws);
    if (rc == -1 or ws.row == 0 or ws.col == 0) {
        return error.UnableToReadTerminalSize;
    }
    return layoutFromSize(ws.row, ws.col, footer_rows);
}

pub fn layoutFromSize(rows: u16, cols: u16, footer_rows: u16) !types.Layout {
    if (rows <= footer_rows) return error.TerminalTooSmall;

    return .{
        .rows = rows,
        .cols = cols,
        .content_bottom = rows - footer_rows,
        .divider_top_row = rows - 3,
        .input_row = rows - 2,
        .divider_bottom_row = rows - 1,
        .hint_row = rows,
    };
}

pub fn isInvalidLayoutError(err: anyerror) bool {
    return err == error.UnableToReadTerminalSize or err == error.TerminalTooSmall;
}

pub fn moveCursorSequence(buf: []u8, row: u16, col: u16) ![]const u8 {
    return std.mem.print(buf, "\x1b[{d};{d}H", .{ row, col });
}

test "moveCursorSequence formats correctly" {
    var buf: [32]u8 = undefined;
    const seq = try moveCursorSequence(&buf, 10, 5);
    try std.testing.expectEqualStrings("\x1b[10;5H", seq);
}

test "moveCursorSequence row 1 col 1" {
    var buf: [32]u8 = undefined;
    const seq = try moveCursorSequence(&buf, 1, 1);
    try std.testing.expectEqualStrings("\x1b[1;1H", seq);
}

test "layoutFromSize derives shared native and WASM terminal geometry" {
    const layout = try layoutFromSize(24, 80, 4);
    try std.testing.expectEqual(@as(u16, 24), layout.rows);
    try std.testing.expectEqual(@as(u16, 80), layout.cols);
    try std.testing.expectEqual(@as(u16, 20), layout.content_bottom);
    try std.testing.expectEqual(@as(u16, 21), layout.divider_top_row);
    try std.testing.expectEqual(@as(u16, 22), layout.input_row);
    try std.testing.expectEqual(@as(u16, 23), layout.divider_bottom_row);
    try std.testing.expectEqual(@as(u16, 24), layout.hint_row);
    try std.testing.expectError(error.TerminalTooSmall, layoutFromSize(4, 80, 4));
}

test "alternate screen leave sequence includes active mouse modes exactly once" {
    try std.testing.expectEqualStrings(
        alternate_screen_leave_sequence,
        alternateScreenLeaveSequence(false),
    );
    try std.testing.expectEqualStrings(
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence,
        alternateScreenLeaveSequence(true),
    );
}

test "alternate screen frame restore leaves the cursor hidden for repaint" {
    try std.testing.expectEqualStrings(
        alternate_screen_leave_sequence ++ "\x1b[?25l",
        alternateScreenFrameRestoreSequence(false),
    );
    try std.testing.expectEqualStrings(
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence ++ "\x1b[?25l",
        alternateScreenFrameRestoreSequence(true),
    );
}

test "interactive mode preserves direct terminal keyboard protocols" {
    try std.testing.expectEqualStrings(
        interactive_mode_enable_sequence,
        interactiveModeEnableSequence(null),
    );
}

test "interactive mode leaves kitty keyboard negotiation to tmux" {
    const sequence = interactiveModeEnableSequence("");

    try std.testing.expectEqualStrings(
        "\x1b[>4;2m\x1b[?2004h\x1b[?7l",
        sequence,
    );
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[>1u") == null);
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[>4;2m") != null);
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?2004h") != null);
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?7l") != null);
}

test "interactive mode leaves native terminal scrollback enabled" {
    for ([_]?[]const u8{ null, "" }) |tmux| {
        const sequence = interactiveModeEnableSequence(tmux);
        try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?1000h") == null);
        try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?1002h") == null);
        try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?1006h") == null);
    }
}
