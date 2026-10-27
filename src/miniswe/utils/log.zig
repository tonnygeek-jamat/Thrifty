//! Clon de minisweagent/utils/log.py: logger "minisweagent", handler de
//! archivo con formato FileHandler y línea de consola del RichHandler.
const std = @import("std");
const fsutil = @import("../fsutil.zig");

pub const LOGGER_NAME = "minisweagent";

pub const Level = enum { debug, info, warning, err, critical };

pub fn levelName(l: Level) []const u8 {
    return switch (l) {
        .debug => "DEBUG",
        .info => "INFO",
        .warning => "WARNING",
        .err => "ERROR",
        .critical => "CRITICAL",
    };
}

var handler_path: ?[]const u8 = null;
var handler_alloc: ?std.mem.Allocator = null;
var lines: std.ArrayList(u8) = .empty;

/// Equivalente de add_file_handler (print_path=True): anuncia y registra.
pub fn addFileHandler(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    handler_alloc = alloc;
    handler_path = try alloc.dupe(u8, path);
    lines = .empty;
    try fsutil.writeFile(alloc, path, "");
    return try std.fmt.allocPrint(alloc, "Logging to '{s}'", .{path});
}

pub fn logf(level: Level, name: []const u8, comptime fmt: []const u8, args: anytype) void {
    const alloc = handler_alloc orelse return;
    const path = handler_path orelse return;
    const msg = std.fmt.allocPrint(alloc, fmt, args) catch return;
    const ts = asctime(alloc) catch return;
    const line = std.fmt.allocPrint(alloc, "{s} - {s} - {s} - {s}\n", .{
        ts, name, levelName(level), msg,
    }) catch return;
    lines.appendSlice(alloc, line) catch return;
    fsutil.writeFile(alloc, path, lines.items) catch {};
}

/// "%(asctime)s - %(name)s - %(levelname)s - %(message)s" (log.py FileHandler).
fn asctime(alloc: std.mem.Allocator) ![]const u8 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    const sec: u64 = @intCast(@max(ts.sec, 0));
    const ms: u64 = @intCast(@divTrunc(@max(ts.nsec, 0), std.time.ns_per_ms));
    const es = std.time.epoch.EpochSeconds{ .secs = sec };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2},{d:0>3}", .{
        @as(u64, yd.year),
        @as(u64, md.month.numeric()),
        @as(u64, md.day_index + 1),
        @as(u64, ds.getHoursIntoDay()),
        @as(u64, ds.getMinutesIntoHour()),
        @as(u64, ds.getSecondsIntoMinute()),
        ms,
    });
}

/// "%(name)s: %(levelname)s: %(message)s" (log.py:16, handler de consola).
pub fn consoleLine(alloc: std.mem.Allocator, name: []const u8, level: Level, msg: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}: {s}: {s}", .{ name, levelName(level), msg });
}
