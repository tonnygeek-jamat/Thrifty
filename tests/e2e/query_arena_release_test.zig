//! CONTRATO e2e:query-arena-release — el binario libera las arenas por query.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");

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
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port=int(sys.argv[1])
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self,*a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length","2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body=json.loads(self.rfile.read(int(self.headers.get("Content-Length",0))))
    \\        text=body["messages"][-1].get("content") or ""
    \\        if "TOOL" in text:
    \\            args=json.dumps({"command":"echo arena-e2e"})
    \\            msg={"role":"assistant","content":None,"tool_calls":[{"id":"c1","type":"function",
    \\              "function":{"name":"bash","arguments":args}}]}
    \\            finish="tool_calls"
    \\        else:
    \\            msg,finish={"role":"assistant","content":"FIN-ARENA"},"stop"
    \\        resp={"id":"x","object":"chat.completion","created":0,"model":"fake",
    \\          "choices":[{"index":0,"message":msg,"finish_reason":finish}],
    \\          "usage":{"prompt_tokens":10,"completion_tokens":5}}
    \\        data=json.dumps(resp).encode(); self.send_response(200)
    \\        self.send_header("Content-Type","application/json"); self.send_header("Content-Length",str(len(data)))
    \\        self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1",port),H).serve_forever()
;

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

fn wait(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), needle: []const u8) !void {
    const start = std.Io.Timestamp.now(io, .real).nanoseconds;
    while (std.Io.Timestamp.now(io, .real).nanoseconds - start < 20_000 * std.time.ns_per_ms) {
        var fds = [_]std.posix.pollfd{.{ .fd = master, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, 50) catch break;
        if (n > 0) {
            var buf: [8192]u8 = undefined;
            const got = std.posix.read(master, &buf) catch 0;
            if (got > 0) try captured.appendSlice(alloc, buf[0..got]);
        }
        if (std.mem.indexOf(u8, captured.items, needle) != null) return;
    }
    std.debug.print("\n--- no apareció «{s}»: {s}\n", .{ needle, captured.items });
    return error.E2EArenaMarkerMissing;
}

test "el binario muestra cero arenas vivas tras query y comando" {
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "20873" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, "http://127.0.0.1:20873/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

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
    try env.put("OPENAI_API_BASE", "http://127.0.0.1:20873/v1");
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

    var captured: std.ArrayList(u8) = .empty;
    try wait(alloc, io, master, &captured, "Run /help");
    _ = c.write(master, "TOOL\r", 5);
    try wait(alloc, io, master, &captured, "FIN-ARENA");
    _ = c.write(master, "/usage\r", 7);
    try wait(alloc, io, master, &captured, "arenas 0/");
    if (child.id) |pid| std.posix.kill(pid, .KILL) catch {};
    _ = child.wait(io) catch {};
}
