//! CONTRATO unit:tui-answer-reflow — la respuesta se re-envuelve al resize.
const std = @import("std");
const testing = std.testing;
const miniswe = @import("miniswe");
const tui = miniswe.tui;

test "renderAnswerRows cambia el corte con el ancho y conserva el gutter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const text = "palabra-larga-uno palabra-larga-dos palabra-larga-tres";

    const narrow = try tui.answer_reflow.renderAnswerRows(alloc, text, 24, false);
    const wide = try tui.answer_reflow.renderAnswerRows(alloc, text, 80, false);
    try testing.expect(std.mem.indexOf(u8, narrow, "\n") != null);
    try testing.expect(std.mem.indexOf(u8, wide, "palabra-larga-uno palabra-larga-dos palabra-larga-tres\n") != null);
}

test "los bloques de código llevan etiqueta y resaltado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const rendered = try tui.answer_reflow.renderAnswerRows(
        alloc,
        "```zig\nconst answer = 42;\n```\n",
        80,
        false,
    );
    try testing.expect(std.mem.indexOf(u8, rendered, "zig") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "│") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "const") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "42") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "\x1b[38;5;") != null);
}

test "resize reemplaza la respuesta del transcript por el envoltorio nuevo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const replies = [_]std.json.Value{
        try message(alloc, "assistant", "respuesta-larga-uno respuesta-larga-dos respuesta-larga-tres"),
    };
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .cols = 28,
        .rows = 30,
        .reply_values = &replies,
    });
    defer app.deinit();

    for ("hola") |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');
    const old_doc = try alloc.dupe(u8, app.shell.transcript.items);
    try testing.expect(std.mem.indexOf(u8, old_doc, "respuesta-larga-uno respuesta-larga-dos") == null);

    try app.applyTerminalSize(30, 90);
    const doc = app.shell.transcript.items;
    try testing.expect(std.mem.indexOf(u8, doc, "respuesta-larga-uno respuesta-larga-dos respuesta-larga-tres\n") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc, "respuesta-larga-uno"));
    try testing.expectEqual(@as(u16, 90), app.answer_reflow_state.cols);
    try testing.expect(app.inline_pending_reconcile);
}

fn message(alloc: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(alloc, "role", .{ .string = role });
    try object.put(alloc, "content", .{ .string = content });
    return .{ .object = object };
}
