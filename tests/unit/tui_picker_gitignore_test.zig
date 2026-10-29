//! CONTRATO unit:tui-picker-gitignore — walk BFS, .gitignore y tope estable.
const std = @import("std");
const testing = std.testing;
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const walk = tui.workspace_walk;

test "workspace walk: orden BFS, .gitignore interno, negaciones y tope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(alloc, "{s}/src/deep", .{root}));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/.gitignore", .{root}), .data =
        \\*.log
        \\tmp/
        \\*.dev
        \\!keep.dev
        \\
    });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/zeta.zig", .{root}), .data = "" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/build.zig", .{root}), .data = "" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/alpha.zig", .{root}), .data = "" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/noise.log", .{root}), .data = "" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/keep.dev", .{root}), .data = "" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/drop.dev", .{root}), .data = "" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/src/app.zig", .{root}), .data = "" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/src/deep/hidden.zig", .{root}), .data = "" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(alloc, "{s}/tmp", .{root}));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/tmp/inside.zig", .{root}), .data = "" });

    const result = try walk.walk(alloc, root, 100);
    defer walk.freeResult(alloc, result);
    const expected = [_][]const u8{ "alpha.zig", "build.zig", "keep.dev", "zeta.zig", "src/app.zig", "src/deep/hidden.zig" };
    try testing.expectEqual(expected.len, result.paths.len);
    for (expected, result.paths) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expect(!result.truncated);

    const capped = try walk.walk(alloc, root, 4);
    defer walk.freeResult(alloc, capped);
    try testing.expectEqual(@as(usize, 4), capped.paths.len);
    try testing.expect(capped.truncated);
}

test "picker @: el índice de la app usa el mismo walk respetando ignores" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/.gitignore", .{root}), .data = "ignored-*\n" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/build.zig", .{root}), .data = "" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/zeta.zig", .{root}), .data = "" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/ignored-1", .{root}), .data = "" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(alloc, "{s}/ignored-2", .{root}), .data = "" });

    const app = try tui.app.ThriftyApp.init(alloc, .{ .cwd = root });
    defer app.deinit();
    app.rebuildFileIndexNow();
    try testing.expectEqual(@as(usize, 2), app.fileIndexLen());
    for ("@bui") |byte| try app.ingestByte(byte);
    try testing.expectEqual(@as(usize, 1), app.file_picker.results.items.len);
    try testing.expectEqualStrings("build.zig", app.file_picker.results.items[0].path);
}
