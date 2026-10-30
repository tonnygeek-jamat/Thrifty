//! CONTRATO e2e:tui-doc-cap — el BINARIO sobrevive a una conversación que
//! pasa el tope de bytes del documento (256 KiB).
//!
//! `zig-out/bin/mini-tui` en una PTY contra un servidor falso que contesta
//! ~40 KiB por turno. Antes del arreglo, al pasar el tope el binario moría
//! con "panic: start index N is larger than end index M" (emitInlineAppend)
//! y antes de eso pintaba pedazos de escapes ANSI. Cada respuesta debe
//! aparecer en la terminal, completa y una sola vez, y el proceso seguir vivo.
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

const paragraphs: usize = 130;
const turns: usize = 8;

const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port = int(sys.argv[1])
    \\turn = [0]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        turn[0] += 1
    \\        t = turn[0]
    \\        paras = ["r%02d-p%03d %s" % (t, i, "palabra " * 36) for i in range(130)]
    \\        content = "\n\n".join(paras) + "\n\nFIN-r%02d" % t
    \\        resp = {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": {"role": "assistant", "content": content}, "finish_reason": "stop"}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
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
    var buf: [65536]u8 = undefined;
    const got = std.posix.read(master, &buf) catch 0;
    if (got > 0) try captured.appendSlice(alloc, buf[0..got]);
}

fn waitFor(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), marker: []const u8) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < 60_000) {
        if (std.mem.indexOf(u8, captured.items, marker) != null) return;
        if (std.mem.indexOf(u8, captured.items, "panic:") != null) break;
        try pump(alloc, master, captured, 50);
    }
    const tail = captured.items[captured.items.len -| 4000..];
    std.debug.print("\n--- nunca apareció «{s}»; final del pintado:\n{s}\n", .{ marker, tail });
    return error.MarkerNotShown;
}

/// Los marcadores "rTT-pPPP " en el orden en que aparecen (una pasada).
fn paragraphMarkers(alloc: std.mem.Allocator, wire: []const u8) ![]const [2]usize {
    var out: std.ArrayList([2]usize) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, wire, i, "-p")) |at| {
        i = at + 2;
        if (at < 3 or at + 6 > wire.len or wire[at - 3] != 'r' or wire[at + 5] != ' ') continue;
        const t = std.fmt.parseInt(usize, wire[at - 2 .. at], 10) catch continue;
        const p = std.fmt.parseInt(usize, wire[at + 2 .. at + 5], 10) catch continue;
        try out.append(alloc, .{ t, p });
    }
    return out.items;
}

test "e2e: el binario pasa el tope del documento sin panic ni líneas perdidas" {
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_big.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "18822" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = "http://127.0.0.1:18822";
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
    // Al terminar nadie lee la PTY: el binario se queda en write() con el
    // buffer lleno y el SIGTERM de child.kill no lo saca de ahí. SIGKILL
    // primero (los defer corren al revés); child.kill solo lo cosecha.
    defer if (child.id) |pid| std.posix.kill(pid, .KILL) catch {};

    var captured: std.ArrayList(u8) = .empty;
    try waitFor(alloc, io, master, &captured, "/help");
    var t: usize = 1;
    while (t <= turns) : (t += 1) {
        const prompt = try std.fmt.allocPrint(alloc, "turno {d}\r", .{t});
        _ = c.write(master, prompt.ptr, prompt.len);
        try waitFor(alloc, io, master, &captured, try std.fmt.allocPrint(alloc, "FIN-r{d:0>2}", .{t}));
    }
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "panic:") == null);

    // Cada párrafo llegó a la terminal una vez y en orden.
    const seen = try paragraphMarkers(alloc, captured.items);
    try std.testing.expectEqual(turns * paragraphs, seen.len);
    for (seen, 0..) |m, k| {
        try std.testing.expectEqual(k / paragraphs + 1, m[0]);
        try std.testing.expectEqual(k % paragraphs, m[1]);
    }
}
