//! CONTRATO integration:tui-answer-reflow — resize con respuesta y resumen.
const std = @import("std");
const testing = std.testing;
const miniswe = @import("miniswe");
const tui = miniswe.tui;

fn reply(alloc: std.mem.Allocator, content: []const u8) !std.json.Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "prompt_tokens", .{ .integer = 10 });
    try extra.put(alloc, "completion_tokens", .{ .integer = 5 });
    var object: std.json.ObjectMap = .empty;
    try object.put(alloc, "role", .{ .string = "assistant" });
    try object.put(alloc, "content", .{ .string = content });
    try object.put(alloc, "extra", .{ .object = extra });
    return .{ .object = object };
}

test "la respuesta y el resumen sobreviven al cambio de ancho" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const replies = [_]std.json.Value{
        try reply(alloc, "respuesta-integracion-uno respuesta-integracion-dos respuesta-integracion-tres"),
    };
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .cols = 30,
        .rows = 30,
        .reply_values = &replies,
        .cwd = "/tmp",
    });
    defer app.deinit();

    for ("pregunta") |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');
    try testing.expect(std.mem.indexOf(u8, app.shell.transcript.items, "respuesta-integracion-uno respuesta-integracion-dos") == null);
    try testing.expect(std.mem.indexOf(u8, app.shell.transcript.items, "(↑10 ↓5)") != null);

    try app.applyTerminalSize(30, 100);
    const doc = app.shell.transcript.items;
    try testing.expect(std.mem.indexOf(u8, doc, "respuesta-integracion-uno respuesta-integracion-dos respuesta-integracion-tres") != null);
    try testing.expect(std.mem.indexOf(u8, doc, "(↑10 ↓5)") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc, "respuesta-integracion-uno"));
    try testing.expect(app.inline_pending_reconcile);
}
