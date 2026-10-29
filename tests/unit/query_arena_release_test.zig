//! CONTRATO unit:query-arena-release — las arenas de query/comando no viven
//! hasta salir.
const std = @import("std");
const testing = std.testing;
const miniswe = @import("miniswe");
const tui = miniswe.tui;

fn final(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var msg: std.json.ObjectMap = .empty;
    try msg.put(alloc, "role", .{ .string = "assistant" });
    try msg.put(alloc, "content", .{ .string = text });
    return .{ .object = msg };
}

fn toolcall(alloc: std.mem.Allocator, cmd: []const u8) !std.json.Value {
    var action: std.json.ObjectMap = .empty;
    try action.put(alloc, "command", .{ .string = cmd });
    try action.put(alloc, "tool_call_id", .{ .string = "c1" });
    var actions = std.json.Array.init(alloc);
    try actions.append(.{ .object = action });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    var msg: std.json.ObjectMap = .empty;
    try msg.put(alloc, "role", .{ .string = "assistant" });
    try msg.put(alloc, "content", .{ .string = "" });
    try msg.put(alloc, "extra", .{ .object = extra });
    return .{ .object = msg };
}

test "las arenas de query y comando se liberan tras cada join" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const replies = [_]std.json.Value{
        try toolcall(alloc, "printf 'salida\\n'"),
        try final(alloc, "uno"),
        try final(alloc, "dos"),
        try final(alloc, "tres"),
    };
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .cwd = "/tmp",
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .timeout = 20 }) },
        .reply_values = &replies,
    });
    defer app.deinit();

    for ("uno\r") |byte| try app.ingestByte(byte);
    for ("dos\r") |byte| try app.ingestByte(byte);
    for ("tres\r") |byte| try app.ingestByte(byte);

    try testing.expectEqual(@as(usize, 5), app.queryArenaCount());
    try testing.expectEqual(@as(usize, 0), app.liveQueryArenaCount());
    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "tres") != null);
}
