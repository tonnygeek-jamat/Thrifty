//! CONTRATO integration:session-prune — poda sobre SQLite real, con candados.
const std = @import("std");
const testing = std.testing;
const miniswe = @import("miniswe");
const history = miniswe.tui.session_history;

test "prune salta la sesión abierta y la borra cuando se libera" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    const now: i64 = 1_793_000_000_000;
    {
        var store = try history.Store.open(alloc, dir);
        defer store.close(alloc);
        for ([_][]const u8{ "aaa12345", "bbb12345", "ccc12345" }) |id| {
            try store.write(.{
                .meta = .{
                    .id = id,
                    .cwd = "/project",
                    .model = "fake",
                    .created_at_ms = now,
                    .updated_at_ms = now,
                    .message_count = 1,
                    .user_turns = 1,
                },
                .create = true,
                .from = 0,
                .roles = &.{"user"},
                .bodies = &.{"{\"role\":\"user\",\"content\":\"x\"}"},
            });
        }
    }

    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);
    var lock = (try history.tryLock(alloc, dir, "ccc12345")).?;
    const locked = try store.prune(alloc, .{ .cwd = "/project", .keep = 0, .now_ms = now });
    try testing.expectEqual(@as(usize, 2), locked.removed);
    try testing.expectEqual(@as(usize, 1), locked.skipped_locked);
    lock.release();
    const final = try store.prune(alloc, .{ .cwd = "/project", .keep = 0, .now_ms = now });
    try testing.expectEqual(@as(usize, 1), final.removed);
    try testing.expectEqual(@as(usize, 0), final.skipped_locked);
    try testing.expectEqual(@as(usize, 0), try store.count("/project"));
}
