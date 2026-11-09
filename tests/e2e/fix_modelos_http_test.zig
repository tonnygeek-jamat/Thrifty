//! CONTRATO e2e:fix-modelos-http — arreglos de la auditoría en la capa HTTP
//! de los modelos, en el BINARIO.
//!
//! `zig-out/bin/mini-tui` en una PTY de 40x140 contra servidores falsos:
//! - body-no-objeto-panic: un 200 con `[]` muestra «InvalidProviderResponse»
//!   y nunca «panic:»; el mensaje siguiente recibe respuesta y `/q` sale con 0.
//! - sin-timeout-http: con THRIFTY_HTTP_TIMEOUT=2 un servidor que acepta y no
//!   responde termina en «TimeoutError» tras un reintento (no un «Thinking»
//!   eterno); el proceso sigue vivo y el siguiente mensaje recibe respuesta.
//!   Cambio autorizado (2026-11-09, plan «reintentos persistentes»,
//!   aprobado por TonnyDev): el binario ahora reintenta el paso solo
//!   (THRIFTY_AUTO_RETRY_WINDOW, 8 h por defecto); este test lo apaga con
//!   THRIFTY_AUTO_RETRY_WINDOW=0 y sigue fijando el cierre del turno. La
//!   recuperación automática la fija e2e:tui-sin-limites.
//! - errores-proveedor-mal-atribuidos: un 401 de la ruta z.ai muestra
//!   GLM_API_KEY y el mensaje del proveedor, sin «gateway local»; tras
//!   `/model openai/fake`, un 400 enseña su mensaje («Unsupported value»).
//! - provider-error-text-viejo: un 503 recuperado no contamina el turno
//!   siguiente: tras el SyntaxError de un 200 con HTML ya no aparece ningún
//!   «HTTP 503».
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

/// Servidor guionado por `mode` (ver cada test).
const SERVER_SCRIPT =
    \\import http.server, json, sys, time, os, threading
    \\port, mode = int(sys.argv[1]), sys.argv[2]
    \\count = [0]
    \\last_auth = ["", ""]
    \\def final(text):
    \\    return {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\            "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}],
    \\            "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def send(self, code, data):
    \\        self.send_response(code); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\    def do_GET(self):
    \\        if self.path == "/auth":
    \\            return self.send(200, (last_auth[0] + "|" + last_auth[1]).encode())
    \\        self.send(200, str(count[0]).encode())
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        count[0] += 1
    \\        last_auth[0] = self.headers.get("Authorization", "")
    \\        last_auth[1] = body.get("model", "")
    \\        n = count[0]
    \\        if mode == "noobj":
    \\            if n == 1: return self.send(200, b"[]")
    \\            return self.send(200, json.dumps(final("respuesta-valida")).encode())
    \\        if mode == "hang":
    \\            if n <= 2:
    \\                time.sleep(60)
    \\            return self.send(200, json.dumps(final("respuesta-tras-timeout")).encode())
    \\        if mode == "stale":
    \\            if n == 1: return self.send(503, json.dumps({"error": {"message": "overloaded"}}).encode())
    \\            if n == 3: return self.send(200, b"<html>bad gateway</html>")
    \\            return self.send(200, json.dumps(final("respuesta-tras-503")).encode())
    \\        if mode == "auth":
    \\            return self.send(200, json.dumps(final("respuesta-normal")).encode())
    \\        if body.get("model") == "glm-5.3-flash":
    \\            return self.send(401, json.dumps({"error": {"message": "invalid api key", "type": "auth"}}, indent=2).encode())
    \\        return self.send(400, json.dumps({"error": {"message": "Unsupported value: reasoning_effort"}}).encode())
    \\ppid = os.getppid()
    \\def watchdog():
    \\    # Si el test muere (panic, kill), el servidor no se queda escuchando.
    \\    while os.getppid() == ppid: time.sleep(0.5)
    \\    os._exit(0)
    \\threading.Thread(target=watchdog, daemon=True).start()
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
    while (nowMs(io) - started < 30_000) {
        if (std.mem.indexOf(u8, captured.items, marker) != null) return;
        if (std.mem.indexOf(u8, captured.items, "panic:") != null) break;
        try pump(alloc, master, captured, 50);
    }
    const tail = captured.items[captured.items.len -| 4000..];
    std.debug.print("\n--- nunca apareció «{s}»; final del pintado:\n{s}\n", .{ marker, tail });
    return error.MarkerNotShown;
}

fn settle(alloc: std.mem.Allocator, master: std.posix.fd_t, captured: *std.ArrayList(u8)) !void {
    var spins: usize = 0;
    while (spins < 10) : (spins += 1) try pump(alloc, master, captured, 30);
}

fn typeKeys(master: std.posix.fd_t, keys: []const u8) void {
    _ = c.write(master, keys.ptr, keys.len);
}

/// Binario en una PTY con su servidor falso y un HOME propio.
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
        model: []const u8,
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
        var ws: std.posix.winsize = .{ .row = 40, .col = 140, .xpixel = 0, .ypixel = 0 };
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
            .argv = &.{ bin, "--model", model },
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

    fn waitFor(self: *Session, marker: []const u8) !void {
        return waitForImpl(self.alloc, self.io, self.master, &self.captured, marker);
    }

    fn posts(self: *Session) !usize {
        const r = try miniswe.httpclient.get(self.alloc, try std.fmt.allocPrint(self.alloc, "{s}/count", .{self.base}), .{});
        return std.fmt.parseInt(usize, r.body, 10);
    }

    fn alive(self: *Session) bool {
        var status: c_int = 0;
        return std.c.waitpid(self.child.id.?, &status, 1) == 0;
    }

    /// "/q" + enter: el menú completa /quit y el binario sale con status 0.
    fn quit(self: *Session) !void {
        typeKeys(self.master, "/q");
        try self.waitFor("/quit");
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
        if (!self.exited) {
            const tail = self.captured.items[self.captured.items.len -| 4000..];
            std.debug.print("\n--- /q no cerró el binario; final del pintado:\n{s}\n", .{tail});
            return error.DidNotExit;
        }
        try std.testing.expectEqual(@as(c_int, 0), status);
    }

    fn shown(self: *const Session, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.captured.items, needle) != null;
    }
};

const waitForImpl = waitFor;

test "e2e body-no-objeto-panic: un 200 con `[]` avisa sin panic y el turno siguiente responde" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var s: Session = undefined;
    try s.start(alloc, &threaded, &tmp, 20084, "noobj", "openai/fake", &.{});
    defer s.stop();

    try s.waitFor("Run /help for commands");
    typeKeys(s.master, "hola\r");
    try s.waitFor("InvalidProviderResponse");
    try std.testing.expect(!s.shown("panic:"));
    try std.testing.expect(s.alive());
    try std.testing.expectEqual(@as(usize, 1), try s.posts());

    typeKeys(s.master, "otra\r");
    try s.waitFor("respuesta-valida");
    try s.quit();
    try std.testing.expect(!s.shown("panic:"));
}

test "e2e sin-timeout-http: un proveedor colgado termina en TimeoutError y el proceso sigue" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var s: Session = undefined;
    try s.start(alloc, &threaded, &tmp, 20085, "hang", "openai/fake", &.{
        .{ "THRIFTY_HTTP_TIMEOUT", "2" },
        .{ "MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT", "3" },
        .{ "THRIFTY_AUTO_RETRY_WINDOW", "0" },
    });
    defer s.stop();

    try s.waitFor("Run /help for commands");
    const started = nowMs(s.io);
    typeKeys(s.master, "hola\r");
    // 2 s de plazo + 4 s de backoff + 2 s de plazo: el aviso llega en ~8 s
    // (antes: «Thinking» sin fin mientras el servidor no contestara).
    try s.waitFor("TimeoutError");
    const elapsed = nowMs(s.io) - started;
    try std.testing.expect(elapsed < 20_000);
    try s.waitFor("sin respuesta en 2s");
    try std.testing.expect(s.alive());
    // Un solo reintento: dos POST, aunque la política permitía tres.
    try std.testing.expectEqual(@as(usize, 2), try s.posts());

    typeKeys(s.master, "otra\r");
    try s.waitFor("respuesta-tras-timeout");
    try s.quit();
}

test "e2e errores-proveedor-mal-atribuidos: un 401 de z.ai nombra GLM_API_KEY y un 400 enseña su mensaje" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Todas las rutas al servidor falso: ningún request sale de la máquina.
    var s: Session = undefined;
    try s.start(alloc, &threaded, &tmp, 20086, "errors", "zai/glm-5.3-flash", &.{
        .{ "ZAI_API_BASE", "http://127.0.0.1:20086" },
        .{ "CLIPROXY_API_BASE", "http://127.0.0.1:20086" },
        .{ "KIMI_API_BASE", "http://127.0.0.1:20086" },
        .{ "GLM_API_KEY", "bad" },
    });
    defer s.stop();

    try s.waitFor("Run /help for commands");
    typeKeys(s.master, "hola\r");
    try s.waitFor("GLM_API_KEY");
    try s.waitFor("invalid api key");
    try std.testing.expect(s.shown("z.ai rechazó GLM_API_KEY"));
    try std.testing.expect(!s.shown("gateway local"));

    typeKeys(s.master, "/model openai/fake");
    try settle(alloc, s.master, &s.captured);
    typeKeys(s.master, "\r");
    try settle(alloc, s.master, &s.captured);
    typeKeys(s.master, "otra\r");
    try s.waitFor("Unsupported value");
    try std.testing.expect(s.shown("HTTP 400: Unsupported value: reasoning_effort"));
    try std.testing.expect(!s.shown("gateway local"));
    try s.quit();
}

test "e2e provider-error-text-viejo: un 503 recuperado no contamina el SyntaxError siguiente" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var s: Session = undefined;
    try s.start(alloc, &threaded, &tmp, 20098, "stale", "openai/fake", &.{
        .{ "MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT", "3" },
    });
    defer s.stop();

    try s.waitFor("Run /help for commands");
    // Turno 1: POST#1 = 503 → backoff real (~4 s) → POST#2 = respuesta.
    typeKeys(s.master, "hola\r");
    try s.waitFor("respuesta-tras-503");
    try std.testing.expect(s.alive());

    // Turno 2: POST#3 = 200 con HTML → SyntaxError. Desde este punto la
    // pantalla no vuelve a mostrar «HTTP 503»: el motivo del turno anterior
    // (ya recuperado) no explica el fallo nuevo.
    const mark = s.captured.items.len;
    typeKeys(s.master, "otra\r");
    try s.waitFor("SyntaxError");
    const after = s.captured.items[mark..];
    try std.testing.expect(std.mem.indexOf(u8, after, "HTTP 503") == null);
    try s.quit();
}

test "e2e ruteo-proveedor-y-clave: openrouter viaja con su clave y k3 sin KIMI_API_KEY corta" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Todas las rutas al servidor falso (que registra la cabecera Authorization).
    var s: Session = undefined;
    try s.start(alloc, &threaded, &tmp, 20097, "auth", "openai/fake", &.{
        .{ "OPENAI_API_KEY", "sk-OPENAI-SECRET" },
        .{ "OPENROUTER_API_BASE", "http://127.0.0.1:20097" },
        .{ "OPENROUTER_API_KEY", "or-key" },
    });
    defer s.stop();

    try s.waitFor("Run /help for commands");
    // /model openrouter/qwen/qwen3-coder: el request lleva Bearer or-key y el
    // id pelado del prefijo, nunca la clave de OpenAI.
    typeKeys(s.master, "/model openrouter/qwen/qwen3-coder");
    try settle(alloc, s.master, &s.captured);
    typeKeys(s.master, "\r");
    try settle(alloc, s.master, &s.captured);
    typeKeys(s.master, "hola\r");
    try s.waitFor("respuesta-normal");
    const auth = try miniswe.httpclient.get(alloc, "http://127.0.0.1:20097/auth", .{});
    try std.testing.expectEqualStrings("Bearer or-key|qwen/qwen3-coder", auth.body);

    // /model k3 sin KIMI_API_KEY (opción A del dueño): el turno corta antes
    // de enviar y la pantalla nombra KIMI_API_KEY; el servidor jamás ve la
    // clave de OpenAI (ni POST nuevo).
    const posts_before = try s.posts();
    typeKeys(s.master, "/model k3");
    try settle(alloc, s.master, &s.captured);
    typeKeys(s.master, "\r");
    try settle(alloc, s.master, &s.captured);
    typeKeys(s.master, "otra\r");
    try s.waitFor("KIMI_API_KEY");
    try s.waitFor("falta KIMI_API_KEY para Kimi");
    try std.testing.expectEqual(posts_before, try s.posts());
    const auth2 = try miniswe.httpclient.get(alloc, "http://127.0.0.1:20097/auth", .{});
    try std.testing.expect(std.mem.indexOf(u8, auth2.body, "sk-OPENAI-SECRET") == null);
    try s.quit();
}
