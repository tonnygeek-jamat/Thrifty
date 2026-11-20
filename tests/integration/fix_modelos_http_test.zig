//! CONTRATO integration:fix-modelos-http — arreglos de la auditoría en la
//! capa HTTP de los modelos, con piezas reales: ThriftyApp + LitellmModel con
//! el transporte HTTP de verdad contra servidores python locales.
//!
//! - body-no-objeto-panic: un 200 con `[]` cierra el turno con el aviso
//!   «InvalidProviderResponse» (antes: panic del proceso) y el turno
//!   siguiente funciona.
//! - sin-timeout-http: con `model_kwargs.timeout` un servidor que acepta y no
//!   responde corta el query con TimeoutError tras dos intentos (antes:
//!   «Thinking» para siempre); la TUI avisa y el turno siguiente funciona.
//! - errores-proveedor-mal-atribuidos: un 401 por la ruta z.ai nombra
//!   GLM_API_KEY y no al gateway local; por cliproxy sigue la nota del
//!   gateway; un 400 enseña el mensaje del proveedor; un 503 directo dice que
//!   el proveedor no está disponible.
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

/// Servidor guionado: `mode` elige el guion. Cuenta los POST (GET /count).
/// - noobj: POST#1 → 200 `[]`; después, respuesta válida.
/// - hang: POST#1..#4 no responden en 30 s; después, respuesta válida.
/// - errors: el último mensaje de usuario elige status y cuerpo.
/// - stale: POST#1 → 503, POST#2 → respuesta válida, POST#3 → 200 con HTML
///   (después, respuesta válida): un 503 recuperado y un SyntaxError real.
/// - auth: además registra la última cabecera Authorization y el model del
///   body (GET /auth devuelve "auth|model" del último POST).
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
    \\            if n <= 4:
    \\                time.sleep(30)
    \\            return self.send(200, json.dumps(final("respuesta-tras-timeout")).encode())
    \\        if mode == "retry":
    \\            last = [m for m in body["messages"] if m.get("role") == "user"][-1].get("content", "")
    \\            if not isinstance(last, str): last = json.dumps(last)
    \\            if "caso-422" in last:
    \\                return self.send(422, json.dumps({"error": {"message": "unprocessable"}}).encode())
    \\            if "caso-quota" in last:
    \\                return self.send(429, json.dumps({"error": {"code": "1113", "message": "insufficient balance"}}, indent=2).encode())
    \\            if n == 1: return self.send(503, json.dumps({"error": {"message": "overloaded"}}).encode())
    \\            return self.send(200, json.dumps(final("respuesta-tras-503")).encode())
    \\        if mode == "stale":
    \\            if n == 1: return self.send(503, json.dumps({"error": {"message": "overloaded"}}).encode())
    \\            if n == 3: return self.send(200, b"<html>bad gateway</html>")
    \\            return self.send(200, json.dumps(final("respuesta-tras-503")).encode())
    \\        last = [m for m in body["messages"] if m.get("role") == "user"][-1].get("content", "")
    \\        if not isinstance(last, str): last = json.dumps(last)
    \\        if "caso-401" in last:
    \\            return self.send(401, json.dumps({"error": {"message": "invalid api key", "type": "auth"}}, indent=2).encode())
    \\        if "caso-400" in last:
    \\            return self.send(400, json.dumps({"error": {"message": "bad temperature"}}).encode())
    \\        if "caso-503" in last:
    \\            return self.send(503, json.dumps({"error": {"message": "overloaded"}}).encode())
    \\        return self.send(200, json.dumps(final("respuesta-normal")).encode())
    \\ppid = os.getppid()
    \\def watchdog():
    \\    # Si el test muere (panic, kill), el servidor no se queda escuchando.
    \\    while os.getppid() == ppid: time.sleep(0.5)
    \\    os._exit(0)
    \\threading.Thread(target=watchdog, daemon=True).start()
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

fn sleepMs(io: std.Io, ms: i64) void {
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

const Server = struct {
    child: std.process.Child,
    base: []const u8,

    fn start(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, port: u16, mode: []const u8) !Server {
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_{s}.py", .{ dir, mode });
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        const port_s = try std.fmt.allocPrint(alloc, "{d}", .{port});
        const child = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port_s, mode },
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

fn makeApp(alloc: std.mem.Allocator, dir: []const u8, home: []const u8, model: miniswe.models.Model, name: []const u8) !*tui.app.ThriftyApp {
    return tui.app.ThriftyApp.init(alloc, .{
        .model = model,
        .model_name = name,
        .model_label = name,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir }) },
        .cwd = dir,
        .home = home,
        .rows = 30,
        .cols = 160,
        .step_limit = 0,
        .tool_rows = .detailed,
    });
}

fn noSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Lo que el transcript ganó desde `before`.
fn since(after: []const u8, before: []const u8) []const u8 {
    if (after.len >= before.len and std.mem.startsWith(u8, after, before)) return after[before.len..];
    return after;
}

test "body-no-objeto-panic: un 200 con `[]` cierra el turno con aviso y el siguiente responde" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    var server = try Server.start(alloc, io, dir, 20081, "noobj");
    defer server.child.kill(io);

    var env = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", server.base },
        .{ "OPENAI_API_KEY", "fake-key" },
        .{ "MSWEA_SEARCH_TOOL", "bash" },
    });
    var cfg_obj: std.json.ObjectMap = .empty;
    try cfg_obj.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
    const cfg: std.json.Value = .{ .object = cfg_obj };
    const model = try miniswe.models.getModel(alloc, "openai/fake", &cfg, &env, .{});
    const app = try makeApp(alloc, dir, repo, model, "openai/fake");
    defer app.deinit();

    try submit(app, "hola");
    const first = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(first, "API: InvalidProviderResponse (HTTP 200)"));
    // Sin reintento: un solo POST para ese turno.
    try testing.expectEqual(@as(usize, 1), try server.posts(alloc));
    try testing.expectEqualStrings("HTTP 200: []", model.lastProviderErrorText());

    // La app sigue viva y el turno siguiente llega a la respuesta.
    try submit(app, "otra");
    const second = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(since(second, first), "respuesta-valida"));
}

test "sin-timeout-http: un proveedor colgado corta el query con TimeoutError y la TUI sigue" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    var server = try Server.start(alloc, io, dir, 20082, "hang");
    defer server.child.kill(io);

    var env = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", server.base },
        .{ "OPENAI_API_KEY", "fake-key" },
        .{ "MSWEA_SEARCH_TOOL", "bash" },
    });
    var kwargs: std.json.ObjectMap = .empty;
    try kwargs.put(alloc, "timeout", .{ .integer = 1 });
    const runtime: litellm.Runtime = .{ .transport = litellm.defaultTransport(), .sleep_fn = noSleep };
    const opts: litellm.Options = .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
        .model_kwargs = .{ .object = kwargs },
    };

    // El modelo solo: dos POST colgados → TimeoutError en < 5 s.
    const direct = try litellm.LitellmModel.init(alloc, opts, &env, runtime);
    var ib = miniswe.exceptions.InterruptBuffer{};
    var user: std.json.ObjectMap = .empty;
    try user.put(alloc, "role", .{ .string = "user" });
    try user.put(alloc, "content", .{ .string = "hola" });
    const started = nowMs(io);
    try testing.expectError(error.TimeoutError, direct.query(alloc, &.{.{ .object = user }}, &ib));
    try testing.expect(nowMs(io) - started < 5_000);
    try testing.expectEqual(@as(usize, 2), try server.posts(alloc));
    try testing.expectEqualStrings("Timeout: sin respuesta en 1s", direct.lastProviderErrorText());

    // En la TUI: el turno cierra con el aviso (POST 3 y 4 colgados) y, cuando
    // el servidor vuelve a responder, el turno siguiente funciona.
    const m = try litellm.LitellmModel.init(alloc, opts, &env, runtime);
    const app = try makeApp(alloc, dir, repo, m.interface(), "openai/fake");
    defer app.deinit();
    const turn_started = nowMs(io);
    try submit(app, "hola");
    try testing.expect(nowMs(io) - turn_started < 10_000);
    const first = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(first, "API: TimeoutError (sin respuesta en 1s) — el turno se cerró; reintenta"));
    try testing.expectEqual(@as(usize, 4), try server.posts(alloc));

    try submit(app, "otra");
    const second = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(since(second, first), "respuesta-tras-timeout"));
}

/// Un turno con `model_name` en una app nueva; devuelve lo que el turno
/// escribió en el transcript.
fn turnText(alloc: std.mem.Allocator, dir: []const u8, home: []const u8, env: *helpers.EnvMap, model_name: []const u8, prompt: []const u8) ![]const u8 {
    var cfg_obj: std.json.ObjectMap = .empty;
    try cfg_obj.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
    const cfg: std.json.Value = .{ .object = cfg_obj };
    const model = try miniswe.models.getModel(alloc, model_name, &cfg, env, .{});
    const app = try makeApp(alloc, dir, home, model, model_name);
    defer app.deinit();
    const before = try app.transcriptTextForTesting(alloc);
    try submit(app, prompt);
    const after = try app.transcriptTextForTesting(alloc);
    return since(after, before);
}

test "errores-proveedor-mal-atribuidos: la nota del aviso sigue la ruta y nombra la clave" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    var server = try Server.start(alloc, io, dir, 20083, "errors");
    defer server.child.kill(io);

    var env = try helpers.makeEnv(alloc, &.{
        .{ "ZAI_API_BASE", server.base },
        .{ "CLIPROXY_API_BASE", server.base },
        .{ "GLM_API_KEY", "fake" },
        .{ "MSWEA_SEARCH_TOOL", "bash" },
        .{ "MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT", "1" },
    });

    // 401 por z.ai con clave: z.ai la rechazó, con el mensaje del cuerpo
    // (JSON con sangría) y sin culpar al gateway local.
    const zai_401 = try turnText(alloc, dir, repo, &env, "zai/glm-5.3-flash", "caso-401");
    try testing.expect(has(zai_401, "z.ai rechazó GLM_API_KEY (HTTP 401: invalid api key)"));
    try testing.expect(!has(zai_401, "gateway local"));
    try testing.expect(!has(zai_401, "reintenta"));

    // Sin la clave: dice cuál falta.
    var no_key = try helpers.makeEnv(alloc, &.{
        .{ "ZAI_API_BASE", server.base },
        .{ "MSWEA_SEARCH_TOOL", "bash" },
        .{ "MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT", "1" },
    });
    const zai_missing = try turnText(alloc, dir, repo, &no_key, "zai/glm-5.3-flash", "caso-401");
    try testing.expect(has(zai_missing, "falta GLM_API_KEY"));
    try testing.expect(!has(zai_missing, "gateway local"));

    // Por el gateway (cliproxy) la nota de siempre.
    const proxy_401 = try turnText(alloc, dir, repo, &env, "claude-opus-5-5", "caso-401");
    try testing.expect(has(proxy_401, "el gateway local no tiene credencial viva para este modelo"));

    // 400: el mensaje del proveedor, sin sugerir reintentar.
    const bad_400 = try turnText(alloc, dir, repo, &env, "zai/glm-5.3-flash", "caso-400");
    try testing.expect(has(bad_400, "API: UnsupportedParamsError (HTTP 400: bad temperature) — el turno se cerró"));
    try testing.expect(!has(bad_400, "reintenta"));

    // 503 directo: el proveedor no está disponible (no el gateway).
    const down_503 = try turnText(alloc, dir, repo, &env, "zai/glm-5.3-flash", "caso-503");
    try testing.expect(has(down_503, "el proveedor no está disponible o está saturado (HTTP 503: overloaded)"));
    try testing.expect(!has(down_503, "gateway"));
}

test "provider-error-text-viejo: un 503 recuperado no explica el SyntaxError del turno siguiente" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    var server = try Server.start(alloc, io, dir, 20094, "stale");
    defer server.child.kill(io);

    var env = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", server.base },
        .{ "OPENAI_API_KEY", "fake-key" },
        .{ "MSWEA_SEARCH_TOOL", "bash" },
    });
    const runtime: litellm.Runtime = .{ .transport = litellm.defaultTransport(), .sleep_fn = noSleep };
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
    }, &env, runtime);
    const app = try makeApp(alloc, dir, repo, model.interface(), "openai/fake");
    defer app.deinit();

    // Turno 1: 503 → reintento (sin espera real) → respuesta. Sin aviso: el
    // turno terminó bien y el texto del 503 quedó sólo en el modelo.
    try submit(app, "hola");
    const first = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(first, "respuesta-tras-503"));
    try testing.expect(!has(first, "API:"));
    try testing.expect(std.mem.startsWith(u8, model.lastProviderErrorText(), "HTTP 503: "));

    // Turno 2: 200 con HTML → SyntaxError. El aviso explica ESTE fallo, no
    // arrastra el «HTTP 503» del turno anterior (antes: slice sin dueño que
    // la compactación/liberación dejaba colgando y ensuciaba el turno siguiente).
    try submit(app, "otra");
    const second = try app.transcriptTextForTesting(alloc);
    const turn2 = since(second, first);
    try testing.expect(has(turn2, "SyntaxError"));
    try testing.expect(!has(turn2, "HTTP 503"));
    try testing.expectEqualStrings("", model.lastProviderErrorText());
}

test "provider-error-text-viejo: la compactación con un 503 recuperado no envenena el turno siguiente" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    var server = try Server.start(alloc, io, dir, 20095, "stale");
    defer server.child.kill(io);

    var env = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", server.base },
        .{ "OPENAI_API_KEY", "fake-key" },
        .{ "MSWEA_SEARCH_TOOL", "bash" },
    });
    const runtime: litellm.Runtime = .{ .transport = litellm.defaultTransport(), .sleep_fn = noSleep };
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
    }, &env, runtime);
    // Ventana chica (40k) para que una compactación manual tenga tramo que
    // resumir con sólo unos mensajes grandes.
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .model_name = "openai/fake",
        .model_label = "openai/fake",
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir }) },
        .cwd = dir,
        .home = repo,
        .rows = 30,
        .cols = 160,
        .step_limit = 0,
        .tool_rows = .detailed,
        .context_window = 40_000,
    });
    defer app.deinit();
    for (0..2) |_| {
        const filler = try alloc.alloc(u8, 20_000);
        @memset(filler, 'a');
        var msg: std.json.ObjectMap = .empty;
        try msg.put(alloc, "role", .{ .string = "user" });
        try msg.put(alloc, "content", .{ .string = filler });
        try app.messages.append(alloc, .{ .object = msg });
    }

    // La compactación pasa una arena TEMPORAL a model.query (POST 1 = 503,
    // POST 2 = resumen): con el código viejo el texto del 503 quedaba apuntando
    // a esa arena liberada.
    _ = app.runCompaction(model.interface(), null) catch {};
    try testing.expectEqual(@as(usize, 2), try server.posts(alloc));
    const first = try app.transcriptTextForTesting(alloc);

    // El turno siguiente (POST 3 = 200 con HTML) explica su propio fallo.
    try submit(app, "hola");
    const second = try app.transcriptTextForTesting(alloc);
    const turn = since(second, first);
    try testing.expect(has(turn, "SyntaxError"));
    try testing.expect(!has(turn, "HTTP 503"));
}

test "ruteo-proveedor-y-clave: /model manda cada prefijo a su base y su clave; un typo se rechaza" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    var server = try Server.start(alloc, io, dir, 20096, "auth");
    defer server.child.kill(io);

    // TODAS las bases al servidor falso: ningún request sale de la máquina.
    var env = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", server.base },
        .{ "ZAI_API_BASE", server.base },
        .{ "KIMI_API_BASE", server.base },
        .{ "CLIPROXY_API_BASE", server.base },
        .{ "OPENROUTER_API_BASE", server.base },
        .{ "GEMINI_API_BASE", server.base },
        .{ "OPENAI_API_KEY", "sk-OPENAI-SECRET" },
        .{ "GEMINI_API_KEY", "gem-key" },
        .{ "KIMI_API_KEY", "kimi-key" },
        .{ "MSWEA_SEARCH_TOOL", "bash" },
    });

    // Fábrica real (como mini_tui): getModel sobre la config compartida, con
    // el transporte real y sleep no-op, contando las construcciones.
    const FactoryCtx = struct {
        alloc: std.mem.Allocator,
        env: *helpers.EnvMap,
        base_cfg: std.json.Value,
        makes: usize = 0,
        fn make(ctx_ptr: *anyopaque, a: std.mem.Allocator, name: []const u8, effort: []const u8) anyerror!miniswe.models.Model {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.makes += 1;
            const cfg = try miniswe.models.configWithReasoningEffort(a, self.base_cfg, effort);
            const rebuilt = try miniswe.models.getModel(a, name, &cfg, self.env, .{});
            switch (rebuilt) {
                .litellm => |m| m.runtime = .{ .transport = litellm.defaultTransport(), .sleep_fn = noSleep },
                .litellm_textbased => |m| m.inner.runtime = .{ .transport = litellm.defaultTransport(), .sleep_fn = noSleep },
                else => {},
            }
            return rebuilt;
        }
    };
    var cfg_obj: std.json.ObjectMap = .empty;
    try cfg_obj.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
    var fctx = FactoryCtx{ .alloc = alloc, .env = &env, .base_cfg = .{ .object = cfg_obj } };
    const start_model = try miniswe.models.getModel(alloc, "openai/fake", &.{ .object = cfg_obj }, &env, .{});
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = start_model,
        .model_name = "openai/fake",
        .model_label = "openai/fake",
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir }) },
        .cwd = dir,
        .home = repo,
        .rows = 30,
        .cols = 160,
        .step_limit = 0,
        .tool_rows = .detailed,
        .model_factory = .{ .ctx = &fctx, .make = FactoryCtx.make },
    });
    defer app.deinit();

    // /model gemini/gemini-x + mensaje: el servidor recibe Bearer gem-key en
    // /chat/completions y el model pelado «gemini-x».
    try submit(app, "/model gemini/gemini-x");
    try submit(app, "hola");
    var first = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(since(first, ""), "respuesta-normal"));
    const auth = try miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/auth", .{server.base}), .{});
    try testing.expectEqualStrings("Bearer gem-key|gemini-x", auth.body);
    try testing.expectEqual(@as(usize, 1), fctx.makes);

    // /model glm-5.4 (typo): rechazo con sugerencia, sin reconstruir y sin
    // ningún POST nuevo con la clave de OpenAI.
    const posts_before = try server.posts(alloc);
    try submit(app, "/model glm-5.4");
    first = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(first, "modelo desconocido: glm-5.4"));
    try testing.expect(has(first, "openai/glm-5.4"));
    try testing.expect(std.mem.indexOf(u8, first, "quisiste decir glm-5.") != null);
    try testing.expectEqual(@as(usize, 1), fctx.makes);
    try testing.expectEqual(posts_before, try server.posts(alloc));

    // El modelo sigue siendo gemini: el turno siguiente responde con gem-key.
    try submit(app, "otra");
    const second = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(since(second, first), "respuesta-normal"));
    const auth2 = try miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/auth", .{server.base}), .{});
    try testing.expectEqualStrings("Bearer gem-key|gemini-x", auth2.body);
}

/// Sleep que fotografía el RetryStatus publicado durante la espera del
/// reintento (el mismo mecanismo que lee el footer).
const RetrySnap = struct {
    seconds: f64 = 0,
    attempt: u32 = 0,
    max: u32 = 0,
    status: u16 = 0,
    reason: miniswe.exceptions.RetryReason = .none,
    retry_ptr: ?*const miniswe.exceptions.RetryStatus = null,

    fn sleep(ctx: ?*anyopaque, seconds: f64) void {
        const self: *RetrySnap = @ptrCast(@alignCast(ctx.?));
        const r: *const miniswe.exceptions.RetryStatus = self.retry_ptr.?;
        self.seconds = seconds;
        self.attempt = r.attempt.load(.acquire);
        self.max = r.max.load(.acquire);
        self.status = r.status.load(.acquire);
        self.reason = r.reason.load(.acquire);
    }
};

test "politica-reintentos: un 503 recuperado publica el reintento que el footer pinta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    var server = try Server.start(alloc, io, dir, 20099, "retry");
    defer server.child.kill(io);

    var env = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", server.base },
        .{ "OPENAI_API_KEY", "fake-key" },
        .{ "MSWEA_SEARCH_TOOL", "bash" },
        .{ "MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT", "3" },
    });
    var snap = RetrySnap{};
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
    }, &env, .{ .transport = litellm.defaultTransport(), .sleep_fn = RetrySnap.sleep, .sleep_ctx = &snap });
    const app = try makeApp(alloc, dir, repo, model.interface(), "openai/fake");
    defer app.deinit();
    snap.retry_ptr = &app.ib.retry;

    // Turno: POST#1 503 → reintento (sin espera real) → POST#2 respuesta.
    try submit(app, "hola");
    const first = try app.transcriptTextForTesting(alloc);
    try testing.expect(has(first, "respuesta-tras-503"));
    try testing.expect(!has(first, "API:"));
    try testing.expectEqual(@as(usize, 2), try server.posts(alloc));

    // Durante la espera el transporte publicó el reintento (lo que el hilo de
    // render lee con sus átomos).
    try testing.expectEqual(@as(u32, 1), snap.attempt);
    try testing.expectEqual(@as(u32, 3), snap.max);
    try testing.expectEqual(@as(u16, 503), snap.status);
    try testing.expect(miniswe.exceptions.RetryReason.http == snap.reason);
    // Y al terminar el turno no queda estado (el label se apaga).
    try testing.expectEqual(@as(u32, 0), app.ib.retry.attempt.load(.acquire));

    // El footer pinta el label de reintento a partir de ese estado: se
    // reproducen los valores fotografiados y se pide el planner input.
    // Con wait_until_ms == 0 (intento ya en vuelo), no muestra "en 0s".
    app.ib.retry.publish(snap.attempt, snap.max, 0, snap.status, snap.reason);
    app.thinking = true;
    const label = app.footerPlannerInput().active_label;
    try testing.expect(label != null);
    try testing.expect(std.mem.indexOf(u8, label.?, "reintentando 1/3") != null);
    try testing.expect(std.mem.indexOf(u8, label.?, "HTTP 503") != null);
    try testing.expect(std.mem.indexOf(u8, label.?, "en 0s") == null);

    // Con backoff activo (wait_until_ms > 0), sí muestra el temporizador "en Xs".
    app.ib.retry.publish(snap.attempt, snap.max, 2500, snap.status, snap.reason);
    const waiting_label = app.footerPlannerInput().active_label;
    try testing.expect(waiting_label != null);
    try testing.expect(std.mem.indexOf(u8, waiting_label.?, "reintentando 1/3 en ") != null);
    try testing.expect(std.mem.indexOf(u8, waiting_label.?, "HTTP 503") != null);
    app.ib.retry.clear();
    app.thinking = false;
}

test "politica-reintentos: 422 para a la primera; la cuota 1113 de z.ai no se reintenta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    var server = try Server.start(alloc, io, dir, 20100, "retry");
    defer server.child.kill(io);

    var env = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", server.base },
        .{ "ZAI_API_BASE", server.base },
        .{ "OPENAI_API_KEY", "fake-key" },
        .{ "GLM_API_KEY", "fake" },
        .{ "MSWEA_SEARCH_TOOL", "bash" },
    });

    // 422: un solo POST y el aviso con el mensaje del cuerpo.
    const t422 = try turnText(alloc, dir, repo, &env, "openai/fake", "caso-422");
    try testing.expect(has(t422, "API: BadRequestError (HTTP 422: unprocessable) — el turno se cerró"));
    try testing.expect(!has(t422, "reintenta"));
    try testing.expectEqual(@as(usize, 1), try server.posts(alloc));

    // 429 con código 1113 por la ruta zai: un solo POST y aviso de cuota con
    // el mensaje real del proveedor, sin invitar a reintentar.
    const tquota = try turnText(alloc, dir, repo, &env, "zai/glm-5.3-flash", "caso-quota");
    try testing.expect(has(tquota, "el plan de esa cuenta no incluye este modelo"));
    try testing.expect(has(tquota, "(HTTP 429: insufficient balance)"));
    try testing.expect(!has(tquota, "reintenta"));
    try testing.expectEqual(@as(usize, 2), try server.posts(alloc));
}
