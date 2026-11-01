//! CONTRATO e2e:tui-thinking — razonamiento en vivo en el BINARIO.
//!
//! `zig-out/bin/mini-tui` en un PTY contra un servidor falso que responde en
//! SSE (con pausas) cuando el request lo pide:
//! - por defecto el request pide streaming y la cola del razonamiento se
//!   pinta bajo «• Thinking» ANTES de la respuesta; la tool call llega en
//!   fragmentos y corre;
//! - `/thinking` desde el menú la apaga en caliente: el turno siguiente va
//!   sin streaming y nada del razonamiento se pinta;
//! - `agent.show_thinking: false` en el yaml la apaga desde el arranque.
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
    \\port, log, mode = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    \\REASONING = ["PASO-UNO: leo el ", "archivo de config.\n\n", "PASO-DOS: el **path** ", "viene vacío"]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def plain(self, status, obj):
    \\        data = json.dumps(obj).encode()
    \\        self.send_response(status); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\    def chunk(self, data):
    \\        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n"); self.wfile.flush()
    \\    def ev(self, obj):
    \\        self.chunk(("data: " + json.dumps(obj) + "\n\n").encode())
    \\    def delta(self, d, finish=None):
    \\        self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake",
    \\                 "choices": [{"index": 0, "delta": d, "finish_reason": finish}]})
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f:
    \\            f.write(json.dumps({"stream": body.get("stream"), "stream_options": body.get("stream_options")}) + "\n")
    \\        after_tool = body["messages"][-1].get("role") == "tool"
    \\        if mode == "reject_stream_options" and "stream_options" in body:
    \\            return self.plain(400, {"error": {"message": "Unrecognized request argument supplied: stream_options"}})
    \\        if not body.get("stream"):
    \\            if after_tool:
    \\                msg = {"role": "assistant", "content": "listo-plano", "reasoning_content": "PASO-PLANO"}
    \\                return self.plain(200, {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                    "choices": [{"index": 0, "message": msg, "finish_reason": "stop"}],
    \\                    "usage": {"prompt_tokens": 10, "completion_tokens": 5}})
    \\            msg = {"role": "assistant", "content": "Escribo el archivo.", "reasoning_content": "PASO-PLANO",
    \\                   "tool_calls": [{"id": "c1", "type": "function", "function": {
    \\                       "name": "bash", "arguments": json.dumps({"command": "echo hola-plano > out.txt"})}}]}
    \\            return self.plain(200, {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": "tool_calls"}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}})
    \\        self.send_response(200)
    \\        self.send_header("Content-Type", "text/event-stream")
    \\        self.send_header("Transfer-Encoding", "chunked")
    \\        self.end_headers()
    \\        if after_tool:
    \\            self.delta({"role": "assistant", "reasoning_content": "PASO-FINAL"})
    \\            self.delta({"content": "listo-"})
    \\            self.delta({"content": "thinking"})
    \\            self.delta({}, "stop")
    \\        else:
    \\            self.chunk(b": keep-alive\n\n")
    \\            for piece in REASONING:
    \\                self.delta({"reasoning_content": piece}); time.sleep(0.3)
    \\            time.sleep(1.0)
    \\            self.delta({"content": "Escribo el archivo."})
    \\            self.delta({"tool_calls": [{"index": 0, "id": "call_s", "type": "function",
    \\                                        "function": {"name": "bash", "arguments": ""}}]})
    \\            args = json.dumps({"command": "echo hola-stream > out.txt"})
    \\            for k in range(0, len(args), 7):
    \\                self.delta({"tool_calls": [{"index": 0, "function": {"arguments": args[k:k + 7]}}]})
    \\            self.delta({}, "tool_calls")
    \\        self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake", "choices": [],
    \\                 "usage": {"prompt_tokens": 11, "completion_tokens": 7}})
    \\        self.chunk(b"data: [DONE]\n\n")
    \\        self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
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

fn config(show_thinking: ?bool) []const u8 {
    const base =
        \\agent:
        \\  system_template: "You are a helpful assistant."
        \\  step_limit: 0
        \\
    ;
    const tail =
        \\model:
        \\  cost_tracking: ignore_errors
        \\
    ;
    return if (show_thinking) |on|
        (if (on) base ++ "  show_thinking: true\n" ++ tail else base ++ "  show_thinking: false\n" ++ tail)
    else
        base ++ tail;
}

const Workspace = struct {
    repo: []const u8,
    dir: []const u8,
    log: []const u8,
    base: []const u8,
};

fn workspace(alloc: std.mem.Allocator, io: std.Io, sub_path: []const u8, port: []const u8, show_thinking: ?bool) !Workspace {
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, sub_path });
    try helpers.makeDir(alloc, dir);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), config(show_thinking));
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/srv_thinking.py", .{dir}), SERVER_SCRIPT);
    return .{
        .repo = repo,
        .dir = dir,
        .log = try std.fmt.allocPrint(alloc, "{s}/requests.log", .{dir}),
        .base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port}),
    };
}

fn startServer(alloc: std.mem.Allocator, io: std.Io, ws: Workspace, port: []const u8) !std.process.Child {
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_thinking.py", .{ws.dir});
    const server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port, ws.log, "ok" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{ws.base}), .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;
    return server;
}

fn baseEnv(alloc: std.mem.Allocator, ws: Workspace) !helpers.EnvMap {
    var env = try helpers.processEnv(alloc);
    try env.put("HOME", ws.dir);
    try env.put("MSWEA_CONFIG_DIR", ws.dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", ws.dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", ws.base);
    return env;
}

/// ¿Pidió streaming el request n (0-based) que registró el servidor?
fn requestStreamed(alloc: std.mem.Allocator, ws: Workspace, n: usize) !bool {
    const raw = try helpers.readFileAlloc(alloc, ws.log);
    var it = std.mem.tokenizeScalar(u8, raw, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (i != n) continue;
        const v = try helpers.parseJson(alloc, line);
        const s = v.object.get("stream") orelse return false;
        return s == .bool and s.bool;
    }
    return error.NoSuchRequest;
}

fn requestCount(alloc: std.mem.Allocator, ws: Workspace) !usize {
    const raw = helpers.readFileAlloc(alloc, ws.log) catch return 0;
    var it = std.mem.tokenizeScalar(u8, raw, '\n');
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

const Session = struct {
    pty: Pty,
    child: std.process.Child,
    exited: bool = false,
    captured: std.ArrayList(u8) = .empty,
};

fn launch(alloc: std.mem.Allocator, io: std.Io, ws: Workspace, env: *helpers.EnvMap, s: *Session) !void {
    s.pty = try Pty.open();
    const slave_file = std.Io.File{ .handle = s.pty.slave, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{ws.repo});
    s.child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake" },
        .environ_map = env,
        .cwd = .{ .path = ws.dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    try waitForAfter(alloc, io, s.pty.master, &s.captured, 0, "Run /help for commands");
}

test "e2e: por defecto la cola del razonamiento se pinta antes de la respuesta" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try workspace(alloc, io, tmp.sub_path[0..], "20968", null);
    var server = try startServer(alloc, io, ws, "20968");
    defer server.kill(io);
    var env = try baseEnv(alloc, ws);
    var s: Session = undefined;
    s = .{ .pty = undefined, .child = undefined };
    try launch(alloc, io, ws, &env, &s);
    defer closeFd(&threaded, s.pty.master);
    defer closeFd(&threaded, s.pty.slave);
    defer if (!s.exited) helpers.killChildDraining(alloc, io, &s.child, s.pty.master, null);

    const at = s.captured.items.len;
    send(s.pty.master, "escribe out.txt\r");
    try waitForAfter(alloc, io, s.pty.master, &s.captured, at, "PASO-DOS: el path viene vacío");
    const seen = std.mem.indexOfPos(u8, s.captured.items, at, "PASO-DOS: el path viene vacío").?;
    // Todavía no llegó la respuesta: la vista previa se ve mientras piensa.
    try std.testing.expect(std.mem.indexOfPos(u8, s.captured.items, at, "listo-thinking") == null);
    const gutter = std.mem.lastIndexOf(u8, s.captured.items[0..seen], "│") orelse return error.NoGutter;
    try std.testing.expect(seen - gutter < 40);
    try waitForAfter(alloc, io, s.pty.master, &s.captured, at, "listo-thinking");
    try std.testing.expectEqualStrings("hola-stream\n", try helpers.readFileAlloc(alloc, try std.fmt.allocPrint(alloc, "{s}/out.txt", .{ws.dir})));
    try std.testing.expect(try requestStreamed(alloc, ws, 0));
    try std.testing.expect(try requestStreamed(alloc, ws, 1));

    try quit(alloc, io, s.pty.master, &s.captured, &s.child, &s.exited);
}

test "e2e: /thinking la apaga en caliente y el turno siguiente va sin streaming" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try workspace(alloc, io, tmp.sub_path[0..], "20969", true);
    var server = try startServer(alloc, io, ws, "20969");
    defer server.kill(io);
    var env = try baseEnv(alloc, ws);
    var s: Session = undefined;
    s = .{ .pty = undefined, .child = undefined };
    try launch(alloc, io, ws, &env, &s);
    defer closeFd(&threaded, s.pty.master);
    defer closeFd(&threaded, s.pty.slave);
    defer if (!s.exited) helpers.killChildDraining(alloc, io, &s.child, s.pty.master, null);

    var at = s.captured.items.len;
    send(s.pty.master, "/thinking");
    try waitForAfter(alloc, io, s.pty.master, &s.captured, at, "/thinking");
    send(s.pty.master, "\r");
    try waitForAfter(alloc, io, s.pty.master, &s.captured, at, "thinking off");

    at = s.captured.items.len;
    send(s.pty.master, "escribe out.txt\r");
    try waitForAfter(alloc, io, s.pty.master, &s.captured, at, "listo-plano");
    try std.testing.expectEqual(@as(usize, 2), try requestCount(alloc, ws));
    try std.testing.expect(!try requestStreamed(alloc, ws, 0));
    try std.testing.expect(!try requestStreamed(alloc, ws, 1));
    try std.testing.expect(std.mem.indexOfPos(u8, s.captured.items, at, "PASO-PLANO") == null);

    try quit(alloc, io, s.pty.master, &s.captured, &s.child, &s.exited);
}

test "e2e: agent.show_thinking: false la apaga desde el arranque" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try workspace(alloc, io, tmp.sub_path[0..], "20970", false);
    var server = try startServer(alloc, io, ws, "20970");
    defer server.kill(io);
    var env = try baseEnv(alloc, ws);
    var s: Session = undefined;
    s = .{ .pty = undefined, .child = undefined };
    try launch(alloc, io, ws, &env, &s);
    defer closeFd(&threaded, s.pty.master);
    defer closeFd(&threaded, s.pty.slave);
    defer if (!s.exited) helpers.killChildDraining(alloc, io, &s.child, s.pty.master, null);

    const at = s.captured.items.len;
    send(s.pty.master, "escribe out.txt\r");
    try waitForAfter(alloc, io, s.pty.master, &s.captured, at, "listo-plano");
    try std.testing.expect(!try requestStreamed(alloc, ws, 0));
    try std.testing.expect(std.mem.indexOfPos(u8, s.captured.items, at, "PASO-PLANO") == null);

    try quit(alloc, io, s.pty.master, &s.captured, &s.child, &s.exited);
}
