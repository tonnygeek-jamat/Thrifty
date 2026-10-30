//! CONTRATO e2e:tui-picker-gitignore — el picker @ real respeta .gitignore.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");

const supports_pty = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const c = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
    extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
};
const o_rdwr: c_int = 0x2;
const tiocswinsz: c_int = switch (builtin.target.os.tag) {
    .macos => @bitCast(@as(u32, 0x80087467)),
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => 0,
};

const CONFIG =
    \\agent:
    \\  system_template: "You are helpful."
    \\model:
    \\  cost_tracking: ignore_errors
;

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

test "el picker @ del binario respeta .gitignore del workspace" {
    if (!supports_pty) return error.SkipZigTest;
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
    try helpers.makeDir(alloc, dir);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/.gitignore", .{dir}), "ignored-*\n");
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/build.zig", .{dir}), "");
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/ignored-generated", .{dir}), "");

    const master = c.posix_openpt(o_rdwr);
    try std.testing.expect(master >= 0);
    defer closeFd(&threaded, master);
    try std.testing.expectEqual(@as(c_int, 0), c.grantpt(master));
    try std.testing.expectEqual(@as(c_int, 0), c.unlockpt(master));
    const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
    const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    defer closeFd(&threaded, slave);
    var ws: std.posix.winsize = .{ .row = 30, .col = 110, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master, tiocswinsz, &ws);

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", "http://127.0.0.1:9/v1");
    const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake" },
        .environ_map = &env,
        .cwd = .{ .path = dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master, null);

    var captured: std.ArrayList(u8) = .empty;
    try wait(alloc, io, master, &captured, "Run /help", 10_000);
    _ = c.write(master, "@bui", 4);
    try wait(alloc, io, master, &captured, "build.zig", 10_000);
    _ = c.write(master, "\t", 1);
    try wait(alloc, io, master, &captured, "@build.zig", 10_000);
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "ignored-generated") == null);
    _ = c.write(master, "/quit\r", 6);
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(300), .awake) catch {};
    helpers.killChildDraining(alloc, io, &child, master, null);
}

fn wait(
    alloc: std.mem.Allocator,
    io: std.Io,
    master: std.posix.fd_t,
    captured: *std.ArrayList(u8),
    needle: []const u8,
    timeout_ms: i64,
) !void {
    const start = std.Io.Timestamp.now(io, .real).nanoseconds;
    while (std.Io.Timestamp.now(io, .real).nanoseconds - start < timeout_ms * std.time.ns_per_ms) {
        var fds = [_]std.posix.pollfd{.{ .fd = master, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, 50) catch break;
        if (n > 0) {
            var buf: [8192]u8 = undefined;
            const got = std.posix.read(master, &buf) catch 0;
            if (got > 0) try captured.appendSlice(alloc, buf[0..got]);
        }
        if (std.mem.indexOf(u8, captured.items, needle) != null) return;
    }
    std.debug.print("\n--- no apareció «{s}»; PTY:\n{s}\n", .{ needle, captured.items });
    return error.E2EPickerMarkerMissing;
}
