//! CONTRATO e2e:tui-latency — lo que cuesta el BINARIO entre una respuesta
//! del modelo y el request siguiente.
//!
//! `zig-out/bin/mini-tui` en un PTY, con la vista previa del razonamiento
//! (requests en streaming), contra un servidor falso que responde al
//! instante y registra cuándo mandó cada respuesta y cuándo llegó el
//! request siguiente:
//! - seis pasos de `true` suman muy poco hueco del arnés: una espera fija
//!   de 120 ms por query ponía un piso de 6 × 120 = 720 ms;
//! - los siete requests del turno van por UNA conexión (pool keep-alive) y
//!   `THRIFTY_HTTP_KEEPALIVE=0` vuelve a una por llamada.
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

/// El mismo servidor del contrato de integración: `true` hasta juntar
/// <pasos> resultados, luego la final; SSE si el request pide stream; el
/// log guarda llegada, salida y puerto del cliente de cada request.
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port, log, steps = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        t_arrive = time.time()
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        done = sum(1 for m in body["messages"] if m.get("role") == "tool")
    \\        if done < steps:
    \\            call = {"id": "c%d" % done, "type": "function",
    \\                    "function": {"name": "bash", "arguments": json.dumps({"command": "true"})}}
    \\            msg, finish = {"role": "assistant", "content": "", "tool_calls": [call]}, "tool_calls"
    \\        else:
    \\            msg, finish = {"role": "assistant", "content": "listo-latencia"}, "stop"
    \\        usage = {"prompt_tokens": 10, "completion_tokens": 5}
    \\        if body.get("stream"):
    \\            delta = dict(msg)
    \\            if "tool_calls" in delta:
    \\                delta["tool_calls"] = [dict(c, index=i) for i, c in enumerate(delta["tool_calls"])]
    \\            events = [{"choices": [{"index": 0, "delta": delta, "finish_reason": None}]},
    \\                      {"choices": [{"index": 0, "delta": {}, "finish_reason": finish}], "usage": usage}]
    \\            data = b"".join(b"data: " + json.dumps(e).encode() + b"\n\n" for e in events) + b"data: [DONE]\n\n"
    \\            ctype = "text/event-stream"
    \\        else:
    \\            data = json.dumps({"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": finish}], "usage": usage}).encode()
    \\            ctype = "application/json"
    \\        self.send_response(200); self.send_header("Content-Type", ctype)
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers()
    \\        self.wfile.write(data); self.wfile.flush()
    \\        with open(log, "a") as f:
    \\            f.write(json.dumps({"t_arrive": t_arrive, "t_sent": time.time(), "conn": self.client_address[1], "tools": done, "stream": bool(body.get("stream"))}) + "\n")
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

fn sleepMs(ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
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

const config =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
    \\  show_thinking: true
    \\model:
    \\  cost_tracking: ignore_errors
    \\
;

const Workspace = struct {
    repo: []const u8,
    dir: []const u8,
    log: []const u8,
    base: []const u8,
};

fn workspace(alloc: std.mem.Allocator, io: std.Io, sub_path: []const u8, port: []const u8) !*Workspace {
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, sub_path });
    try helpers.makeDir(alloc, dir);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), config);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/srv_latency.py", .{dir}), SERVER_SCRIPT);
    const ws = try alloc.create(Workspace);
    ws.* = .{
        .repo = repo,
        .dir = dir,
        .log = try std.fmt.allocPrint(alloc, "{s}/requests.log", .{dir}),
        .base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port}),
    };
    return ws;
}

fn startServer(alloc: std.mem.Allocator, io: std.Io, ws: *Workspace, port: []const u8, steps: []const u8) !std.process.Child {
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_latency.py", .{ws.dir});
    const server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port, ws.log, steps },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{ws.base}), .{})) |r| {
            ready = r.status == 200;
        } else |_| sleepMs(50);
    }
    if (!ready) return error.ServerNotReady;
    return server;
}

fn baseEnv(alloc: std.mem.Allocator, ws: *Workspace) !helpers.EnvMap {
    var env = try helpers.processEnv(alloc);
    _ = env.swapRemove("THRIFTY_HTTP_KEEPALIVE");
    try env.put("HOME", ws.dir);
    try env.put("MSWEA_CONFIG_DIR", ws.dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", ws.dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", ws.base);
    return env;
}

const Hit = struct { t_arrive: f64, t_sent: f64, conn: i64, stream: bool };

fn numberOf(v: std.json.Value) f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}

fn hits(alloc: std.mem.Allocator, ws: *Workspace) ![]Hit {
    const raw = try helpers.readFileAlloc(alloc, ws.log);
    var out: std.ArrayList(Hit) = .empty;
    var it = std.mem.tokenizeScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const o = (try helpers.parseJson(alloc, line)).object;
        try out.append(alloc, .{
            .t_arrive = numberOf(o.get("t_arrive").?),
            .t_sent = numberOf(o.get("t_sent").?),
            .conn = o.get("conn").?.integer,
            .stream = o.get("stream").?.bool,
        });
    }
    return out.items;
}

/// Un turno de `steps` pasos en el binario; devuelve lo que vio el servidor.
fn runTurn(alloc: std.mem.Allocator, io: std.Io, threaded: *std.Io.Threaded, sub_path: []const u8, port: []const u8, steps: []const u8, keepalive_env: ?[]const u8) ![]Hit {
    const ws = try workspace(alloc, io, sub_path, port);
    var server = try startServer(alloc, io, ws, port, steps);
    defer server.kill(io);
    var env = try baseEnv(alloc, ws);
    if (keepalive_env) |v| try env.put("THRIFTY_HTTP_KEEPALIVE", v);

    const pty = try Pty.open();
    defer closeFd(threaded, pty.master);
    defer closeFd(threaded, pty.slave);
    const slave_file = std.Io.File{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    var child = try std.process.spawn(io, .{
        .argv = &.{ try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{ws.repo}), "--model", "openai/fake" },
        .environ_map = &env,
        .cwd = .{ .path = ws.dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    var exited = false;
    var captured: std.ArrayList(u8) = .empty;
    defer if (!exited) helpers.killChildDraining(alloc, io, &child, pty.master, null);
    try waitForAfter(alloc, io, pty.master, &captured, 0, "Run /help for commands");

    const at = captured.items.len;
    send(pty.master, "seis pasos\r");
    try waitForAfter(alloc, io, pty.master, &captured, at, "listo-latencia");
    try quit(alloc, io, pty.master, &captured, &child, &exited);
    return hits(alloc, ws);
}

test "e2e: seis pasos instantáneos no suman una espera fija por respuesta del modelo" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const hs = try runTurn(alloc, io, &threaded, tmp.sub_path[0..], "20981", "6", null);
    try std.testing.expectEqual(@as(usize, 7), hs.len);
    // La vista previa del razonamiento va en streaming: es el camino real.
    for (hs) |h| try std.testing.expect(h.stream);
    var gap: f64 = 0;
    for (hs[0 .. hs.len - 1], hs[1..]) |a, b| gap += (b.t_arrive - a.t_sent) * 1000.0;
    if (gap >= 450) std.debug.print("\nhuecos del binario en 6 pasos: {d:.0} ms\n", .{gap});
    try std.testing.expect(gap < 450);
}

fn distinctConns(hs: []const Hit) usize {
    var n: usize = 0;
    for (hs, 0..) |h, i| {
        const seen_before = for (hs[0..i]) |prev| {
            if (prev.conn == h.conn) break true;
        } else false;
        if (!seen_before) n += 1;
    }
    return n;
}

fn turnConns(port: []const u8, keepalive_env: ?[]const u8) !usize {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const hs = try runTurn(alloc, io, &threaded, tmp.sub_path[0..], port, "6", keepalive_env);
    try std.testing.expectEqual(@as(usize, 7), hs.len);
    return distinctConns(hs);
}

test "e2e: los siete requests del turno van por una sola conexión" {
    if (!supports_pty) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 1), try turnConns("20984", null));
}

test "e2e: THRIFTY_HTTP_KEEPALIVE=0 vuelve a una conexión por llamada" {
    if (!supports_pty) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 7), try turnConns("20985", "0"));
}
