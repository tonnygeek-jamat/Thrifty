//! CONTRATO unit:tui-revert — `/revert` del último turno del agente.
const std = @import("std");
const testing = std.testing;
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const undo = tui.undo_journal;

fn tmpPath(alloc: std.mem.Allocator, tmp: *testing.TmpDir) ![]u8 {
    return std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
}

fn write(path: []const u8, text: []const u8) !void {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    try std.Io.Dir.cwd().writeFile(threaded.io(), .{ .sub_path = path, .data = text });
}

fn read(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    return std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, alloc, .limited(1 << 20));
}

fn exists(path: []const u8) bool {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    std.Io.Dir.cwd().access(threaded.io(), path, .{}) catch return false;
    return true;
}

fn remove(path: []const u8) void {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    std.Io.Dir.cwd().deleteFile(threaded.io(), path) catch {};
}

fn editChange(alloc: std.mem.Allocator, path: []const u8, before: ?[]const u8, after: ?[]const u8) !tui.edit_watch.Change {
    return .{
        .path = try alloc.dupe(u8, path),
        .before = if (before) |text| try alloc.dupe(u8, text) else null,
        .after = if (after) |text| try alloc.dupe(u8, text) else null,
    };
}

test "journal fusiona, acota y reverte cada tipo de cambio" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpPath(alloc, &tmp);
    try write(try std.fmt.allocPrint(alloc, "{s}/a.txt", .{root}), "uno\n");
    try write(try std.fmt.allocPrint(alloc, "{s}/gone.txt", .{root}), "gone\n");

    var journal: undo.Journal = .{};
    defer journal.deinit(alloc);
    journal.beginTurn();
    const first = [_]tui.edit_watch.Change{
        try editChange(alloc, "a.txt", "uno\n", "UNO\n"),
        try editChange(alloc, "nuevo.txt", null, "nuevo\n"),
    };
    try journal.record(alloc, &first);
    const second = [_]tui.edit_watch.Change{
        try editChange(alloc, "a.txt", "UNO\n", "DOS\n"),
        try editChange(alloc, "gone.txt", "gone\n", null),
    };
    try journal.record(alloc, &second);
    try journal.endTurn(alloc);
    try testing.expectEqual(@as(usize, 1), journal.turns.items.len);
    try testing.expectEqual(@as(usize, 3), journal.turns.items[0].changes.len);
    try testing.expectEqualStrings("uno\n", journal.turns.items[0].changes[0].before.?);
    try testing.expectEqualStrings("DOS\n", journal.turns.items[0].changes[0].after.?);

    // Estado que dejó el agente.
    const a = try std.fmt.allocPrint(alloc, "{s}/a.txt", .{root});
    const nuevo = try std.fmt.allocPrint(alloc, "{s}/nuevo.txt", .{root});
    const gone = try std.fmt.allocPrint(alloc, "{s}/gone.txt", .{root});
    try write(a, "DOS\n");
    try write(nuevo, "nuevo\n");
    remove(gone);

    var result = (try journal.revert(alloc, root)).?;
    defer undo.freeRevertResult(alloc, &result);
    try testing.expectEqualStrings("uno\n", try read(alloc, a));
    try testing.expect(!exists(nuevo));
    try testing.expectEqualStrings("gone\n", try read(alloc, gone));
    try testing.expectEqual(@as(usize, 0), journal.turns.items.len);

    // Un cambio posterior a mano no se pisa.
    journal.beginTurn();
    const manual = [_]tui.edit_watch.Change{try editChange(alloc, "a.txt", "uno\n", "DOS\n")};
    try journal.record(alloc, &manual);
    try journal.endTurn(alloc);
    try write(a, "CAMBIADO\n");
    var changed = (try journal.revert(alloc, root)).?;
    defer undo.freeRevertResult(alloc, &changed);
    try testing.expectEqualStrings("CAMBIADO\n", try read(alloc, a));
    try testing.expectEqual(@as(undo.Action, .skipped), changed.reports[0].action);
}

fn action(alloc: std.mem.Allocator, cmd: []const u8) !std.json.Value {
    var changes: std.json.Array = std.json.Array.init(alloc);
    _ = &changes;
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "command", .{ .string = cmd });
    var extra: std.json.ObjectMap = .empty;
    var actions: std.json.Array = std.json.Array.init(alloc);
    try actions.append(.{ .object = obj });
    try extra.put(alloc, "actions", .{ .array = actions });
    var msg: std.json.ObjectMap = .empty;
    try msg.put(alloc, "role", .{ .string = "assistant" });
    try msg.put(alloc, "content", .{ .string = "" });
    try msg.put(alloc, "extra", .{ .object = extra });
    return .{ .object = msg };
}

fn final(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var msg: std.json.ObjectMap = .empty;
    try msg.put(alloc, "role", .{ .string = "assistant" });
    try msg.put(alloc, "content", .{ .string = text });
    return .{ .object = msg };
}

test "ThriftyApp /revert restaura los archivos y avisa al siguiente prompt" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpPath(alloc, &tmp);
    try write(try std.fmt.allocPrint(alloc, "{s}/a.txt", .{root}), "uno\nDOS\n");
    try write(try std.fmt.allocPrint(alloc, "{s}/gone.txt", .{root}), "gone\n");
    const replies = [_]std.json.Value{
        try action(alloc, "printf 'uno\\ndos\\n' > a.txt && printf 'n\\n' > nuevo.txt && rm gone.txt"),
        try final(alloc, "edité"),
        try final(alloc, "siguiente"),
    };
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .cwd = root,
        .tool_rows = .detailed,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = root, .timeout = 30 }) },
        .reply_values = &replies,
    });
    defer app.deinit();

    for ("edita") |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');
    for ("/revert") |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');

    const a = try std.fmt.allocPrint(alloc, "{s}/a.txt", .{root});
    const nuevo = try std.fmt.allocPrint(alloc, "{s}/nuevo.txt", .{root});
    const gone = try std.fmt.allocPrint(alloc, "{s}/gone.txt", .{root});
    try testing.expectEqualStrings("uno\nDOS\n", try read(alloc, a));
    try testing.expect(!exists(nuevo));
    try testing.expectEqualStrings("gone\n", try read(alloc, gone));
    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "restaurado") != null);
    try testing.expect(std.mem.indexOf(u8, transcript, "borrado") != null);
    try testing.expect(std.mem.indexOf(u8, transcript, "recreado") != null);

    for ("sigue") |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');
    var saw_note = false;
    for (app.messages.items) |message| {
        if (message != .object) continue;
        const role = message.object.get("role") orelse continue;
        if (role != .string or !std.mem.eql(u8, role.string, "user")) continue;
        const content = message.object.get("content").?.string;
        if (std.mem.startsWith(u8, content, "<harness_note>")) saw_note = std.mem.indexOf(u8, content, "a.txt") != null;
    }
    try testing.expect(saw_note);

    for ("/revert") |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');
    const no_more = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, no_more, "no hay edits") != null);
}
