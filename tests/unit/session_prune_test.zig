//! CONTRATO unit:session-prune — borrado y poda segura del historial.
const std = @import("std");
const testing = std.testing;
const miniswe = @import("miniswe");
const history = miniswe.tui.session_history;

fn tmpDir(alloc: std.mem.Allocator) ![]u8 {
    var raw: [4]u8 = undefined;
    std.c.arc4random_buf(&raw, raw.len);
    return std.fmt.allocPrint(alloc, ".zig-cache/tmp/session-prune-{x}", .{&raw});
}

fn meta(id: []const u8, cwd: []const u8, updated: i64) history.Meta {
    return .{
        .id = id,
        .cwd = cwd,
        .title = "titulo",
        .model = "fake",
        .effort = "auto",
        .created_at_ms = updated - 1,
        .updated_at_ms = updated,
        .message_count = 2,
        .user_turns = 1,
    };
}

fn add(store: *history.Store, id: []const u8, cwd: []const u8, updated: i64) !void {
    try store.write(.{
        .meta = meta(id, cwd, updated),
        .create = true,
        .from = 0,
        .roles = &.{ "user", "assistant" },
        .bodies = &.{ "\"hola\"", "\"listo\"" },
    });
}

test "prune conserva las recientes, respeta scope y dry-run" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc);
    defer alloc.free(dir);
    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);

    const day: i64 = 24 * 60 * 60 * 1000;
    const now: i64 = 1_793_000_000_000;
    try add(&store, "old12345", "/w", now - day * 40);
    try add(&store, "mid12345", "/w", now - day * 10);
    try add(&store, "new12345", "/w", now);
    try add(&store, "oth12345", "/otro", now - day * 40);

    const dry = try store.prune(alloc, .{
        .cwd = "/w",
        .older_than_days = 30,
        .keep = 1,
        .dry_run = true,
        .now_ms = now,
    });
    try testing.expectEqual(@as(usize, 3), dry.considered);
    try testing.expectEqual(@as(usize, 1), dry.removed);
    var old = (try store.load(alloc, "old12345")).?;
    defer old.deinit(alloc);

    const report = try store.prune(alloc, .{
        .cwd = "/w",
        .older_than_days = 30,
        .keep = 1,
        .now_ms = now,
    });
    try testing.expectEqual(@as(usize, 1), report.removed);
    try testing.expect((try store.load(alloc, "old12345")) == null);
    var mid = (try store.load(alloc, "mid12345")).?;
    defer mid.deinit(alloc);
    var new = (try store.load(alloc, "new12345")).?;
    defer new.deinit(alloc);
    var other = (try store.load(alloc, "oth12345")).?;
    defer other.deinit(alloc);
    try testing.expectError(error.PruneCriteriaRequired, store.prune(alloc, .{ .cwd = "/w" }));
}

test "rm borra la sesión en cascada y su candado; respeta sesiones abiertas" {
    const alloc = testing.allocator;
    const dir = try tmpDir(alloc);
    defer alloc.free(dir);
    var store = try history.Store.open(alloc, dir);
    defer store.close(alloc);
    try add(&store, "rm123456", "/w", 10);
    try add(&store, "live1234", "/w", 20);

    var lock = (try history.tryLock(alloc, dir, "live1234")).?;
    try testing.expectError(error.SessionLocked, store.remove(alloc, "live1234"));
    var live = (try store.load(alloc, "live1234")).?;
    defer live.deinit(alloc);
    lock.release();

    try store.remove(alloc, "rm123456");
    try testing.expect((try store.load(alloc, "rm123456")) == null);
    var stmt = try store.db.prepare("SELECT count(*) FROM messages WHERE session_id='rm123456'");
    defer stmt.deinit();
    try testing.expect(try stmt.step());
    try testing.expectEqual(@as(i64, 0), stmt.columnInt(0));

    const lock_path = try std.fs.path.join(alloc, &.{ dir, "locks", "rm123456.lock" });
    defer alloc.free(lock_path);
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    std.Io.Dir.cwd().access(threaded.io(), lock_path, .{}) catch return;
    return error.LockFileWasNotRemoved;
}
