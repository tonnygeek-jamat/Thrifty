//! Título del terminal (OSC 2) como contrato de presentación.
//! TALLADO desde fx: src/core/hosts/host.zig (archivo fx completo: 407
//! líneas). PLAN_CARCASA C3.
//!
//! Se conserva VERBATIM el contrato `TerminalTitle` (fx:55-70) con su
//! implementación no-op `unavailable_terminal_title` (fx:72-79): es todo lo
//! que ui/render.zig consume (terminalTitleFor + .set). Se talla el resto de
//! fx (secret store, env del host, wasm): arnés de fx que no entra.
const std = @import("std");

pub const TerminalTitle = struct {
    context: ?*anyopaque = null,
    set_fn: *const fn (?*anyopaque, []const u8) void,
    clear_fn: *const fn (?*anyopaque) void,

    /// Borrows `label` for this call. Callers resolve what the label says; the
    /// provider only renders it. Terminal write failures are intentionally
    /// non-fatal because the title is presentation metadata.
    pub fn set(self: TerminalTitle, label: []const u8) void {
        self.set_fn(self.context, label);
    }

    pub fn clear(self: TerminalTitle) void {
        self.clear_fn(self.context);
    }
};

pub const unavailable_terminal_title: TerminalTitle = .{
    .set_fn = ignoreTerminalTitleSet,
    .clear_fn = ignoreTerminalTitleClear,
};

fn ignoreTerminalTitleSet(_: ?*anyopaque, _: []const u8) void {}

fn ignoreTerminalTitleClear(_: ?*anyopaque) void {}
