//! CONTRATO e2e:tui-sessions — el historial de sesiones del BINARIO.
//!
//! `zig-out/bin/mini-tui` contra un servidor OpenAI falso, con HOME propio
//! (el historial cae en `$HOME/.thrifty/sessions/sessions.db`):
//! 1. Una sesión en la PTY: al salir imprime su id y cómo volver; `-r <id>`
//!    en otra "terminal" la repinta y el modelo recibe la conversación vieja;
//!    `-c` retoma la última del directorio. Todo en la misma sesión.
//! 2. `thrifty sessions [--all]` lista lo guardado sin TTY, y un `-r` con un
//!    id que no existe falla ANTES de tocar el terminal.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const history = miniswe.tui.session_history;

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

/// "PASO" → un comando bash; si no, respuesta final numerada por turno.
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\def reply(msg):
    \\    return {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": msg, "finish_reason": "stop"}],
    \\            "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\n")
    \\        last = body["messages"][-1]
    \\        lt = last.get("content") if isinstance(last.get("content"), str) else ""
    \\        turns = sum(1 for m in body["messages"] if m.get("role") == "user")
    \\        if last.get("role") == "user" and "PASO" in lt:
    \\            args = json.dumps({"command": "echo PASO-HECHO", "description": "Echo the marker"})
    \\            resp = reply({"role": "assistant", "content": None, "tool_calls": [
    \\                {"id": "c1", "type": "function", "function": {"name": "bash", "arguments": args}}]})
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "RESPUESTA-%d" % turns})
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

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

/// Proyecto, config, HOME y servidor falso de una prueba.
const World = struct {
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    repo: []const u8,
    dir: []const u8,
    proj: []const u8,
    home: []const u8,
    log: []const u8,
    base: []const u8,
    server: std.process.Child,

    fn init(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, tmp: *std.testing.TmpDir, port: u16) !World {
        const io = threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        const proj = try std.fmt.allocPrint(alloc, "{s}/proj", .{dir});
        const home = try std.fmt.allocPrint(alloc, "{s}/home", .{dir});
        const cfg = try std.fmt.allocPrint(alloc, "{s}/cfg", .{dir});
        for ([_][]const u8{ proj, home, cfg }) |d| try helpers.makeDir(alloc, d);
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{cfg}), CONFIG);
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_sessions.py", .{dir});
        const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        const port_str = try std.fmt.allocPrint(alloc, "{d}", .{port});
        var server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port_str, log },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer server.kill(io);
        const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
        var ready = false;
        var tries: usize = 0;
        while (tries < 200 and !ready) : (tries += 1) {
            if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{base}), .{})) |r| {
                ready = r.status == 200;
            } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        if (!ready) return error.ServerNotReady;
        return .{ .alloc = alloc, .threaded = threaded, .repo = repo, .dir = dir, .proj = proj, .home = home, .log = log, .base = base, .server = server };
    }

    fn deinit(self: *World) void {
        self.server.kill(self.threaded.io());
    }

    fn env(self: *World) !helpers.EnvMap {
        var e = try helpers.processEnv(self.alloc);
        const cfg = try std.fmt.allocPrint(self.alloc, "{s}/cfg", .{self.dir});
        try e.put("HOME", self.home);
        try e.put("MSWEA_CONFIG_DIR", cfg);
        try e.put("MSWEA_GLOBAL_CONFIG_DIR", cfg);
        try e.put("MSWEA_SILENT_STARTUP", "1");
        try e.put("MSWEA_CONFIGURED", "true");
        try e.put("MSWEA_SEARCH_TOOL", "bash");
        try e.put("OPENAI_API_KEY", "fake-key");
        try e.put("OPENAI_API_BASE", self.base);
        // Los modelos de la ruta cliproxy (los que mandan prompt_cache_key).
        try e.put("CLIPROXY_API_BASE", self.base);
        return e;
    }

    fn bin(self: *World) ![]const u8 {
        return std.fmt.allocPrint(self.alloc, "{s}/zig-out/bin/mini-tui", .{self.repo});
    }

    fn sessionsDir(self: *World) ![]const u8 {
        return std.fmt.allocPrint(self.alloc, "{s}/.thrifty/sessions", .{self.home});
    }

    fn lastBody(self: *World) ![]const u8 {
        const all = try helpers.readFileAlloc(self.alloc, self.log);
        const trimmed = std.mem.trimEnd(u8, all, "\n");
        const at = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return trimmed;
        return trimmed[at + 1 ..];
    }
};

/// El binario corriendo en una PTY de 40x110.
const Tty = struct {
    world: *World,
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
    child: std.process.Child,
    captured: std.ArrayList(u8) = .empty,
    exited: bool = false,

    fn spawn(world: *World, extra: []const []const u8) !Tty {
        return spawnWith(world, extra, &.{});
    }

    fn spawnWith(world: *World, extra: []const []const u8, extra_env: []const [2][]const u8) !Tty {
        const alloc = world.alloc;
        const io = world.threaded.io();
        const master = c.posix_openpt(o_rdwr);
        try std.testing.expect(master >= 0);
        try std.testing.expectEqual(@as(c_int, 0), c.grantpt(master));
        try std.testing.expectEqual(@as(c_int, 0), c.unlockpt(master));
        const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        var ws: std.posix.winsize = .{ .row = 40, .col = 110, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(master, tiocswinsz, &ws);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(alloc, &.{ try world.bin(), "--model", "openai/fake-sessions" });
        try argv.appendSlice(alloc, extra);
        const env = try alloc.create(helpers.EnvMap);
        env.* = try world.env();
        for (extra_env) |pair| try env.put(pair[0], pair[1]);
        const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
        const child = try std.process.spawn(io, .{
            .argv = argv.items,
            .environ_map = env,
            .cwd = .{ .path = world.proj },
            .stdin = .{ .file = slave_file },
            .stdout = .{ .file = slave_file },
            .stderr = .{ .file = slave_file },
        });
        return .{ .world = world, .master = master, .slave = slave, .child = child };
    }

    fn deinit(self: *Tty) void {
        // Salida anormal del test (fallo antes de /exit): sin drenar la PTY,
        // el SIGTERM+wait4 clásico cuelga `zig build test`.
        if (!self.exited) {
            helpers.killChildDraining(self.world.alloc, self.world.threaded.io(), &self.child, self.master, &self.captured);
        }
        closeFd(self.world.threaded, self.slave);
        closeFd(self.world.threaded, self.master);
    }

    fn send(self: *Tty, text: []const u8) void {
        _ = c.write(self.master, text.ptr, text.len);
    }

    fn pump(self: *Tty, wait_ms: i32) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, wait_ms) catch return;
        if (n == 0) return;
        var buf: [8192]u8 = undefined;
        const got = std.posix.read(self.master, &buf) catch 0;
        if (got > 0) try self.captured.appendSlice(self.world.alloc, buf[0..got]);
    }

    /// Espera a que `marker` aparezca en lo pintado DESPUÉS de `from`.
    fn waitFor(self: *Tty, marker: []const u8, from: usize) !void {
        const io = self.world.threaded.io();
        const started = nowMs(io);
        while (nowMs(io) - started < 30_000) {
            if (std.mem.indexOfPos(u8, self.captured.items, @min(from, self.captured.items.len), marker) != null) return;
            try self.pump(50);
        }
        std.debug.print("\n--- nunca apareció «{s}»; pintado:\n{s}\n", .{ marker, self.captured.items });
        return error.MarkerNotShown;
    }

    /// /exit y lo que el binario imprime al salir. Se sigue leyendo la PTY
    /// mientras el proceso termina: si nadie la vacía, el hijo se queda
    /// bloqueado escribiendo su último frame.
    fn exit(self: *Tty) !void {
        self.send("/exit\r");
        const io = self.world.threaded.io();
        const pid = self.child.id.?;
        const started = nowMs(io);
        var status: c_int = 0;
        while (nowMs(io) - started < 15_000) {
            try self.pump(20);
            if (std.c.waitpid(pid, &status, 1) == pid) {
                self.exited = true;
                break;
            }
        }
        if (!self.exited) {
            std.debug.print("\n--- /exit no cerró el binario; pintado:\n{s}\n", .{self.captured.items});
            return error.DidNotExit;
        }
        try std.testing.expectEqual(@as(c_int, 0), status);
        // Lo que quedó en el buffer de la PTY.
        var spins: usize = 0;
        while (spins < 10) : (spins += 1) try self.pump(20);
    }
};

/// "sesión <id> guardada · para seguir: thrifty -r <id>" → <id>.
fn savedId(text: []const u8) ![]const u8 {
    const marker = "para seguir: thrifty -r ";
    const at = std.mem.lastIndexOf(u8, text, marker) orelse {
        std.debug.print("\n--- sin aviso de salida en:\n{s}\n", .{text});
        return error.NoExitHint;
    };
    const start = at + marker.len;
    if (start + history.id_len > text.len) return error.NoExitHint;
    return text[start .. start + history.id_len];
}

test "e2e: la sesión sobrevive al cierre; -r <id> y -c la retoman donde quedó" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var world = try World.init(alloc, &threaded, &tmp, 18811);
    defer world.deinit();

    // Terminal 1: un turno con un paso y una respuesta; /exit dice el id.
    var id: []const u8 = undefined;
    {
        var tty = try Tty.spawn(&world, &.{});
        defer tty.deinit();
        try tty.waitFor("/help", 0);
        tty.send("PASO uno\r");
        try tty.waitFor("RESPUESTA-1", 0);
        try tty.exit();
        id = try alloc.dupe(u8, try savedId(tty.captured.items));
        try std.testing.expect(history.looksLikeId(id));
        try expectContains(tty.captured.items, try std.fmt.allocPrint(alloc, "sesión {s} guardada", .{id}));
    }
    // El historial vive donde dice el binario.
    try std.testing.expect(helpers.fileExists(alloc, try std.fmt.allocPrint(alloc, "{s}/sessions.db", .{try world.sessionsDir()})));

    // Terminal 2: -r <prefijo> repinta la conversación y se sigue trabajando.
    {
        var tty = try Tty.spawn(&world, &.{ "-r", id[0..5] });
        defer tty.deinit();
        try tty.waitFor(try std.fmt.allocPrint(alloc, "sesión {s} restaurada", .{id}), 0);
        try expectContains(tty.captured.items, "PASO uno");
        try expectContains(tty.captured.items, "PASO-HECHO");
        try expectContains(tty.captured.items, "RESPUESTA-1");
        const mark = tty.captured.items.len;
        tty.send("sigue\r");
        try tty.waitFor("RESPUESTA-2", mark);
        // El modelo recibió la conversación de la terminal 1.
        const body = try world.lastBody();
        try expectContains(body, "PASO uno");
        try expectContains(body, "PASO-HECHO");
        try tty.exit();
        try std.testing.expectEqualStrings(id, try savedId(tty.captured.items));
    }

    // Terminal 3: -c retoma la última de este directorio, con los dos turnos.
    {
        var tty = try Tty.spawn(&world, &.{"-c"});
        defer tty.deinit();
        try tty.waitFor(try std.fmt.allocPrint(alloc, "sesión {s} restaurada · 2 turnos", .{id}), 0);
        try expectContains(tty.captured.items, "sigue");
        try tty.exit();
    }

    var store = try history.Store.open(alloc, try world.sessionsDir());
    defer store.close(alloc);
    try std.testing.expectEqual(@as(usize, 1), try store.count(null));
    const meta = (try store.loadMeta(alloc, id)).?;
    try std.testing.expectEqual(@as(usize, 2), meta.user_turns);
    try std.testing.expectEqualStrings(world.proj, meta.cwd);
}

test "e2e: `sessions` lista sin TTY y un -r con id inexistente falla antes de la TUI" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var world = try World.init(alloc, &threaded, &tmp, 18812);
    defer world.deinit();

    {
        var store = try history.Store.open(alloc, try world.sessionsDir());
        defer store.close(alloc);
        const now = nowMs(threaded.io());
        try store.write(.{
            .meta = .{ .id = "k3f9x2ma", .cwd = world.proj, .title = "aquí mismo", .model = "zai/glm-5.3-flash", .created_at_ms = now, .updated_at_ms = now, .message_count = 1, .user_turns = 1 },
            .create = true,
            .from = 0,
            .roles = &.{"user"},
            .bodies = &.{"{\"role\":\"user\",\"content\":\"aquí mismo\"}"},
        });
        try store.write(.{
            .meta = .{ .id = "b7aa0c1d", .cwd = "/otro/lado", .title = "en otro lado", .model = "m", .created_at_ms = now, .updated_at_ms = now, .message_count = 1, .user_turns = 1 },
            .create = true,
            .from = 0,
            .roles = &.{"user"},
            .bodies = &.{"{\"role\":\"user\",\"content\":\"en otro lado\"}"},
        });
    }

    var env = try world.env();
    const bin = try world.bin();
    const here = try runIn(alloc, &threaded, world.proj, &.{ bin, "sessions" }, &env);
    try std.testing.expectEqual(@as(u8, 0), here.code);
    try expectContains(here.stdout, "Sesiones en ");
    try expectContains(here.stdout, "· 1 de 1");
    try expectContains(here.stdout, "k3f9x2ma");
    try expectContains(here.stdout, "aquí mismo");
    try std.testing.expect(std.mem.indexOf(u8, here.stdout, "en otro lado") == null);

    const all = try runIn(alloc, &threaded, world.proj, &.{ bin, "sessions", "--all" }, &env);
    try std.testing.expectEqual(@as(u8, 0), all.code);
    try expectContains(all.stdout, "· 2 de 2");
    try expectContains(all.stdout, "/otro/lado");
    try expectContains(all.stdout, "en otro lado");

    // Sin PTY: si el id no existe, el error sale antes de exigir un TTY.
    const bad = try runIn(alloc, &threaded, world.proj, &.{ bin, "-r", "zzzz" }, &env);
    try std.testing.expectEqual(@as(u8, 1), bad.code);
    try expectContains(bad.stderr, "no hay ninguna sesión «zzzz»");
    try std.testing.expect(std.mem.indexOf(u8, bad.stderr, "NotATerminal") == null);
}

const Ran = struct { code: u8, stdout: []const u8, stderr: []const u8 };

fn runIn(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, cwd: []const u8, argv: []const []const u8, env: *helpers.EnvMap) !Ran {
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_f = try tmp.dir.createFile(io, "out.txt", .{});
    const err_f = try tmp.dir.createFile(io, "err.txt", .{});
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .{ .file = out_f },
        .stderr = .{ .file = err_f },
    });
    const term = try child.wait(io);
    out_f.close(io);
    err_f.close(io);
    const code: u8 = switch (term) {
        .exited => |code| code,
        else => 255,
    };
    return .{
        .code = code,
        .stdout = try tmp.dir.readFileAlloc(io, "out.txt", alloc, .limited(1 << 22)),
        .stderr = try tmp.dir.readFileAlloc(io, "err.txt", alloc, .limited(1 << 22)),
    };
}

fn cacheKeyOf(alloc: std.mem.Allocator, body_line: []const u8) ![]const u8 {
    const body = try helpers.parseJson(alloc, body_line);
    const key = body.object.get("prompt_cache_key") orelse return "";
    return helpers.str(key);
}

test "e2e: la clave de prompt cache es la de la sesión y vuelve con -r" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var world = try World.init(alloc, &threaded, &tmp, 18818);
    defer world.deinit();
    const cliproxy_model = [_][]const u8{ "--model", "claude-opus-5-5" };

    var id: []const u8 = undefined;
    {
        var tty = try Tty.spawn(&world, &cliproxy_model);
        defer tty.deinit();
        try tty.waitFor("/help", 0);
        tty.send("hola\r");
        try tty.waitFor("RESPUESTA-1", 0);
        try tty.exit();
        id = try alloc.dupe(u8, try savedId(tty.captured.items));
    }
    const key = try std.fmt.allocPrint(alloc, "thrifty-{s}", .{id});
    try std.testing.expectEqualStrings(key, try cacheKeyOf(alloc, try world.lastBody()));

    // Otra terminal, la misma sesión: la misma clave (misma credencial).
    {
        var tty = try Tty.spawn(&world, &.{ "--model", "claude-opus-5-5", "-r", id });
        defer tty.deinit();
        try tty.waitFor("restaurada", 0);
        const mark = tty.captured.items.len;
        tty.send("sigue\r");
        try tty.waitFor("RESPUESTA-2", mark);
        try tty.exit();
    }
    try std.testing.expectEqualStrings(key, try cacheKeyOf(alloc, try world.lastBody()));

    // Una clave fijada por el usuario manda sobre la de la sesión.
    {
        var tty = try Tty.spawnWith(&world, &cliproxy_model, &.{.{ "THRIFTY_CACHE_SESSION", "clave-del-usuario" }});
        defer tty.deinit();
        try tty.waitFor("/help", 0);
        tty.send("otra\r");
        try tty.waitFor("RESPUESTA-1", 0);
        try tty.exit();
    }
    try std.testing.expectEqualStrings("clave-del-usuario", try cacheKeyOf(alloc, try world.lastBody()));
}
