//! CONTRATO integration:cache-call-config — lo que decide si el proveedor
//! reusa el prefijo cacheado, con piezas reales: ThriftyApp + la fábrica de
//! modelos del binario (configWithReasoningEffort + getModel) + transporte
//! HTTP contra un servidor falso que guarda cada request.
//!
//! 1. El resumen de compactación viaja con la MISMA config de llamada que la
//!    conversación (effort y clave de cache). Medido en GLM real: cambiar el
//!    effort sólo en una llamada la deja con 0 tokens cacheados.
//! 2. Con `session_cache_key`, la clave de prompt cache es `thrifty-<id>`:
//!    sigue a la sesión al restaurarla en otra terminal y cambia con /clear.
//!    Sin la opción, manda la clave del proceso (THRIFTY_CACHE_SESSION).
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\n")
    \\        last = body["messages"][-1].get("content")
    \\        if isinstance(last, list): last = "".join(b.get("text", "") for b in last if isinstance(b, dict))
    \\        text = "## Objetivo\nresumen del servidor" if isinstance(last, str) and last.startswith("Resume la conversación") else "LISTO"
    \\        resp = {"id": "x", "object": "chat.completion", "created": 0, "model": body.get("model"),
    \\                "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const FactoryCtx = struct { env: *helpers.EnvMap };

fn makeModel(ctx_ptr: *anyopaque, alloc: std.mem.Allocator, name: []const u8, effort: []const u8) anyerror!miniswe.models.Model {
    const ctx: *FactoryCtx = @ptrCast(@alignCast(ctx_ptr));
    var base_cfg: std.json.ObjectMap = .empty;
    try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
    const cfg = try miniswe.models.configWithReasoningEffort(alloc, .{ .object = base_cfg }, effort);
    const model = try miniswe.models.getModel(alloc, name, &cfg, ctx.env, .{});
    switch (model) {
        .litellm => |m| m.runtime = litellm.defaultRuntime(),
        .litellm_textbased => |m| m.inner.runtime = litellm.defaultRuntime(),
        else => {},
    }
    return model;
}

const World = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    server: std.process.Child,
    dir: []const u8,
    log: []const u8,
    ctx: *FactoryCtx,

    fn init(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, port: u16) !World {
        var threaded = std.Io.Threaded.init(alloc, .{});
        const io = threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_cache.py", .{dir});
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
        const env = try alloc.create(helpers.EnvMap);
        env.* = try helpers.makeEnv(alloc, &.{
            .{ "CLIPROXY_API_BASE", base },
            .{ "THRIFTY_CACHE_SESSION", "clave-del-proceso" },
        });
        const ctx = try alloc.create(FactoryCtx);
        ctx.* = .{ .env = env };
        return .{ .alloc = alloc, .threaded = threaded, .server = server, .dir = dir, .log = log, .ctx = ctx };
    }

    fn deinit(self: *World) void {
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    /// Un modelo de la ruta cliproxy (la que manda prompt_cache_key).
    fn app(self: *World, session_cache_key: bool) !*tui.app.ThriftyApp {
        const name = "claude-opus-5-5";
        return tui.app.ThriftyApp.init(self.alloc, .{
            .model = try makeModel(self.ctx, self.alloc, name, "auto"),
            .model_name = name,
            .model_label = name,
            .model_factory = .{ .ctx = self.ctx, .make = makeModel },
            .context_window = 64_000,
            .system_prompt = "SYSTEM",
            .sessions_dir = try std.fmt.allocPrint(self.alloc, "{s}/sessions", .{self.dir}),
            .session_cache_key = session_cache_key,
            .rows = 30,
            .cols = 100,
        });
    }

    fn bodies(self: *World) ![]std.json.Value {
        const raw = try helpers.readFileAlloc(self.alloc, self.log);
        var out: std.ArrayList(std.json.Value) = .empty;
        var lines = std.mem.tokenizeScalar(u8, raw, '\n');
        while (lines.next()) |line| try out.append(self.alloc, try helpers.parseJson(self.alloc, line));
        return out.items;
    }

    fn last(self: *World) !std.json.Value {
        const all = try self.bodies();
        if (all.len == 0) return error.NoRequest;
        return all[all.len - 1];
    }
};

fn field(body: std.json.Value, key: []const u8) []const u8 {
    const v = body.object.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

/// Texto de un mensaje: string o bloques (Anthropic los promueve a bloques
/// para colgarles cache_control).
fn contentText(alloc: std.mem.Allocator, msg: std.json.Value) ![]const u8 {
    const content = msg.object.get("content") orelse return "";
    switch (content) {
        .string => |text| return text,
        .array => |blocks| {
            var out: std.ArrayList(u8) = .empty;
            for (blocks.items) |block| {
                if (block != .object) continue;
                const text = block.object.get("text") orelse continue;
                if (text == .string) try out.appendSlice(alloc, text.string);
            }
            return out.items;
        },
        else => return "",
    }
}

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn message(a: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "role", .{ .string = role });
    try obj.put(a, "content", .{ .string = content });
    return .{ .object = obj };
}

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

test "el resumen de compactación viaja con el effort y la clave de la conversación" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var world = try World.init(alloc, &tmp, 18815);
    defer world.deinit();

    const app = try world.app(true);
    defer app.deinit();
    try submit(app, "/effort high");
    try submit(app, "hola");
    const turn = try world.last();
    try testing.expectEqualStrings("high", field(turn, "reasoning_effort"));
    const key = try std.fmt.allocPrint(alloc, "thrifty-{s}", .{app.sessionIdForTesting()});
    try testing.expectEqualStrings(key, field(turn, "prompt_cache_key"));

    // Historial grande y compactación: el resumen es OTRA llamada, pero con
    // la misma config que la conversación (antes iba con effort "low").
    // /effort reconstruyó el modelo con su ventana real (1M): se fija una
    // chica para que haya tramo que resumir, como en integration:compaction-app.
    app.opts.context_window = 64_000;
    const filler = try alloc.alloc(u8, 30_000);
    @memset(filler, 'x');
    try app.messages.append(alloc, try message(alloc, "user", filler));
    try app.messages.append(alloc, try message(alloc, "assistant", filler));
    try app.messages.append(alloc, try message(alloc, "user", "petición nueva"));
    try testing.expect(try app.runCompaction(app.model, null));

    const summary = try world.last();
    const msgs = summary.object.get("messages").?.array.items;
    const directive = try contentText(alloc, msgs[msgs.len - 1]);
    if (!std.mem.startsWith(u8, directive, "Resume la conversación")) {
        std.debug.print("\n--- último mensaje del resumen:\n{s}\n", .{try std.json.Stringify.valueAlloc(alloc, msgs[msgs.len - 1], .{})});
        return error.NotTheSummaryRequest;
    }
    try testing.expectEqualStrings("claude-opus-5-5", field(summary, "model"));
    try testing.expectEqualStrings("high", field(summary, "reasoning_effort"));
    try testing.expectEqualStrings(key, field(summary, "prompt_cache_key"));
    // El resumen del servidor sí entró.
    try testing.expect(std.mem.indexOf(u8, app.compaction_state.summary, "resumen del servidor") != null);
}

/// Envejece la última llamada medida: como si el usuario volviera `seconds`
/// después.
fn ageLastCall(alloc: std.mem.Allocator, app: *tui.app.ThriftyApp, seconds: f64) !void {
    var i = app.messages.items.len;
    while (i > 0) {
        i -= 1;
        const msg = &app.messages.items[i];
        if (msg.* != .object) continue;
        const extra = msg.object.getPtr("extra") orelse continue;
        if (extra.* != .object or extra.object.get("prompt_tokens") == null) continue;
        try extra.object.put(alloc, "timestamp", .{ .float = miniswe.fsutil.nowF64() - seconds });
        return;
    }
    return error.NoMeasuredCall;
}

test "el resumen con el cache vivo reusa el prefijo y lleva sus puntos; con el cache vencido va la transcripción y sin puntos" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var world = try World.init(alloc, &tmp, 18817);
    defer world.deinit();

    const filler = try alloc.alloc(u8, 30_000);
    @memset(filler, 'x');

    // ---- Cache vivo: la última llamada acaba de ocurrir ----
    {
        const app = try world.app(true);
        defer app.deinit();
        try submit(app, "hola");
        // La conversación normal lleva puntos de cache (modelo de Anthropic).
        const turn = try std.json.Stringify.valueAlloc(alloc, try world.last(), .{});
        try testing.expect(std.mem.indexOf(u8, turn, "cache_control") != null);

        try app.messages.append(alloc, try message(alloc, "user", filler));
        try app.messages.append(alloc, try message(alloc, "assistant", filler));
        try app.messages.append(alloc, try message(alloc, "user", "petición nueva"));
        try testing.expect(try app.runCompaction(app.model, null));

        const summary = try world.last();
        const msgs = summary.object.get("messages").?.array.items;
        try testing.expect(msgs.len >= 4);
        try testing.expectEqualStrings("system", field(msgs[0], "role"));
        try testing.expect(std.mem.startsWith(u8, try contentText(alloc, msgs[msgs.len - 1]), "Resume la conversación"));
        // El prefijo viaja literal y con puntos: es la forma de leerlo del cache.
        const body = try std.json.Stringify.valueAlloc(alloc, summary, .{});
        try testing.expect(std.mem.indexOf(u8, body, "cache_control") != null);
        try testing.expect(std.mem.indexOf(u8, body, "--- TRANSCRIPCI") == null);
    }

    // ---- Cache vencido: el usuario vuelve 20 minutos después ----
    {
        const app = try world.app(true);
        defer app.deinit();
        try submit(app, "hola");
        try ageLastCall(alloc, app, 1_200);

        try app.messages.append(alloc, try message(alloc, "user", filler));
        try app.messages.append(alloc, try message(alloc, "assistant", filler));
        try app.messages.append(alloc, try message(alloc, "user", "petición nueva"));
        try testing.expect(try app.runCompaction(app.model, null));

        const summary = try world.last();
        const msgs = summary.object.get("messages").?.array.items;
        // Un solo mensaje: la directiva con la transcripción recortada.
        try testing.expectEqual(@as(usize, 1), msgs.len);
        const text = try contentText(alloc, msgs[0]);
        try testing.expect(std.mem.startsWith(u8, text, "Resume la conversación"));
        try testing.expect(std.mem.indexOf(u8, text, "--- TRANSCRIPCI") != null);
        // Sin puntos de cache: es un request de un solo uso y marcarlo hacía
        // que el proveedor lo escribiera en cache para nadie.
        const body = try std.json.Stringify.valueAlloc(alloc, summary, .{});
        try testing.expect(std.mem.indexOf(u8, body, "cache_control") == null);
        // Sigue siendo la misma config de llamada que la conversación.
        try testing.expectEqualStrings("claude-opus-5-5", field(summary, "model"));
        // El resumen del servidor entró igual.
        try testing.expect(std.mem.indexOf(u8, app.compaction_state.summary, "resumen del servidor") != null);

        // El request que sigue (la conversación) vuelve a llevar sus puntos.
        try submit(app, "sigue");
        const next = try std.json.Stringify.valueAlloc(alloc, try world.last(), .{});
        try testing.expect(std.mem.indexOf(u8, next, "cache_control") != null);
    }
}

test "la clave de prompt cache sigue a la sesión: restaurar la conserva, /clear la cambia" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var world = try World.init(alloc, &tmp, 18816);
    defer world.deinit();

    var id: []const u8 = undefined;
    {
        const first = try world.app(true);
        defer first.deinit();
        try submit(first, "hola");
        id = try alloc.dupe(u8, first.savedSessionId().?);
    }
    const key = try std.fmt.allocPrint(alloc, "thrifty-{s}", .{id});
    try testing.expectEqualStrings(key, field(try world.last(), "prompt_cache_key"));

    // Otra terminal: misma sesión → misma clave (misma credencial del gateway).
    const app = try world.app(true);
    defer app.deinit();
    try app.resumeAtStartup(.{ .id = id }, true);
    try submit(app, "sigue");
    const resumed = try world.last();
    try testing.expectEqualStrings(key, field(resumed, "prompt_cache_key"));
    try testing.expectEqualStrings(key, helpers.str(resumed.object.get("metadata").?.object.get("session_id").?));

    // /clear: sesión nueva, clave nueva; /model la conserva.
    try submit(app, "/clear");
    try submit(app, "nuevo");
    const fresh = try std.fmt.allocPrint(alloc, "thrifty-{s}", .{app.savedSessionId().?});
    try testing.expect(!std.mem.eql(u8, key, fresh));
    try testing.expectEqualStrings(fresh, field(try world.last(), "prompt_cache_key"));
    try submit(app, "/model claude-sonnet-5-5");
    try submit(app, "otra");
    const switched = try world.last();
    try testing.expectEqualStrings("claude-sonnet-5-5", field(switched, "model"));
    try testing.expectEqualStrings(fresh, field(switched, "prompt_cache_key"));
}

test "sin session_cache_key manda la clave del proceso, como antes" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var world = try World.init(alloc, &tmp, 18817);
    defer world.deinit();

    const app = try world.app(false);
    defer app.deinit();
    try submit(app, "hola");
    try testing.expectEqualStrings("clave-del-proceso", field(try world.last(), "prompt_cache_key"));
    try submit(app, "/clear");
    try submit(app, "otra");
    try testing.expectEqualStrings("clave-del-proceso", field(try world.last(), "prompt_cache_key"));
}

const VERTEX_CACHE_SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\seq = {"n": 0}
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_DELETE(self):
    \\        with open(log, "a") as f: f.write(json.dumps({"method": "DELETE", "path": self.path}) + "\n")
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"{}")
    \\    def do_PATCH(self):
    \\        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        with open(log, "a") as f: f.write(json.dumps({"method": "PATCH", "path": self.path, "body": json.loads(raw)}) + "\n")
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"{}")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        if self.path.endswith("/cachedContents"):
    \\            seq["n"] += 1
    \\            name = f"projects/p1/locations/global/cachedContents/vtx-{seq['n']}"
    \\            with open(log, "a") as f: f.write(json.dumps({"method": "POST_CACHE", "path": self.path, "name": name, "body": body}) + "\n")
    \\            data = json.dumps({"name": name}).encode()
    \\            self.send_response(200); self.send_header("Content-Type", "application/json")
    \\            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\            return
    \\        with open(log, "a") as f: f.write(json.dumps({"method": "POST_CHAT", "path": self.path, "body": body}) + "\n")
    \\        last = body["messages"][-1].get("content")
    \\        if isinstance(last, list): last = "".join(b.get("text", "") for b in last if isinstance(b, dict))
    \\        text = "## Objetivo\nresumen vertex cacheado" if isinstance(last, str) and last.startswith("Resume la conversación") else "RESPUESTA VERTEX"
    \\        resp = {"id": "v1", "object": "chat.completion", "created": 0, "model": body.get("model"),
    \\                "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}],
    \\                "usage": {"prompt_tokens": 11000, "completion_tokens": 12, "prompt_tokens_details": {"cached_tokens": 10500}}}
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

test "vertex/gemini-4-neon: crea CachedContent explícito, sobrevive pausa >5m sin aviso de expiración y compacta rápido con thinking_level low" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    miniswe.models.gemini_cache.resetForTests();
    defer miniswe.models.gemini_cache.resetForTests();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_vertex_cache.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/vertex_events.jsonl", .{dir});
    try helpers.writeFile(alloc, script, VERTEX_CACHE_SERVER_SCRIPT);

    const port: u16 = 18819;
    const port_str = try std.fmt.allocPrint(alloc, "{d}", .{port});
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port_str, log },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);

    const root_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{root_url}), .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    const vertex_base = try std.fmt.allocPrint(alloc, "{s}/v1/projects/p1/locations/global/endpoints/openapi", .{root_url});
    const env = try alloc.create(helpers.EnvMap);
    env.* = try helpers.makeEnv(alloc, &.{
        .{ "VERTEX_API_BASE", vertex_base },
        .{ "THRIFTY_GEMINI_CACHE_MIN_TOKENS", "1024" },
        .{ "THRIFTY_GEMINI_CACHE_STEP_TOKENS", "8192" },
    });
    const ctx = try alloc.create(FactoryCtx);
    ctx.* = .{ .env = env };

    const name = "vertex/gemini-4-neon";
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = try makeModel(ctx, alloc, name, "xhigh"),
        .model_name = name,
        .model_label = name,
        .model_factory = .{ .ctx = ctx, .make = makeModel },
        .context_window = 64_000,
        .system_prompt = "SYSTEM VERTEX",
        .sessions_dir = try std.fmt.allocPrint(alloc, "{s}/sessions", .{dir}),
        .session_cache_key = true,
        .rows = 30,
        .cols = 100,
    });
    defer app.deinit();

    const filler = try alloc.alloc(u8, 20_000);
    @memset(filler, 'g');
    try app.messages.append(alloc, try message(alloc, "user", filler));
    try app.messages.append(alloc, try message(alloc, "assistant", filler));

    // Turno en xhigh: crea `vtx-1` y manda sólo el sufijo con `cached_content` + `thinking_level: xhigh`.
    try submit(app, "/effort xhigh");
    try submit(app, "analiza el pipeline");

    // Simular pausa de 10 minutos (> 5m del cache implícito): con `CachedContent`
    // activo (TTL 30m), NO debe salir aviso de expiración y el siguiente turno
    // reusa `vtx-1`.
    try ageLastCall(alloc, app, 600);
    try submit(app, "sigue después de 10m");
    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "el cache del proveedor probablemente expiró") == null);

    // Compactación tras otra pausa de 10m: sigue viva en `CachedContent`, reusa
    // el prefijo (`vtx-1`) sin crear un `CachedContent` desechable y baja
    // `thinking_level` a `"low"` para no colgarse en `xhigh`.
    app.opts.context_window = 64_000;
    app.opts.explicit_context_window = 64_000;
    const big = try alloc.alloc(u8, 30_000);
    @memset(big, 'z');
    try app.messages.append(alloc, try message(alloc, "user", big));
    try app.messages.append(alloc, try message(alloc, "assistant", big));
    try app.messages.append(alloc, try message(alloc, "user", "cierre"));
    try ageLastCall(alloc, app, 600);
    try testing.expect(try app.runCompaction(app.model, null));
    try testing.expect(std.mem.indexOf(u8, app.compaction_state.summary, "resumen vertex cacheado") != null);

    // `/clear` libera inmediatamente el `CachedContent` vivo con DELETE.
    try submit(app, "/clear");

    const raw_events = try helpers.readFileAlloc(alloc, log);
    var post_cache_count: usize = 0;
    var delete_count: usize = 0;
    var saw_cached_xhigh = false;
    var saw_cached_summary_low = false;
    var lines = std.mem.tokenizeScalar(u8, raw_events, '\n');
    while (lines.next()) |line| {
        const ev = try helpers.parseJson(alloc, line);
        const method = field(ev, "method");
        if (std.mem.eql(u8, method, "POST_CACHE")) {
            post_cache_count += 1;
        } else if (std.mem.eql(u8, method, "DELETE")) {
            delete_count += 1;
        } else if (std.mem.eql(u8, method, "POST_CHAT")) {
            const b = ev.object.get("body").?;
            const eb = b.object.get("extra_body") orelse continue;
            const g = eb.object.get("google") orelse continue;
            const cc = g.object.get("cached_content") orelse continue;
            if (cc != .string or cc.string.len == 0) continue;
            const tc = g.object.get("thinking_config") orelse continue;
            const tl = field(tc, "thinking_level");
            const chat_msgs = b.object.get("messages").?.array.items;
            const last_txt = try contentText(alloc, chat_msgs[chat_msgs.len - 1]);
            if (std.mem.eql(u8, tl, "xhigh")) saw_cached_xhigh = true;
            if (std.mem.eql(u8, tl, "low") and std.mem.startsWith(u8, last_txt, "Resume la conversación")) {
                saw_cached_summary_low = true;
            }
        }
    }
    if (!saw_cached_summary_low) std.debug.print("\n--- vertex_events.jsonl:\n{s}\n", .{raw_events});
    try testing.expectEqual(@as(usize, 1), post_cache_count);
    try testing.expect(saw_cached_xhigh);
    try testing.expect(saw_cached_summary_low);
    try testing.expect(delete_count >= 1);
}
