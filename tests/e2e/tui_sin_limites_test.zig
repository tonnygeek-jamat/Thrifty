//! CONTRATO e2e:tui-sin-limites — en el BINARIO, los comandos del modelo no
//! se cortan a los 30 s y un proveedor colgado se reintenta solo (plan
//! «reintentos persistentes», 2026-11-09).
//!
//! `zig-out/bin/mini-tui` en una PTY contra un servidor falso:
//! - sleep: el modelo pide `sleep 32; echo DESPERTE`; la observación que
//!   recibe el segundo request trae DESPERTE con returncode 0 (antes: muerto a
//!   los 30 s con TimeoutExpired) y la nota del primer turno dice «Commands
//!   have no time limit» (antes: «killed after 30 s», y el modelo se negaba a
//!   esperar 2 h).
//! - reintento: con THRIFTY_HTTP_TIMEOUT=2 dos POST colgados dan TimeoutError;
//!   la TUI avisa «reintento automático 1 en 1s» y el MISMO turno llega a la
//!   respuesta sin que el usuario vuelva a escribir.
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

/// GET /count: POST recibidos; GET /first: el contenido del primer mensaje
/// de usuario del POST#1; GET /seen: los mensajes del POST#2 (JSON).
const SERVER_SCRIPT =
    \\import http.server, json, sys, time, os, threading
    \\port, mode = int(sys.argv[1]), sys.argv[2]
    \\count = [0]
    \\first = [""]
    \\seen = [""]
    \\def usage():
    \\    return {"prompt_tokens": 10, "completion_tokens": 5}
    \\def final(text):
    \\    return {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}],
    \\            "usage": usage()}
    \\def call(cmd):
    \\    return {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": {"role": "assistant", "content": None,
    \\                "tool_calls": [{"id": "call_1", "type": "function", "function": {"name": "bash", "arguments": json.dumps({"command": cmd})}}]},
    \\                "finish_reason": "tool_calls"}],
    \\            "usage": usage()}
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def send(self, code, data):
    \\        self.send_response(code); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\    def do_GET(self):
    \\        if self.path == "/first": return self.send(200, first[0].encode())
    \\        if self.path == "/seen": return self.send(200, seen[0].encode())
    \\        self.send(200, str(count[0]).encode())
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        count[0] += 1
    \\        n = count[0]
    \\        if mode == "sleep":
    \\            if n == 1:
    \\                users = [m for m in body["messages"] if m.get("role") == "user"]
    \\                content = users[0].get("content", "") if users else ""
    \\                first[0] = content if isinstance(content, str) else json.dumps(content)
    \\                return self.send(200, json.dumps(call("sleep 32; echo DESPERTE")).encode())
    \\            seen[0] = json.dumps(body["messages"])
    \\            return self.send(200, json.dumps(final("fin-tras-sleep")).encode())
    \\        if mode == "hang2":
    \\            if n <= 2:
    \\                time.sleep(60)
    \\            return self.send(200, json.dumps(final("respuesta-tras-timeout")).encode())
    \\        return self.send(200, json.dumps(final("respuesta-normal")).encode())
    \\ppid = os.getppid()
    \\def watchdog():
    \\    while os.getppid() == ppid: time.sleep(0.5)
    \\    os._exit(0)
    \\threading.Thread(target=watchdog, daemon=True).start()
    \\s = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
    \\s.daemon_threads = True
    \\s.serve_forever()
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

fn typeKeys(master: std.posix.fd_t, keys: []const u8) void {
    _ = c.write(master, keys.ptr, keys.len);
}

const Session = struct {
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    io: std.Io,
    server: std.process.Child,
    child: std.process.Child,
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
    captured: std.ArrayList(u8) = .empty,
    exited: bool = false,
    base: []const u8,

    fn start(
        self: *Session,
        alloc: std.mem.Allocator,
        threaded: *std.Io.Threaded,
        tmp: *std.testing.TmpDir,
        port: u16,
        mode: []const u8,
        extra_env: []const [2][]const u8,
    ) !void {
        const io = threaded.io();
        self.alloc = alloc;
        self.threaded = threaded;
        self.io = io;
        self.captured = .empty;
        self.exited = false;
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_{s}.py", .{ dir, mode });
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
        const port_s = try std.fmt.allocPrint(alloc, "{d}", .{port});
        self.server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port_s, mode },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer self.server.kill(io);
        self.base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
        var ready = false;
        var tries: usize = 0;
        while (tries < 200 and !ready) : (tries += 1) {
            if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/count", .{self.base}), .{})) |r| {
                ready = r.status == 200;
            } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        if (!ready) return error.ServerNotReady;

        self.master = c.posix_openpt(o_rdwr);
        try std.testing.expect(self.master >= 0);
        try std.testing.expectEqual(@as(c_int, 0), c.grantpt(self.master));
        try std.testing.expectEqual(@as(c_int, 0), c.unlockpt(self.master));
        const slave_name = c.ptsname(self.master) orelse return error.PtsnameFailed;
        self.slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        var ws: std.posix.winsize = .{ .row = 40, .col = 160, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(self.master, tiocswinsz, &ws);

        var env = try helpers.processEnv(alloc);
        try env.put("HOME", dir);
        try env.put("MSWEA_CONFIG_DIR", dir);
        try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
        try env.put("MSWEA_SILENT_STARTUP", "1");
        try env.put("MSWEA_CONFIGURED", "true");
        try env.put("MSWEA_SEARCH_TOOL", "bash");
        try env.put("OPENAI_API_KEY", "fake-key");
        try env.put("OPENAI_API_BASE", self.base);
        for (extra_env) |kv| try env.put(kv[0], kv[1]);

        const slave_file = std.Io.File{ .handle = self.slave, .flags = .{ .nonblocking = false } };
        const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
        self.child = try std.process.spawn(io, .{
            .argv = &.{ bin, "--model", "openai/fake" },
            .environ_map = &env,
            .cwd = .{ .path = dir },
            .stdin = .{ .file = slave_file },
            .stdout = .{ .file = slave_file },
            .stderr = .{ .file = slave_file },
        });
    }

    fn stop(self: *Session) void {
        if (!self.exited) {
            if (self.child.id) |pid| std.posix.kill(pid, .KILL) catch {};
            self.child.kill(self.io);
        }
        self.server.kill(self.io);
        closeFd(self.threaded, self.slave);
        closeFd(self.threaded, self.master);
    }

    fn waitFor(self: *Session, marker: []const u8, limit_ms: i64) !void {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < limit_ms) {
            if (std.mem.indexOf(u8, self.captured.items, marker) != null) return;
            if (std.mem.indexOf(u8, self.captured.items, "panic:") != null) break;
            try pump(self.alloc, self.master, &self.captured, 50);
        }
        const tail = self.captured.items[self.captured.items.len -| 4000..];
        std.debug.print("\n--- nunca apareció «{s}»; final del pintado:\n{s}\n", .{ marker, tail });
        return error.MarkerNotShown;
    }

    fn get(self: *Session, path: []const u8) ![]const u8 {
        const r = try miniswe.httpclient.get(self.alloc, try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ self.base, path }), .{});
        return r.body;
    }

    fn posts(self: *Session) !usize {
        return std.fmt.parseInt(usize, try self.get("/count"), 10);
    }

    fn shown(self: *const Session, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.captured.items, needle) != null;
    }

    fn quit(self: *Session) !void {
        typeKeys(self.master, "/q");
        try self.waitFor("/quit", 15_000);
        typeKeys(self.master, "\r");
        const pid = self.child.id.?;
        const started = nowMs(self.io);
        var status: c_int = 0;
        while (nowMs(self.io) - started < 15_000) {
            try pump(self.alloc, self.master, &self.captured, 20);
            if (std.c.waitpid(pid, &status, 1) == pid) {
                self.exited = true;
                break;
            }
        }
        if (!self.exited) return error.DidNotExit;
        try std.testing.expectEqual(@as(c_int, 0), status);
    }
};

test "e2e sleep: un comando de 32 s del modelo termina normal y la nota dice que no hay límite" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var s: Session = undefined;
    try s.start(alloc, &threaded, &tmp, 21871, "sleep", &.{});
    defer s.stop();

    try s.waitFor("Run /help for commands", 30_000);
    typeKeys(s.master, "espera\r");
    try s.waitFor("fin-tras-sleep", 90_000);
    try std.testing.expectEqual(@as(usize, 2), try s.posts());

    const note = try s.get("/first");
    try std.testing.expect(std.mem.indexOf(u8, note, "Commands have no time limit") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "killed after") == null);

    const seen = try s.get("/seen");
    try std.testing.expect(std.mem.indexOf(u8, seen, "DESPERTE") != null);
    try std.testing.expect(std.mem.indexOf(u8, seen, "timed out") == null);
    try std.testing.expect(std.mem.indexOf(u8, seen, "TimeoutExpired") == null);
    try s.quit();
}

test "e2e reintento: dos POST colgados y el mismo turno se recupera sin que el usuario escriba" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var s: Session = undefined;
    try s.start(alloc, &threaded, &tmp, 21872, "hang2", &.{
        .{ "THRIFTY_HTTP_TIMEOUT", "2" },
        .{ "THRIFTY_AUTO_RETRY_BASE_DELAY", "1" },
    });
    defer s.stop();

    try s.waitFor("Run /help for commands", 30_000);
    typeKeys(s.master, "hola\r");
    // 2 s colgado + 4 s de backoff + 2 s colgado + 1 s de espera del
    // reintento automático: la respuesta llega en ~10 s.
    try s.waitFor("reintento automático 1 en 1s", 30_000);
    try s.waitFor("respuesta-tras-timeout", 30_000);
    try std.testing.expect(!s.shown("el turno se cerró"));
    try std.testing.expectEqual(@as(usize, 3), try s.posts());
    try s.quit();
}
