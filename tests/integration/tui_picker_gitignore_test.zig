//! CONTRATO integration:tui-picker-gitignore — el picker real de ThriftyApp
//! respeta los .gitignore internos del workspace temporal.
const std = @import("std");
const testing = std.testing;
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;

test "el índice @ de la app excluye lo ignorado y mantiene el orden estable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const root = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(alloc, "{s}/src", .{root}));
    try std.Io.Dir.cwd().createDirPath(io, try std.fmt.allocPrint(alloc, "{s}/generated", .{root}));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/.gitignore", .{root}), "generated/*\n*.tmp\n");
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/build.zig", .{root}), "");
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/zeta.zig", .{root}), "");
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/noise.tmp", .{root}), "");
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/app.zig", .{root}), "");
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/src/generated.zig", .{root}), "");
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/generated/root.zig", .{root}), "");

    const app = try tui.app.ThriftyApp.init(alloc, .{ .cwd = root });
    defer app.deinit();
    app.rebuildFileIndexNow();
    try testing.expectEqual(@as(usize, 4), app.fileIndexLen());
    try testing.expectEqualStrings("build.zig", app.file_index.entries.items[0].path);
    try testing.expectEqualStrings("zeta.zig", app.file_index.entries.items[1].path);
    try testing.expectEqualStrings("src/app.zig", app.file_index.entries.items[2].path);
    try testing.expectEqualStrings("src/generated.zig", app.file_index.entries.items[3].path);
}
