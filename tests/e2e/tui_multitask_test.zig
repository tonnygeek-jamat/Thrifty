//! CONTRATO e2e:tui-multitask — multitask en el BINARIO.
//!
//! `zig-out/bin/mini-tui` en un PTY contra un servidor falso que pide tres
//! lecturas en una sola respuesta (dos leen FIFOs que el test solo escribe
//! cuando ambos tienen lector abierto a la vez):
//! - por defecto las lecturas corren juntas, la nota del primer turno dice
//!   qué califica y el request no lleva `parallel_tool_calls`;
//! - `--no-multitask` las corre en serie y la nota no menciona el paralelo;
//! - un `THRIFTY_MULTITASK` que no se entiende avisa y no apaga nada.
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
    extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
};

const o_rdwr: c_int = 0x2;

const tiocswinsz: c_int = switch (builtin.target.os.tag) {
    .macos => @bitCast(@as(u32, 0x80087467)),
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => 0,
};

/// argv: puerto, log de requests, JSON con los comandos de la 1ª respuesta.
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, log, cmds_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    \\CMDS = json.load(open(cmds_path))
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def reply(self, msg, finish):
    \\        data = json.dumps({"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
    \\            "usage": {"prompt_tokens": 10, "completion_tokens": 5}}).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f:
    \\            f.write(json.dumps(body) + "\n")
    \\        if body["messages"][-1].get("role") == "tool":
    \\            return self.reply({"role": "assistant", "content": "listo-multitask"}, "stop")
    \\        calls = [{"id": "c%d" % i, "type": "function",
    \\                  "function": {"name": "bash", "arguments": json.dumps({"command": c})}}
    \\                 for i, c in enumerate(CMDS)]
    \\        return self.reply({"role": "assistant", "content": "", "tool_calls": calls}, "tool_calls")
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

/// Compuerta de dos FIFOs (ver el contrato de integración): retiene cada
/// uno en cuanto tiene lector; si llega a retener los dos, estuvieron
/// abiertos a la vez. A los 5 s se rinde y suelta a cada lector que aparezca.
const FifoGate = struct {
    paths: [2][:0]const u8,
    both_open: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    const waiting: c_int = -1;
    const released: c_int = -2;

    fn run(self: *FifoGate, io: std.Io) void {
        var fds = [2]c_int{ waiting, waiting };
        const start = nowMs(io);
        var gave_up = false;
        while (fds[0] != released or fds[1] != released) {
            for (&fds, self.paths) |*fd, path| {
                if (fd.* != waiting) continue;
                const opened = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .NONBLOCK = true });
                if (opened >= 0) fd.* = opened;
            }
            const holding_both = fds[0] >= 0 and fds[1] >= 0;
            if (holding_both and !gave_up) self.both_open.store(true, .release);
            if (holding_both or gave_up) {
                for (&fds, 0..) |*fd, i| {
                    if (fd.* < 0) continue;
                    _ = c.write(fd.*, if (i == 0) "A-FIFO\n" else "B-FIFO\n", 7);
                    _ = std.c.close(fd.*);
                    fd.* = released;
                }
            }
            if (!gave_up and nowMs(io) - start > 5000) gave_up = true;
            sleepMs(5);
        }
    }
};

const config =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
    \\  show_thinking: false
    \\model:
    \\  cost_tracking: ignore_errors
    \\
;

const Workspace = struct {
    repo: []const u8,
    dir: []const u8,
    log: []const u8,
    base: []const u8,
    gate: FifoGate,
};

fn workspace(alloc: std.mem.Allocator, io: std.Io, sub_path: []const u8, port: []const u8) !*Workspace {
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, sub_path });
    try helpers.makeDir(alloc, dir);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), config);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/srv_multitask.py", .{dir}), SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/nota.txt", .{dir}), "NOTA-UNO\nNOTA-DOS\n");
    const fifo_a = try std.fmt.allocPrintSentinel(alloc, "{s}/a.fifo", .{dir}, 0);
    const fifo_b = try std.fmt.allocPrintSentinel(alloc, "{s}/b.fifo", .{dir}, 0);
    for ([_][:0]const u8{ fifo_a, fifo_b }) |p| {
        if (c.mkfifo(p.ptr, 0o600) != 0) return error.MkfifoFailed;
    }
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/cmds.json", .{dir}), try std.fmt.allocPrint(alloc,
        \\["cat a.fifo", "cd {s} && cat b.fifo", "sed -n '2p' nota.txt"]
    , .{dir}));
    const ws = try alloc.create(Workspace);
    ws.* = .{
        .repo = repo,
        .dir = dir,
        .log = try std.fmt.allocPrint(alloc, "{s}/requests.log", .{dir}),
        .base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port}),
        .gate = .{ .paths = .{ fifo_a, fifo_b } },
    };
    return ws;
}

fn startServer(alloc: std.mem.Allocator, io: std.Io, ws: *Workspace, port: []const u8) !std.process.Child {
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_multitask.py", .{ws.dir});
    const server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port, ws.log, try std.fmt.allocPrint(alloc, "{s}/cmds.json", .{ws.dir}) },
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
    try env.put("HOME", ws.dir);
    try env.put("MSWEA_CONFIG_DIR", ws.dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", ws.dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", ws.base);
    _ = env.swapRemove("THRIFTY_MULTITASK");
    return env;
}

/// Los requests que registró el servidor, completos.
fn requests(alloc: std.mem.Allocator, ws: *Workspace) ![]std.json.Value {
    const raw = try helpers.readFileAlloc(alloc, ws.log);
    var out: std.ArrayList(std.json.Value) = .empty;
    var it = std.mem.tokenizeScalar(u8, raw, '\n');
    while (it.next()) |line| try out.append(alloc, try helpers.parseJson(alloc, line));
    return out.items;
}

/// Texto del primer mensaje del usuario (lleva la nota del primer turno).
fn firstUserText(alloc: std.mem.Allocator, req: std.json.Value) ![]const u8 {
    for (req.object.get("messages").?.array.items) |m| {
        const role = m.object.get("role") orelse continue;
        if (!std.mem.eql(u8, role.string, "user")) continue;
        const content = m.object.get("content") orelse return "";
        if (content == .string) return content.string;
        return std.json.Stringify.valueAlloc(alloc, content, .{});
    }
    return "";
}

fn toolText(req: std.json.Value, id: []const u8) []const u8 {
    for (req.object.get("messages").?.array.items) |m| {
        const role = m.object.get("role") orelse continue;
        if (!std.mem.eql(u8, role.string, "tool")) continue;
        const call = m.object.get("tool_call_id") orelse continue;
        if (!std.mem.eql(u8, call.string, id)) continue;
        const content = m.object.get("content") orelse return "";
        return if (content == .string) content.string else "";
    }
    return "";
}

const Session = struct {
    pty: Pty,
    child: std.process.Child,
    exited: bool = false,
    captured: std.ArrayList(u8) = .empty,
};

fn launch(alloc: std.mem.Allocator, io: std.Io, ws: *Workspace, env: *helpers.EnvMap, extra_args: []const []const u8, s: *Session) !void {
    s.pty = try Pty.open();
    const slave_file = std.Io.File{ .handle = s.pty.slave, .flags = .{ .nonblocking = false } };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{ws.repo}));
    try argv.appendSlice(alloc, &.{ "--model", "openai/fake" });
    try argv.appendSlice(alloc, extra_args);
    s.child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = env,
        .cwd = .{ .path = ws.dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    try waitForAfter(alloc, io, s.pty.master, &s.captured, 0, "Run /help for commands");
}

const Outcome = struct {
    both_open: bool,
    reqs: []std.json.Value,
    captured: []const u8,
};

fn runTurn(alloc: std.mem.Allocator, io: std.Io, threaded: *std.Io.Threaded, sub_path: []const u8, port: []const u8, extra_args: []const []const u8, env_extra: ?[2][]const u8) !Outcome {
    const ws = try workspace(alloc, io, sub_path, port);
    var server = try startServer(alloc, io, ws, port);
    defer server.kill(io);
    var env = try baseEnv(alloc, ws);
    if (env_extra) |kv| try env.put(kv[0], kv[1]);
    const gate_thread = try std.Thread.spawn(.{}, FifoGate.run, .{ &ws.gate, io });
    var s: Session = undefined;
    s = .{ .pty = undefined, .child = undefined };
    try launch(alloc, io, ws, &env, extra_args, &s);
    defer closeFd(threaded, s.pty.master);
    defer closeFd(threaded, s.pty.slave);
    defer if (!s.exited) helpers.killChildDraining(alloc, io, &s.child, s.pty.master, null);

    const at = s.captured.items.len;
    send(s.pty.master, "lee las tres cosas\r");
    try waitForAfter(alloc, io, s.pty.master, &s.captured, at, "listo-multitask");
    gate_thread.join();
    try quit(alloc, io, s.pty.master, &s.captured, &s.child, &s.exited);
    return .{ .both_open = ws.gate.both_open.load(.acquire), .reqs = try requests(alloc, ws), .captured = s.captured.items };
}

fn expectResultsInOrder(reqs: []std.json.Value) !void {
    try std.testing.expectEqual(@as(usize, 2), reqs.len);
    for (reqs) |r| try std.testing.expect(r.object.get("parallel_tool_calls") == null);
    const expected = [_][2][]const u8{ .{ "c0", "A-FIFO" }, .{ "c1", "B-FIFO" }, .{ "c2", "NOTA-DOS" } };
    for (expected) |pair| {
        if (std.mem.indexOf(u8, toolText(reqs[1], pair[0]), pair[1]) == null) {
            std.debug.print("\n--- {s} no trae {s}: «{s}»\n", .{ pair[0], pair[1], toolText(reqs[1], pair[0]) });
            return error.TestUnexpectedResult;
        }
    }
}

test "e2e: por defecto las lecturas de un paso corren juntas y la nota dice qué califica" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out = try runTurn(alloc, io, &threaded, tmp.sub_path[0..], "20974", &.{}, null);
    try std.testing.expect(out.both_open);
    try expectResultsInOrder(out.reqs);
    const note = try firstUserText(alloc, out.reqs[0]);
    if (std.mem.indexOf(u8, note, "run in parallel") == null) {
        std.debug.print("\n--- la nota no menciona el paralelo: «{s}»\n", .{note});
        return error.TestUnexpectedResult;
    }
}

test "e2e: --no-multitask corre las mismas lecturas en serie y la nota no menciona el paralelo" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out = try runTurn(alloc, io, &threaded, tmp.sub_path[0..], "20975", &.{"--no-multitask"}, null);
    try std.testing.expect(!out.both_open);
    try expectResultsInOrder(out.reqs);
    try std.testing.expect(std.mem.indexOf(u8, try firstUserText(alloc, out.reqs[0]), "parallel") == null);
}

test "e2e: un THRIFTY_MULTITASK que no se entiende avisa y deja multitask encendido" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out = try runTurn(alloc, io, &threaded, tmp.sub_path[0..], "20976", &.{}, .{ "THRIFTY_MULTITASK", "talvez" });
    try std.testing.expect(std.mem.indexOf(u8, out.captured, "THRIFTY_MULTITASK=talvez no se entiende") != null);
    try std.testing.expect(out.both_open);
    try expectResultsInOrder(out.reqs);
}
