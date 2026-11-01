//! CONTRATO e2e:stream-abort — Esc con la respuesta en streaming a medias en
//! el BINARIO (PLAN_PARIDAD_CACHE_DSH §5 B1).
//!
//! `zig-out/bin/mini-tui` en un PTY, con la vista previa del razonamiento
//! encendida (default), contra un servidor falso que manda el head SSE y el
//! primer pedazo y se cuelga 30 s. Con el pedazo ya pintado, Esc cierra el
//! turno con «■ Cancelled» sin panic; el turno siguiente responde y `/q`
//! sale con 0. Antes: «panic: attempt to use null value» (httpclient).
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
    \\import http.server, json, sys, time
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\def text_of(m):
    \\    c = m.get("content")
    \\    if isinstance(c, list):
    \\        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    \\    return c or ""
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def chunk(self, data):
    \\        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n"); self.wfile.flush()
    \\    def delta(self, d, finish=None):
    \\        ev = {"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake",
    \\              "choices": [{"index": 0, "delta": d, "finish_reason": finish}]}
    \\        self.chunk(("data: " + json.dumps(ev) + "\n\n").encode())
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\n")
    \\        lt = text_of(body["messages"][-1])
    \\        try:
    \\            self.send_response(200)
    \\            self.send_header("Content-Type", "text/event-stream")
    \\            self.send_header("Transfer-Encoding", "chunked")
    \\            self.end_headers()
    \\            if "CUELGA" in lt:
    \\                self.delta({"role": "assistant", "reasoning_content": "PRIMER-PEDAZO del razonamiento"})
    \\                time.sleep(30)
    \\                return
    \\            self.delta({"role": "assistant", "content": "FIN-NORMAL"})
    \\            self.delta({}, "stop")
    \\            ev = {"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake", "choices": [],
    \\                  "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\            self.chunk(("data: " + json.dumps(ev) + "\n\n").encode())
    \\            self.chunk(b"data: [DONE]\n\n")
    \\            self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
    \\        except OSError:
    \\            pass
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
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

/// Espera `marker` en lo capturado DESPUÉS de `from`.
fn waitForAfter(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), from: usize, marker: []const u8) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < 30_000) {
        if (std.mem.indexOfPos(u8, captured.items, @min(from, captured.items.len), marker) != null) return;
        if (std.mem.indexOf(u8, captured.items, "panic:") != null) break;
        try pump(alloc, master, captured, 50);
    }
    const tail = captured.items[captured.items.len -| 4000..];
    std.debug.print("\n--- nunca apareció «{s}»; final del pintado:\n{s}\n", .{ marker, tail });
    return error.MarkerNotShown;
}

fn send(master: std.posix.fd_t, bytes: []const u8) void {
    _ = c.write(master, bytes.ptr, bytes.len);
}

const Pty = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,

    fn open() !Pty {
        const master = c.posix_openpt(o_rdwr);
        if (master < 0) return error.OpenPtFailed;
        if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.PtyFailed;
        const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        var size: std.posix.winsize = .{ .row = 40, .col = 110, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(master, tiocswinsz, &size);
        return .{ .master = master, .slave = slave };
    }
};

/// "/q" + enter y espera la salida limpia del binario.
fn quit(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), child: *std.process.Child, exited: *bool) !void {
    send(master, "/q");
    try waitForAfter(alloc, io, master, captured, 0, "/quit");
    send(master, "\r");
    const pid = child.id.?;
    const started = nowMs(io);
    var status: c_int = 0;
    while (nowMs(io) - started < 15_000) {
        try pump(alloc, master, captured, 20);
        if (std.c.waitpid(pid, &status, 1) == pid) {
            exited.* = true;
            break;
        }
    }
    if (!exited.*) {
        const tail = captured.items[captured.items.len -| 4000..];
        std.debug.print("\n--- /q no cerró el binario; final del pintado:\n{s}\n", .{tail});
        return error.DidNotExit;
    }
    try std.testing.expectEqual(@as(c_int, 0), status);
}

const config_yaml =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
    \\model:
    \\  cost_tracking: ignore_errors
    \\
;

test "e2e: Esc con el stream a medias no hace panic y la sesión sigue" {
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
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), config_yaml);
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_stream_abort.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    const base = "http://127.0.0.1:21721";
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "21721", log },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, base ++ "/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);

    const pty = try Pty.open();
    defer closeFd(&threaded, pty.master);
    defer closeFd(&threaded, pty.slave);
    const slave_file = std.Io.File{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    var child = try std.process.spawn(io, .{
        .argv = &.{ try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo}), "--model", "openai/fake" },
        .environ_map = &env,
        .cwd = .{ .path = dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    var exited = false;
    var captured: std.ArrayList(u8) = .empty;
    defer if (!exited) helpers.killChildDraining(alloc, io, &child, pty.master, null);
    try waitForAfter(alloc, io, pty.master, &captured, 0, "Run /help for commands");

    var at = captured.items.len;
    send(pty.master, "CUELGA a mitad\r");
    try waitForAfter(alloc, io, pty.master, &captured, at, "PRIMER-PEDAZO");
    const started = nowMs(io);
    send(pty.master, "\x1b");
    try waitForAfter(alloc, io, pty.master, &captured, at, "Cancelled");
    try std.testing.expect(nowMs(io) - started < 8_000);
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "panic:") == null);

    at = captured.items.len;
    send(pty.master, "hola de nuevo\r");
    try waitForAfter(alloc, io, pty.master, &captured, at, "FIN-NORMAL");
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "panic:") == null);

    try quit(alloc, io, pty.master, &captured, &child, &exited);
}
