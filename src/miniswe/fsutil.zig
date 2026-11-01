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

/// Agrega `data` al final de `path` (lo crea con 0600). Si el archivo pasa
/// de `max_bytes`, el actual se renombra a `<path>.1` y se empieza otro.
pub fn appendFile(alloc: std.mem.Allocator, path: []const u8, data: []const u8, max_bytes: u64) !void {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |d| cwd.createDirPath(io, d) catch {};
    if (cwd.statFile(io, path, .{})) |st| {
        if (st.size > max_bytes) {
            const old = try std.fmt.allocPrint(alloc, "{s}.1", .{path});
            defer alloc.free(old);
            cwd.rename(path, cwd, old, io) catch {};
        }
    } else |_| {}
    var f = try cwd.createFile(io, path, .{ .truncate = false, .permissions = .fromMode(0o600) });
    defer f.close(io);
    const st = try f.stat(io);
    try f.writePositionalAll(io, data, st.size);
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
