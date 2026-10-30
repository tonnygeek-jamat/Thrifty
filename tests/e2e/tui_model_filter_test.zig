//! CONTRATO e2e:tui-model-filter — /model se filtra tecleando en el BINARIO.
//!
//! `zig-out/bin/mini-tui` en una PTY: /model, se teclea "glm 5.3 flashx",
//! enter, el effort se filtra con "hi", enter, y el turno siguiente llega al
//! servidor falso (por la ruta z.ai, redirigida con ZAI_API_BASE) con ese
//! modelo y ese effort. La fábrica de modelos es la real del binario.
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

const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\n")
    \\        resp = {"id": "x", "object": "chat.completion", "created": 0, "model": body.get("model"),
    \\                "choices": [{"index": 0, "message": {"role": "assistant", "content": "OK-" + body.get("model", "")}, "finish_reason": "stop"}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 8
    \\model:
    \\  cost_tracking: ignore_errors
;

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

fn pump(alloc: std.mem.Allocator, master: std.posix.fd_t, captured: *std.ArrayList(u8), wait_ms: i32) !void {
    var fds = [_]std.posix.pollfd{.{ .fd = master, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = std.posix.poll(&fds, wait_ms) catch return;
    if (n == 0) return;
    var buf: [8192]u8 = undefined;
    const got = std.posix.read(master, &buf) catch 0;
    if (got > 0) try captured.appendSlice(alloc, buf[0..got]);
}

fn waitFor(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), marker: []const u8) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < 30_000) {
        if (std.mem.indexOf(u8, captured.items, marker) != null) return;
        try pump(alloc, master, captured, 50);
    }
    std.debug.print("\n--- nunca apareció «{s}»; pintado:\n{s}\n", .{ marker, captured.items });
    return error.MarkerNotShown;
}

/// Deja que el binario pinte el frame después de una tecla.
fn settle(alloc: std.mem.Allocator, master: std.posix.fd_t, captured: *std.ArrayList(u8)) !void {
    var spins: usize = 0;
    while (spins < 8) : (spins += 1) try pump(alloc, master, captured, 40);
}

test "e2e: /model filtrado tecleando elige modelo y effort, y el request los lleva" {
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_models.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "18814", log },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = "http://127.0.0.1:18814";
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, base ++ "/ok", .{})) |r| {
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
    var ws: std.posix.winsize = .{ .row = 40, .col = 110, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master, tiocswinsz, &ws);

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);
    try env.put("ZAI_API_BASE", base);
    try env.put("GLM_API_KEY", "fake-key");

    const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake-inicial" },
        .environ_map = &env,
        .cwd = .{ .path = dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master, null);

    var captured: std.ArrayList(u8) = .empty;
    try waitFor(alloc, io, master, &captured, "/help");
    for ([_][]const u8{ "/model\r", "glm 5.3 flashx", "\r", "hi", "\r" }) |keys| {
        _ = c.write(master, keys.ptr, keys.len);
        try settle(alloc, master, &captured);
    }
    const prompt = "hola\r";
    _ = c.write(master, prompt.ptr, prompt.len);
    try waitFor(alloc, io, master, &captured, "OK-glm-5.3-flashx");

    const raw = try helpers.readFileAlloc(alloc, log);
    const last = std.mem.trimEnd(u8, raw, "\n");
    const line = if (std.mem.lastIndexOfScalar(u8, last, '\n')) |at| last[at + 1 ..] else last;
    const body = try helpers.parseJson(alloc, line);
    try std.testing.expectEqualStrings("glm-5.3-flashx", helpers.str(body.object.get("model").?));
    try std.testing.expectEqualStrings("high", helpers.str(body.object.get("reasoning_effort").?));
}
