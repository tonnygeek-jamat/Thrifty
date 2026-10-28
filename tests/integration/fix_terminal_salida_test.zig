//! CONTRATO integration:fix-terminal-salida — auditoría, lote terminal-salida.
//!
//! Las mismas piezas que usa el binario, juntas y con efectos reales:
//! ThriftyApp con su wire capturado (frame_sink), bash local, PTY real con
//! TerminalState en raw, procesos de procrun y el motor VT de fx (Grid) para
//! leer lo que el terminal mostraría. Cada test nombra su cluster.
const std = @import("std");
const builtin = @import("builtin");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const app_mod = tui.app;
const testing = std.testing;

const exit_guard = tui.exit_guard;

const supports_pty = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

/// Wire acumulado de un ThriftyApp (lo que el binario escribe al terminal).
const WireSink = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *WireSink = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(self.alloc, bytes) catch {};
    }

    fn frameSink(self: *WireSink) app_mod.FrameSink {
        return .{ .ctx = self, .write = WireSink.write };
    }
};

fn toolcallReply(alloc: std.mem.Allocator, cmd: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    try function.put(alloc, "arguments", .{ .string = try std.fmt.allocPrint(alloc, "{{\"command\":\"{s}\"}}", .{cmd}) });
    var call: std.json.ObjectMap = .empty;
    try call.put(alloc, "id", .{ .string = "call_1" });
    try call.put(alloc, "type", .{ .string = "function" });
    try call.put(alloc, "function", .{ .object = function });
    var calls = std.json.Array.init(alloc);
    try calls.append(.{ .object = call });
    var act: std.json.ObjectMap = .empty;
    try act.put(alloc, "command", .{ .string = cmd });
    try act.put(alloc, "tool_call_id", .{ .string = "call_1" });
    var actions = std.json.Array.init(alloc);
    try actions.append(.{ .object = act });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "tool_calls", .{ .array = calls });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

fn finalReply(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = text });
    return .{ .object = m };
}

fn commitOnce(app: *app_mod.ThriftyApp) !void {
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
}

fn submit(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn gridOf(alloc: std.mem.Allocator, wire: []const u8, cols: u16, rows: u16) !tui.vt.Grid {
    var grid = try tui.vt.Grid.init(alloc, cols, rows);
    try grid.feed(wire);
    return grid;
}

/// Texto de una fila sin los blancos del final (memoria del allocator del Grid).
fn rowText(grid: tui.vt.Grid, row: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try grid.rowTextTrimmed(row, &out);
    return out.items;
}

// ---------- autowrap-apagado-al-salir ----------

test "autowrap-apagado-al-salir: turno real, salida inline y el terminal queda con autowrap" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var sink = WireSink{ .alloc = alloc };
    try sink.bytes.appendSlice(alloc, tui.terminal.interactive_mode_enable_sequence);
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 12,
        .cols = 40,
        .start_row = 1,
        .reply_values = &.{
            try toolcallReply(alloc, "echo hola"),
            try finalReply(alloc, "listo"),
        },
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{}) },
        .frame_sink = sink.frameSink(),
    });
    defer app.deinit();
    try commitOnce(app);
    try submit(app, "revisa");
    try commitOnce(app);
    // El cuerpo del turno abre y cierra el autowrap (?7h … ?7l).
    try testing.expect(std.mem.indexOf(u8, sink.bytes.items, "\x1b[?7h") != null);

    // El epílogo del binario: borrar la franja y restaurar.
    app.prepareInlineExit();
    try sink.bytes.appendSlice(alloc, exit_guard.inline_exit_full_restore);
    const wire = sink.bytes.items;
    const last_on = std.mem.lastIndexOf(u8, wire, "\x1b[?7h").?;
    const last_off = std.mem.lastIndexOf(u8, wire, "\x1b[?7l").?;
    try testing.expect(last_on > last_off);

    var grid = try gridOf(alloc, wire, 40, 12);
    defer grid.deinit();
    try testing.expect(grid.autowrap);
    try testing.expect(grid.cursor_visible);
    // La franja propia quedó borrada: el shell retoma en filas limpias.
    var row = app.inlineOwnedTopForTesting();
    while (row <= 12) : (row += 1) {
        try testing.expectEqualStrings("", try rowText(grid, row));
    }
}
