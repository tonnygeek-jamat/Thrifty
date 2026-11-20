//! CONTRATO integration:tui-auto-retry — la TUI reintenta sola el paso que
//! falló por un error transitorio (plan «reintentos persistentes»,
//! 2026-11-09). ThriftyApp + LitellmModel con el transporte HTTP real contra
//! un servidor python que se cuelga N veces.
//!
//! Antes: dos timeouts seguidos cerraban el turno con «el turno se cerró;
//! reintenta» y, con el usuario dormido, nada volvía a intentarlo en 8 h
//! (sesión j58y71hh). Ahora:
//! - con la ventana encendida, el mismo turno avisa «reintento automático N
//!   en Ns», vuelve a pedir el paso y llega a la respuesta sin otro submit;
//! - Esc durante la espera cancela («reintento automático cancelado») y el
//!   turno siguiente funciona;
//! - agotada la ventana, el turno se cierra diciendo cuántos reintentos hubo.
//! - (cola de mensajes, 2026-11-13) un mensaje encolado durante la espera no
//!   la corta: sale al cerrar el turno; «enviar ya» sí la corta.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

/// argv: puerto, cuántos POST se cuelgan (30 s) antes de responder bien.
const SERVER_SCRIPT =
    \\import http.server, json, sys, time, os, threading
    \\port, hangs = int(sys.argv[1]), int(sys.argv[2])
    \\count = [0]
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
    \\        self.send(200, str(count[0]).encode())
    \\    def do_POST(self):
    \\        self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        count[0] += 1
    \\        if count[0] <= hangs:
    \\            time.sleep(30)
    \\        return self.send(200, json.dumps(final("respuesta-tras-timeout")).encode())
    \\ppid = os.getppid()
    \\def watchdog():
    \\    while os.getppid() == ppid: time.sleep(0.5)
    \\    os._exit(0)
    \\threading.Thread(target=watchdog, daemon=True).start()
    \\s = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
    \\s.daemon_threads = True
    \\s.serve_forever()
;

fn sleepMs(io: std.Io, ms: i64) void {
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

const Server = struct {
    child: std.process.Child,
    base: []const u8,

    fn start(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, port: u16, hangs: u32) !Server {
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_auto_retry_{d}.py", .{ dir, port });
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        const port_s = try std.fmt.allocPrint(alloc, "{d}", .{port});
        const hangs_s = try std.fmt.allocPrint(alloc, "{d}", .{hangs});
        const child = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port_s, hangs_s },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/count", .{base}), .{})) |r| {
                if (r.status == 200) return .{ .child = child, .base = base };
            } else |_| sleepMs(io, 50);
        }
        return error.ServerNotReady;
    }

    fn posts(self: *const Server, alloc: std.mem.Allocator) !usize {
        const r = try miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/count", .{self.base}), .{});
        return std.fmt.parseInt(usize, r.body, 10);
    }
};

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn noSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn count(hay: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, hay, needle);
}

/// Esc en cuanto empieza la espera de un reintento automático (una vez).
const EscDuringWait = struct {
    app: *tui.app.ThriftyApp = undefined,
    fired: bool = false,

    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.fired or self.app.auto_retry_until_ms == 0) return false;
        self.fired = true;
        return true;
    }
};

const Fixture = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    repo: []const u8,
    server: Server,
    model: *litellm.LitellmModel,

    fn init(alloc: std.mem.Allocator, io: std.Io, tmp: *testing.TmpDir, port: u16, hangs: u32) !Fixture {
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        const server = try Server.start(alloc, io, dir, port, hangs);
        var env = try helpers.makeEnv(alloc, &.{
            .{ "OPENAI_API_BASE", server.base },
            .{ "OPENAI_API_KEY", "fake-key" },
            .{ "MSWEA_SEARCH_TOOL", "bash" },
        });
        var kwargs: std.json.ObjectMap = .empty;
        // 1 s de inactividad: cada POST colgado vence en ~1 s.
        try kwargs.put(alloc, "timeout", .{ .integer = 1 });
        const runtime: litellm.Runtime = .{ .transport = litellm.defaultTransport(), .sleep_fn = noSleep };
        const model = try litellm.LitellmModel.init(alloc, .{
            .model_name = "openai/fake",
            .cost_tracking = "ignore_errors",
            .model_kwargs = .{ .object = kwargs },
        }, &env, runtime);
        return .{ .alloc = alloc, .io = io, .dir = dir, .repo = repo, .server = server, .model = model };
    }

    fn app(self: *Fixture, window_s: u32, base_delay_s: u32, hook: ?*EscDuringWait) !*tui.app.ThriftyApp {
        const a = try tui.app.ThriftyApp.init(self.alloc, .{
            .model = self.model.interface(),
            .model_name = "openai/fake",
            .model_label = "openai/fake",
            .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(self.alloc, .{ .cwd = self.dir }) },
            .cwd = self.dir,
            .home = self.repo,
            .rows = 30,
            .cols = 200,
            .step_limit = 0,
            .tool_rows = .detailed,
            .auto_retry_window_s = window_s,
            .auto_retry_base_delay_s = base_delay_s,
            .cancel_hook = if (hook != null) EscDuringWait.poll else null,
            .cancel_ctx = if (hook) |h| @ptrCast(h) else null,
        });
        if (hook) |h| h.app = a;
        return a;
    }

    fn deinit(self: *Fixture) void {
        self.server.child.kill(self.io);
    }
};

test "un proveedor colgado: el paso se reintenta solo y el mismo turno llega a la respuesta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // POST#1..#4 colgados: dos TimeoutError seguidos del modelo (2 POST cada
    // uno) y el POST#5 responde.
    var fx = try Fixture.init(alloc, io, &tmp, 21861, 4);
    defer fx.deinit();
    const app = try fx.app(60, 0, null);
    defer app.deinit();

    const started = nowMs(io);
    try submit(app, "hola");
    try testing.expect(nowMs(io) - started < 20_000);
    const text = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(text, "API: TimeoutError (sin respuesta en 1s) — reintento automático 1 en 0s"));
    try testing.expect(has(text, "reintento automático 2 en 0s"));
    try testing.expect(has(text, "(Esc cancela)"));
    try testing.expect(has(text, "respuesta-tras-timeout"));
    try testing.expect(!has(text, "el turno se cerró"));
    try testing.expectEqual(@as(usize, 5), try fx.server.posts(alloc));
    try testing.expectEqual(@as(u32, 0), app.auto_retry_attempt);
}

test "Esc durante la espera del reintento cancela y el turno siguiente funciona" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var fx = try Fixture.init(alloc, io, &tmp, 21862, 2);
    defer fx.deinit();
    var hook = EscDuringWait{};
    // Espera base de 30 s: sin el Esc, el test tardaría medio minuto.
    const app = try fx.app(600, 30, &hook);
    defer app.deinit();

    const started = nowMs(io);
    try submit(app, "hola");
    try testing.expect(nowMs(io) - started < 10_000);
    try testing.expect(hook.fired);
    const first = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(first, "reintento automático 1 en 30s"));
    try testing.expect(has(first, "API: TimeoutError (sin respuesta en 1s) — reintento automático cancelado; el turno se cerró"));
    try testing.expectEqual(@as(usize, 2), try fx.server.posts(alloc));

    try submit(app, "otra");
    const second = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(second, "respuesta-tras-timeout"));
    try testing.expectEqual(@as(usize, 3), try fx.server.posts(alloc));
}

test "agotada la ventana, el turno se cierra diciendo cuántos reintentos hubo" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var fx = try Fixture.init(alloc, io, &tmp, 21863, 999);
    defer fx.deinit();
    // Ventana de 1 s: el primer fallo reintenta; el segundo (~2 s después)
    // ya la pasó.
    const app = try fx.app(1, 0, null);
    defer app.deinit();

    try submit(app, "hola");
    const text = try app.transcriptTextForTesting(alloc);
    try testing.expectEqual(@as(usize, 1), count(text, "reintento automático 1 en 0s"));
    try testing.expect(has(text, "— el turno se cerró tras 1 reintento automático en "));
    try testing.expect(has(text, "; reintenta"));
    try testing.expectEqual(@as(usize, 4), try fx.server.posts(alloc));
}

test "con la ventana apagada (0) el turno se cierra como antes" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var fx = try Fixture.init(alloc, io, &tmp, 21864, 2);
    defer fx.deinit();
    const app = try fx.app(0, 0, null);
    defer app.deinit();

    try submit(app, "hola");
    const text = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(text, "API: TimeoutError (sin respuesta en 1s) — el turno se cerró; reintenta"));
    try testing.expect(!has(text, "reintento automático"));
    try testing.expectEqual(@as(usize, 2), try fx.server.posts(alloc));
}

/// Teclea `bytes` en cuanto empieza la espera de un reintento automático.
const TypeDuringWait = struct {
    app: *tui.app.ThriftyApp = undefined,
    io: std.Io,
    bytes: []const u8,
    typed_at_ms: i64 = 0,

    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.typed_at_ms != 0 or self.app.auto_retry_until_ms == 0) return false;
        self.typed_at_ms = nowMs(self.io);
        self.app.handleTurnInput(self.bytes);
        return false;
    }
};

fn commitOnce(app: *tui.app.ThriftyApp) !void {
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
}

test "un mensaje encolado durante la espera del reintento no la corta y sale al cerrar el turno" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var fx = try Fixture.init(alloc, io, &tmp, 21865, 2);
    defer fx.deinit();
    // Espera base de 4 s.
    const app = try fx.app(600, 4, null);
    defer app.deinit();
    var hook = TypeDuringWait{ .app = app, .io = io, .bytes = "después revisa el log\r" };
    app.opts.cancel_hook = TypeDuringWait.poll;
    app.opts.cancel_ctx = &hook;

    try submit(app, "hola");
    try testing.expect(hook.typed_at_ms != 0);
    // La espera corrió entera aunque había un mensaje en cola.
    try testing.expect(nowMs(io) - hook.typed_at_ms >= 3_500);
    const text = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(text, "reintento automático 1 en 4s"));
    try testing.expect(has(text, "respuesta-tras-timeout"));
    try testing.expect(!has(text, "después revisa el log"));
    try testing.expectEqual(@as(usize, 3), try fx.server.posts(alloc));
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());

    // Al cerrar el turno, el mensaje sale como un prompt nuevo.
    try commitOnce(app);
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
    try testing.expectEqual(@as(usize, 4), try fx.server.posts(alloc));
    try testing.expect(has(try app.transcriptTextForTesting(alloc), "después revisa el log"));
}

test "«enviar ya» durante la espera del reintento la corta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var fx = try Fixture.init(alloc, io, &tmp, 21866, 2);
    defer fx.deinit();
    // Espera base de 30 s: sin el corte, el test tardaría medio minuto.
    const app = try fx.app(600, 30, null);
    defer app.deinit();
    var hook = TypeDuringWait{ .app = app, .io = io, .bytes = "mejor prueba otra cosa\r\r" };
    app.opts.cancel_hook = TypeDuringWait.poll;
    app.opts.cancel_ctx = &hook;

    try submit(app, "hola");
    try testing.expect(hook.typed_at_ms != 0);
    try testing.expect(nowMs(io) - hook.typed_at_ms < 10_000);
    const text = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(text, "reintento automático 1 en 30s"));
    try testing.expect(has(text, "mejor prueba otra cosa"));
    try testing.expect(has(text, "respuesta-tras-timeout"));
    try testing.expect(!has(text, "el turno se cerró"));
    try testing.expectEqual(@as(usize, 3), try fx.server.posts(alloc));
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
}
