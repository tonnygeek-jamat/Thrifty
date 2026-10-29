//! Filesystem vía std.Io (Zig 0.17), igual que los helpers de los tests.
const std = @import("std");

pub fn fileExists(alloc: std.mem.Allocator, path: []const u8) bool {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 26));
}

pub fn writeFile(alloc: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

pub fn makeDirPath(alloc: std.mem.Allocator, path: []const u8) !void {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, path);
}

pub fn deleteFile(alloc: std.mem.Allocator, path: []const u8) !void {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try std.Io.Dir.cwd().deleteFile(io, path);
}

pub fn getCwd(alloc: std.mem.Allocator) ![]u8 {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    return std.process.currentPathAlloc(io, alloc);
}

pub fn nowF64() f64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
}

pub fn randomBytes(buf: []u8) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    threaded.io().random(buf);
}

pub fn randomU32() u32 {
    var buf: [4]u8 = undefined;
    randomBytes(&buf);
    return std.mem.readInt(u32, &buf, .little);
}
