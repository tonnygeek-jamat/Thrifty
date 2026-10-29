//! CONTRATO e2e:session-prune — rm y prune del CLI real, sin abrir la TUI.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const history = miniswe.tui.session_history;

fn meta(id: []const u8, cwd: []const u8, updated: i64) history.Meta {
    return .{
        .id = id,
        .cwd = cwd,
        .title = "prune",
        .model = "fake",
        .created_at_ms = updated,
        .updated_at_ms = updated,
        .message_count = 1,
        .user_turns = 1,
    };
}

fn add(store: *history.Store, id: []const u8, cwd: []const u8, updated: i64) !void {
    try store.write(.{
        .meta = meta(id, cwd, updated),
        .create = true,
        .from = 0,
        .roles = &.{"user"},
        .bodies = &.{"{\"role\":\"user\",\"content\":\"x\"}"},
    });
}

const Ran = struct { code: u8, stdout: []const u8, stderr: []const u8 };

fn runIn(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, cwd: []const u8, argv: []const []const u8, env: *helpers.EnvMap) !Ran {
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_f = try tmp.dir.createFile(io, "out.txt", .{});
    const err_f = try tmp.dir.createFile(io, "err.txt", .{});
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .{ .file = out_f },
        .stderr = .{ .file = err_f },
    });
    const term = try child.wait(io);
    out_f.close(io);
    err_f.close(io);
    return .{
        .code = switch (term) {
            .exited => |code| code,
            else => 255,
        },
        .stdout = try tmp.dir.readFileAlloc(io, "out.txt", alloc, .limited(1 << 20)),
        .stderr = try tmp.dir.readFileAlloc(io, "err.txt", alloc, .limited(1 << 20)),
    };
}

test "el binario real borra y poda sesiones sin abrir la TUI" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const home = try std.fmt.allocPrint(alloc, "{s}/home", .{dir});
    const proj = try std.fmt.allocPrint(alloc, "{s}/proj", .{dir});
    const sessions = try std.fmt.allocPrint(alloc, "{s}/.thrifty/sessions", .{home});
    try helpers.makeDir(alloc, proj);
    try helpers.makeDir(alloc, sessions);

    const now: i64 = 1_793_000_000_000;
    const day: i64 = std.time.ms_per_day;
    {
        var store = try history.Store.open(alloc, sessions);
        defer store.close(alloc);
        try add(&store, "rm123456", proj, now - day);
        try add(&store, "old12345", proj, now - day * 40);
        try add(&store, "new12345", proj, now);
    }

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", home);
    try env.put("THRIFTY_SESSIONS_DIR", sessions);
    try env.put("MSWEA_CONFIGURED", "true");
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});

    const removed = try runIn(alloc, &threaded, proj, &.{ bin, "sessions", "rm", "rm12" }, &env);
    try std.testing.expectEqual(@as(u8, 0), removed.code);
    try std.testing.expect(std.mem.indexOf(u8, removed.stdout, "Sesión rm123456 borrada") != null);

    const dry = try runIn(alloc, &threaded, proj, &.{ bin, "sessions", "prune", "--days", "30", "--keep", "1", "--dry-run" }, &env);
    try std.testing.expectEqual(@as(u8, 0), dry.code);
    try std.testing.expect(std.mem.indexOf(u8, dry.stdout, "2 consideradas, 1 a borrar") != null);

    const prune = try runIn(alloc, &threaded, proj, &.{ bin, "sessions", "prune", "--days", "30", "--keep", "1" }, &env);
    try std.testing.expectEqual(@as(u8, 0), prune.code);
    try std.testing.expect(std.mem.indexOf(u8, prune.stdout, "1 borradas") != null);

    var store = try history.Store.open(alloc, sessions);
    defer store.close(alloc);
    try std.testing.expectEqual(@as(usize, 1), try store.count(proj));
    var kept = (try store.loadMeta(alloc, "new12345")).?;
    defer kept.deinit(alloc);
    const bad = try runIn(alloc, &threaded, proj, &.{ bin, "sessions", "prune" }, &env);
    try std.testing.expectEqual(@as(u8, 2), bad.code);
    try std.testing.expect(std.mem.indexOf(u8, bad.stderr, "--days") != null);
}
