//! CONTRATO unit:fix-modelos-http — arreglos de la auditoría en la capa HTTP
//! de los modelos.
//!
//! - body-no-objeto-panic: un 200 cuyo JSON no es objeto (`[]`, `null`,
//!   `"x"`, `42`) tumbaba el proceso con un panic en las cuatro clases HTTP.
//!   Ahora es error.InvalidProviderResponse con el cuerpo en el texto de
//!   error, sin reintento.
//! - sin-timeout-http: `timeout_seconds` era código muerto; un proveedor que
//!   aceptaba y no respondía dejaba el turno en «Thinking» para siempre. Ahora
//!   hay plazo total (model_kwargs.timeout > THRIFTY_HTTP_TIMEOUT > 600 s) y
//!   como mucho un reintento por timeout.
//! - errores-proveedor-mal-atribuidos: un 401/503 de una ruta directa (z.ai)
//!   culpaba al «gateway local», un 400 no decía el mensaje del proveedor y
//!   el JSON con espacios perdía el "message". Ahora la nota depende de la
//!   ruta y nombra la clave.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const httpclient = miniswe.httpclient;
const exceptions = miniswe.exceptions;
const models = miniswe.models;
const litellm = models.litellm;
const litellm_response = models.litellm_response;
const providers = models.providers;
const registry = models.model_registry;
const guard = models.response_guard;
const testing = std.testing;

// ---------- utilidades ----------

/// Transporte falso: responde siempre lo mismo (o falla con `fail`), cuenta
/// las llamadas y guarda el último request.
const FakeTransport = struct {
    status: u16 = 200,
    body: []const u8 = "",
    fail: ?anyerror = null,
    calls: usize = 0,
    last: ?litellm.Request = null,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last = .{
            .url = try alloc.dupe(u8, req.url),
            .body = try alloc.dupe(u8, req.body),
            .timeout_s = req.timeout_s,
        };
        if (self.fail) |e| return e;
        return .{ .status = self.status, .body = try alloc.dupe(u8, self.body) };
    }

    fn runtime(self: *FakeTransport) litellm.Runtime {
        return .{ .transport = .{ .ctx = self, .call = call }, .sleep_fn = countSleep };
    }
};

var sleeps: usize = 0;
fn countSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
    sleeps += 1;
}

fn userMessages(a: std.mem.Allocator) ![]const std.json.Value {
    var user: std.json.ObjectMap = .empty;
    try user.put(a, "role", .{ .string = "user" });
    try user.put(a, "content", .{ .string = "hola" });
    const out = try a.alloc(std.json.Value, 1);
    out[0] = .{ .object = user };
    return out;
}

const VALID_CHAT =
    \\{"id":"x","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"hecho","tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{\"command\":\"echo hola\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"cost":0.01}}
;

const VALID_TEXT =
    \\{"id":"x","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"```mswea_bash_command\necho hola\n```"},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"cost":0.01}}
;

const VALID_RESPONSE =
    \\{"id":"r","object":"response","output":[{"type":"function_call","call_id":"c1","name":"bash","arguments":"{\"command\":\"echo hola\"}"}],"usage":{"input_tokens":3,"output_tokens":2,"cost":0.01}}
;

const NOT_OBJECTS = [_][]const u8{ "[]", "null", "\"x\"", "42", "true" };

fn sleepMs(ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

fn nowMs() i64 {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    const ts = std.Io.Clock.awake.now(t.io());
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

fn raiseAfter(flag: *std.atomic.Value(bool), ms: i64) void {
    sleepMs(ms);
    flag.store(true, .release);
}

// =====================================================================
// body-no-objeto-panic
// =====================================================================

test "body-no-objeto-panic: parseObject rechaza JSON válido que no es objeto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (NOT_OBJECTS) |body| {
        try testing.expectError(error.InvalidProviderResponse, guard.parseObject(a, body));
    }
    const ok = try guard.parseObject(a, "{\"choices\":[]}");
    try testing.expect(ok == .object);
    // Los errores de sintaxis siguen siendo los de std (un 200 con HTML).
    const html = guard.parseObject(a, "<html>bad gateway</html>");
    if (html) |_| return error.TestExpectedError else |e| try testing.expect(e != error.InvalidProviderResponse);
    const empty = guard.parseObject(a, "");
    if (empty) |_| return error.TestExpectedError else |e| try testing.expect(e != error.InvalidProviderResponse);
}

test "body-no-objeto-panic: el extracto del cuerpo no corta un carácter UTF-8" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 600 bytes de "ñ" (2 bytes cada una) precedidos de un byte: el corte en
    // 512 caería a la mitad de una "ñ".
    var body: std.ArrayList(u8) = .empty;
    try body.append(a, '"');
    for (0..300) |_| try body.appendSlice(a, "ñ");
    try body.append(a, '"');
    const text = try guard.invalidBodyText(a, body.items);
    try testing.expect(std.mem.startsWith(u8, text, "HTTP 200: \""));
    try testing.expect(std.unicode.utf8ValidateSlice(text));
    try testing.expect(text.len <= "HTTP 200: ".len + guard.excerpt_max);
    try testing.expectEqualStrings("ab", guard.utf8Prefix("abc", 2));
    try testing.expectEqualStrings("a", guard.utf8Prefix("añ", 2));
}

test "body-no-objeto-panic: LitellmModel con 200 `[]` devuelve InvalidProviderResponse sin reintentar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    for (NOT_OBJECTS) |body| {
        var ft = FakeTransport{ .body = body };
        sleeps = 0;
        const m = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, ft.runtime());
        var ib = exceptions.InterruptBuffer{};
        try testing.expectError(error.InvalidProviderResponse, m.query(a, msgs, &ib));
        try testing.expectEqual(@as(usize, 1), ft.calls);
        try testing.expectEqual(@as(usize, 0), sleeps);
        const expected = try std.fmt.allocPrint(a, "HTTP 200: {s}", .{body});
        try testing.expectEqualStrings(expected, m.lastProviderErrorText());
        // La interfaz del arnés expone el mismo texto.
        try testing.expectEqualStrings(expected, m.interface().lastProviderErrorText());
    }
    // Control: un objeto válido sigue devolviendo el mensaje con acciones.
    var ok_t = FakeTransport{ .body = VALID_CHAT };
    const ok_m = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .search_tool = .bash }, null, ok_t.runtime());
    var ib = exceptions.InterruptBuffer{};
    const msg = try ok_m.query(a, msgs, &ib);
    try testing.expectEqualStrings("assistant", msg.object.get("role").?.string);
    try testing.expectEqualStrings("", ok_m.lastProviderErrorText());
}

test "body-no-objeto-panic: LitellmTextbasedModel con 200 `[]`" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ft = FakeTransport{ .body = "[]" };
    const m = try litellm.LitellmTextbasedModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, ft.runtime());
    var ib = exceptions.InterruptBuffer{};
    try testing.expectError(error.InvalidProviderResponse, m.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 1), ft.calls);
    try testing.expect(std.mem.startsWith(u8, m.interface().lastProviderErrorText(), "HTTP 200: []"));

    var ok_t = FakeTransport{ .body = VALID_TEXT };
    const ok_m = try litellm.LitellmTextbasedModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, ok_t.runtime());
    const msg = try ok_m.query(a, msgs, &ib);
    try testing.expectEqualStrings("assistant", msg.object.get("role").?.string);
}

test "body-no-objeto-panic: ProviderModel (openrouter, textbased y response) con 200 `[]`" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    const cases = [_]struct { spec: []const u8, valid: []const u8 }{
        .{ .spec = "openrouter", .valid = VALID_CHAT },
        .{ .spec = "openrouter_textbased", .valid = VALID_TEXT },
        .{ .spec = "openrouter_response", .valid = VALID_RESPONSE },
    };
    for (cases) |case| {
        var ft = FakeTransport{ .body = "[]" };
        const m = try providers.ProviderModel.init(a, .{ .spec_name = case.spec, .model_name = "fake/model" }, null, ft.runtime());
        var ib = exceptions.InterruptBuffer{};
        try testing.expectError(error.InvalidProviderResponse, m.query(a, msgs, &ib));
        try testing.expectEqual(@as(usize, 1), ft.calls);
        try testing.expect(std.mem.startsWith(u8, m.lastProviderErrorText(), "HTTP 200: []"));

        var ok_t = FakeTransport{ .body = case.valid };
        const ok_m = try providers.ProviderModel.init(a, .{ .spec_name = case.spec, .model_name = "fake/model" }, null, ok_t.runtime());
        const msg = try ok_m.query(a, msgs, &ib);
        try testing.expect(msg == .object);
        try testing.expectEqualStrings("", ok_m.lastProviderErrorText());
    }
}

test "body-no-objeto-panic: LitellmResponseModel con 200 `null`" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ft = FakeTransport{ .body = "null" };
    const m = try litellm_response.LitellmResponseModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, ft.runtime());
    var ib = exceptions.InterruptBuffer{};
    try testing.expectError(error.InvalidProviderResponse, m.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 1), ft.calls);
    try testing.expectEqualStrings("HTTP 200: null", m.lastProviderErrorText());

    var ok_t = FakeTransport{ .body = VALID_RESPONSE };
    const ok_m = try litellm_response.LitellmResponseModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, ok_t.runtime());
    const msg = try ok_m.query(a, msgs, &ib);
    try testing.expect(msg == .object);
}

test "body-no-objeto-panic: el aviso de la TUI nombra InvalidProviderResponse y el HTTP 200" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try registry.apiErrorLineFor(a, "InvalidProviderResponse", "HTTP 200: []", .{ .gateway = false, .key_env = "OPENAI_API_KEY" });
    try testing.expectEqualStrings("API: InvalidProviderResponse (HTTP 200) — el turno se cerró", line);
}

// =====================================================================
// sin-timeout-http
// =====================================================================

const TIMEOUT_PORT: u16 = 20080;

/// Servidor que acepta los POST a /hang y no contesta en 30 s; /ok responde.
const HANG_SERVER =
    \\import http.server, time, sys, os, threading
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def _ok(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_GET(self):
    \\        self._ok()
    \\    def do_POST(self):
    \\        self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        if self.path == "/hang":
    \\            time.sleep(30)
    \\        self._ok()
    \\ppid = os.getppid()
    \\def watchdog():
    \\    # Si el test muere (panic, kill), el servidor no se queda escuchando.
    \\    while os.getppid() == ppid: time.sleep(0.5)
    \\    os._exit(0)
    \\threading.Thread(target=watchdog, daemon=True).start()
    \\http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
;

const HangServer = struct {
    child: std.process.Child,
    threaded: std.Io.Threaded,

    fn start(self: *HangServer, a: std.mem.Allocator, tmp: *std.testing.TmpDir) !void {
        const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/hang.py", .{tmp.sub_path[0..]});
        try helpers.writeFile(a, rel, HANG_SERVER);
        self.threaded = std.Io.Threaded.init(a, .{});
        const port = try std.fmt.allocPrint(a, "{d}", .{TIMEOUT_PORT});
        self.child = try std.process.spawn(self.threaded.io(), .{
            .argv = &[_][]const u8{ "python3", rel, port },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (httpclient.get(a, "http://127.0.0.1:20080/ok", .{})) |r| {
                if (r.status == 200) return;
            } else |_| sleepMs(50);
        }
        return error.ServerNotReady;
    }

    fn stop(self: *HangServer) void {
        self.child.kill(self.threaded.io());
    }
};

test "sin-timeout-http: httpclient corta con HttpTimeout un POST que no responde, y el abort sigue ganando" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv: HangServer = undefined;
    try srv.start(a, &tmp);
    defer srv.stop();

    // (a) plazo de 1 s contra un servidor colgado: HttpTimeout en < 3 s.
    var start = nowMs();
    try testing.expectError(error.HttpTimeout, httpclient.post(a, "http://127.0.0.1:20080/hang", "{}", .{ .timeout_seconds = 1 }));
    try testing.expect(nowMs() - start < 3_000);

    // (b) con abort a los 300 ms y plazo de 5 s gana el abort.
    var flag = std.atomic.Value(bool).init(false);
    const t = try std.Thread.spawn(.{}, raiseAfter, .{ &flag, 300 });
    start = nowMs();
    const aborted = httpclient.post(a, "http://127.0.0.1:20080/hang", "{}", .{ .timeout_seconds = 5, .cancel = &flag });
    t.join();
    try testing.expectError(error.Aborted, aborted);
    try testing.expect(nowMs() - start < 3_000);

    // (c) sin plazo (default 0) y con plazo holgado, una respuesta rápida pasa.
    const plain = try httpclient.post(a, "http://127.0.0.1:20080/ok", "{}", .{});
    try testing.expectEqual(@as(u16, 200), plain.status);
    const with_deadline = try httpclient.post(a, "http://127.0.0.1:20080/ok", "{}", .{ .timeout_seconds = 5 });
    try testing.expectEqual(@as(u16, 200), with_deadline.status);
    try testing.expectEqualStrings("ok", with_deadline.body);

    // (d) el transporte real de litellm pasa el plazo del Request.
    start = nowMs();
    const transport = litellm.defaultTransport();
    try testing.expectError(error.HttpTimeout, transport.call(transport.ctx, a, .{ .url = "http://127.0.0.1:20080/hang", .body = "{}", .timeout_s = 1 }));
    try testing.expect(nowMs() - start < 3_000);
}

test "sin-timeout-http: el default de httpclient sigue sin plazo" {
    const opts: httpclient.Options = .{};
    try testing.expectEqual(@as(u32, 0), opts.timeout_seconds);
    const req: litellm.Request = .{ .url = "", .body = "" };
    try testing.expectEqual(@as(u32, 0), req.timeout_s);
}

test "sin-timeout-http: dos timeouts seguidos cierran el query con TimeoutError (un solo reintento)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);

    var ft = FakeTransport{ .fail = error.HttpTimeout };
    sleeps = 0;
    const m = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, ft.runtime());
    var ib = exceptions.InterruptBuffer{};
    try testing.expectError(error.TimeoutError, m.query(a, msgs, &ib));
    // Antes: HttpTimeout no existía y el transporte colgado nunca volvía;
    // como error de conexión serían 10 intentos. Ahora: 2 y un backoff.
    try testing.expectEqual(@as(usize, 2), ft.calls);
    try testing.expectEqual(@as(usize, 1), sleeps);
    try testing.expect(std.mem.indexOf(u8, m.lastProviderErrorText(), "sin respuesta en 600s") != null);

    var rt = FakeTransport{ .fail = error.HttpTimeout };
    const rm = try litellm_response.LitellmResponseModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, rt.runtime());
    try testing.expectError(error.TimeoutError, rm.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 2), rt.calls);
    try testing.expect(std.mem.indexOf(u8, rm.lastProviderErrorText(), "sin respuesta") != null);

    var pt = FakeTransport{ .fail = error.HttpTimeout };
    const pm = try providers.ProviderModel.init(a, .{ .spec_name = "openrouter", .model_name = "fake/model" }, null, pt.runtime());
    try testing.expectError(error.TimeoutError, pm.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 2), pt.calls);
    try testing.expect(std.mem.indexOf(u8, pm.lastProviderErrorText(), "sin respuesta") != null);

    // Con la política de un solo intento, el primer timeout ya se rinde.
    var env1 = try helpers.makeEnv(a, &.{.{ "MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT", "1" }});
    var one = FakeTransport{ .fail = error.HttpTimeout };
    const m1 = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, &env1, one.runtime());
    try testing.expectError(error.TimeoutError, m1.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 1), one.calls);
}

test "sin-timeout-http: el plazo sale de model_kwargs.timeout, luego THRIFTY_HTTP_TIMEOUT, luego 600 s" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ib = exceptions.InterruptBuffer{};

    var kwargs: std.json.ObjectMap = .empty;
    try kwargs.put(a, "timeout", .{ .integer = 5 });
    try kwargs.put(a, "temperature", .{ .float = 0.5 });
    var env9 = try helpers.makeEnv(a, &.{.{ "THRIFTY_HTTP_TIMEOUT", "9" }});

    // model_kwargs gana al env; el body no lleva "timeout" (parámetro de cliente).
    var ft = FakeTransport{ .body = VALID_CHAT };
    const m = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .model_kwargs = .{ .object = kwargs } }, &env9, ft.runtime());
    _ = try m.query(a, msgs, &ib);
    try testing.expectEqual(@as(u32, 5), ft.last.?.timeout_s);
    try testing.expect(std.mem.indexOf(u8, ft.last.?.body, "\"timeout\"") == null);
    try testing.expect(std.mem.indexOf(u8, ft.last.?.body, "\"temperature\"") != null);

    // Sin model_kwargs.timeout manda el env.
    var ft2 = FakeTransport{ .body = VALID_CHAT };
    const m2 = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, &env9, ft2.runtime());
    _ = try m2.query(a, msgs, &ib);
    try testing.expectEqual(@as(u32, 9), ft2.last.?.timeout_s);

    // Sin nada: 600 s, como el SDK de OpenAI.
    var ft3 = FakeTransport{ .body = VALID_CHAT };
    const m3 = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, ft3.runtime());
    _ = try m3.query(a, msgs, &ib);
    try testing.expectEqual(litellm.default_http_timeout_s, ft3.last.?.timeout_s);
    try testing.expectEqual(@as(u32, 600), litellm.default_http_timeout_s);

    // THRIFTY_HTTP_TIMEOUT=0 apaga el plazo; un float se redondea hacia arriba;
    // un valor inválido cae al siguiente nivel.
    var env0 = try helpers.makeEnv(a, &.{.{ "THRIFTY_HTTP_TIMEOUT", "0" }});
    try testing.expectEqual(@as(u32, 0), litellm.resolveHttpTimeout(.{ .object = std.json.ObjectMap.empty }, &env0));
    var half: std.json.ObjectMap = .empty;
    try half.put(a, "timeout", .{ .float = 0.5 });
    try testing.expectEqual(@as(u32, 1), litellm.resolveHttpTimeout(.{ .object = half }, &env0));
    var neg: std.json.ObjectMap = .empty;
    try neg.put(a, "timeout", .{ .integer = -3 });
    try testing.expectEqual(@as(u32, 9), litellm.resolveHttpTimeout(.{ .object = neg }, &env9));
    var bad = try helpers.makeEnv(a, &.{.{ "THRIFTY_HTTP_TIMEOUT", "mucho" }});
    try testing.expectEqual(@as(u32, 600), litellm.resolveHttpTimeout(.{ .object = std.json.ObjectMap.empty }, &bad));

    // Las otras clases HTTP también lo llevan en el Request.
    var tb = FakeTransport{ .body = VALID_TEXT };
    const tm = try litellm.LitellmTextbasedModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, &env9, tb.runtime());
    _ = try tm.query(a, msgs, &ib);
    try testing.expectEqual(@as(u32, 9), tb.last.?.timeout_s);
    var rb = FakeTransport{ .body = VALID_RESPONSE };
    const rm = try litellm_response.LitellmResponseModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, &env9, rb.runtime());
    _ = try rm.query(a, msgs, &ib);
    try testing.expectEqual(@as(u32, 9), rb.last.?.timeout_s);
    var pb = FakeTransport{ .body = VALID_CHAT };
    const pm = try providers.ProviderModel.init(a, .{ .spec_name = "openrouter", .model_name = "fake/model" }, &env9, pb.runtime());
    _ = try pm.query(a, msgs, &ib);
    try testing.expectEqual(@as(u32, 9), pb.last.?.timeout_s);
}

test "sin-timeout-http: el aviso de un timeout dice cuánto se esperó y sugiere reintentar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try litellm.timeoutErrorText(a, 2);
    const line = try registry.apiErrorLineFor(a, "TimeoutError", text, .{});
    try testing.expectEqualStrings("API: TimeoutError (sin respuesta en 2s) — el turno se cerró; reintenta", line);
}

// =====================================================================
// errores-proveedor-mal-atribuidos
// =====================================================================

const zai_no_key: registry.ErrorContext = .{ .gateway = false, .provider_label = "z.ai", .key_env = "GLM_API_KEY", .key_present = false };
const zai_with_key: registry.ErrorContext = .{ .gateway = false, .provider_label = "z.ai", .key_env = "GLM_API_KEY", .key_present = true };

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "errores-proveedor-mal-atribuidos: un 401 de z.ai nombra GLM_API_KEY, no al gateway local" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "HTTP 401: {\n  \"error\": {\n    \"message\": \"invalid api key\"\n  }\n}";
    const missing = try registry.apiErrorLineFor(a, "AuthenticationError", body, zai_no_key);
    try testing.expectEqualStrings("API: AuthenticationError · falta GLM_API_KEY: defínela en el .env de mini-swe-agent o expórtala (HTTP 401: invalid api key) — el turno se cerró", missing);
    try testing.expect(!has(missing, "gateway local"));
    try testing.expect(!has(missing, "reintenta"));

    const rejected = try registry.apiErrorLineFor(a, "AuthenticationError", body, zai_with_key);
    try testing.expectEqualStrings("API: AuthenticationError · z.ai rechazó GLM_API_KEY (HTTP 401: invalid api key) — el turno se cerró", rejected);

    const ex = registry.explainProviderErrorFor(body, zai_with_key).?;
    try testing.expectEqual(registry.Health.credential, ex.health);
    try testing.expectEqualStrings("el proveedor rechazó la credencial", ex.note);
    // 403 con «invalid api key» también es la credencial; un 403 a secas es cuota.
    try testing.expectEqual(registry.Health.credential, registry.explainProviderErrorFor("HTTP 403: {\"error\":{\"message\":\"Invalid API key\"}}", zai_with_key).?.health);
    try testing.expectEqual(registry.Health.quota, registry.explainProviderErrorFor("HTTP 403: {\"error\":{\"message\":\"forbidden\"}}", zai_with_key).?.health);
}

test "errores-proveedor-mal-atribuidos: por el gateway (cliproxy) la nota es la de siempre" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try registry.apiErrorLineFor(a, "AuthenticationError", "HTTP 401: unauthorized", .{});
    try testing.expect(has(line, "el gateway local no tiene credencial viva para este modelo"));
    try testing.expect(has(line, "(HTTP 401)"));
    const ex = registry.explainProviderErrorFor("HTTP 503: {\"error\":{\"message\":\"auth_unavailable: no auth available\"}}", .{}).?;
    try testing.expectEqual(registry.Health.auth, ex.health);
    try testing.expectEqualStrings("auth_unavailable: no auth available", ex.message);
}

test "errores-proveedor-mal-atribuidos: un 503 directo es el proveedor caído, no el gateway" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try registry.apiErrorLineFor(a, "InternalServerError", "HTTP 503: {\"error\": {\"message\": \"overloaded\"}}", zai_with_key);
    try testing.expectEqualStrings("API: InternalServerError · el proveedor no está disponible o está saturado (HTTP 503: overloaded) — el turno se cerró; reintenta", line);
    try testing.expect(!has(line, "gateway"));
    // auth_unavailable es un marcador de cliproxy: en ruta directa no cuenta.
    try testing.expectEqual(registry.Health.unavailable, registry.explainProviderErrorFor("HTTP 503: auth_unavailable", zai_with_key).?.health);
}

test "errores-proveedor-mal-atribuidos: un 400 muestra el mensaje del proveedor aunque el JSON lleve espacios" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try registry.apiErrorLineFor(a, "UnsupportedParamsError", "HTTP 400: {\"error\": {\"message\": \"bad temperature\"}}", zai_with_key);
    try testing.expectEqualStrings("API: UnsupportedParamsError (HTTP 400: bad temperature) — el turno se cerró", line);
    // Por el gateway también: el 400 sin explicación ya no pierde el mensaje.
    const gw = try registry.apiErrorLineFor(a, "UnsupportedParamsError", "HTTP 400: {\"error\":{\"message\":\"Unsupported value: reasoning_effort\"}}", .{});
    try testing.expectEqualStrings("API: UnsupportedParamsError (HTTP 400: Unsupported value: reasoning_effort) — el turno se cerró", gw);
    // explainProviderError (la vieja) también extrae el mensaje con espacios.
    const quota = registry.explainProviderError("HTTP 426: {\"error\" : {\"type\": \"message\", \"message\" :\n \"Upgrade Required\"}}").?;
    try testing.expectEqualStrings("Upgrade Required", quota.message);
}

test "errores-proveedor-mal-atribuidos: un error de transporte dice la causa y sugiere reintentar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try registry.apiErrorLineFor(a, "ApiConnectionError", "Request failed: error.ConnectionRefused", zai_with_key);
    try testing.expectEqualStrings("API: ApiConnectionError (ConnectionRefused) — el turno se cerró; reintenta", line);
    const plain = try registry.apiErrorLineFor(a, "SyntaxError", "", .{});
    try testing.expectEqualStrings("API: SyntaxError — el turno se cerró", plain);
}

test "errores-proveedor-mal-atribuidos: la cuota agotada de z.ai (1113/1308) no sale como límite temporal" {
    const t1113 = "HTTP 429: {\"error\":{\"code\":\"1113\",\"message\":\"余额不足或无可用资源包,请充值。\"}}";
    try testing.expectEqual(registry.Health.quota, registry.explainProviderErrorFor(t1113, zai_with_key).?.health);
    const t1308 = "HTTP 429: {\"error\":{\"code\":\"1308\",\"message\":\"usage limit reached\"}}";
    try testing.expectEqual(registry.Health.quota, registry.explainProviderErrorFor(t1308, zai_with_key).?.health);
    try testing.expectEqual(registry.Health.rate, registry.explainProviderErrorFor("HTTP 429: {\"error\":{\"message\":\"slow down\"}}", zai_with_key).?.health);
    // La cuota agotada no invita a reintentar; el límite temporal sí.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const quota = try registry.apiErrorLineFor(a, "RateLimitError", t1308, zai_with_key);
    try testing.expectEqualStrings("API: RateLimitError · el plan de esa cuenta no incluye este modelo (HTTP 429: usage limit reached) — el turno se cerró", quota);
    const rate = try registry.apiErrorLineFor(a, "RateLimitError", "Rate limit exceeded", zai_with_key);
    try testing.expectEqualStrings("API: RateLimitError · límite o cuota temporal del proveedor — el turno se cerró; reintenta", rate);
}

test "errores-proveedor-mal-atribuidos: mensaje largo en chino truncado sin romper UTF-8 y sin bytes de control" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msg: std.ArrayList(u8) = .empty;
    try msg.appendSlice(a, "x");
    for (0..100) |_| try msg.appendSlice(a, "错"); // 3 bytes cada uno: 301 bytes
    const text = try std.fmt.allocPrint(a, "HTTP 500: {{\"error\": {{\"message\": \"{s}\"}}}}", .{msg.items});
    const line = try registry.apiErrorLineFor(a, "InternalServerError", text, zai_with_key);
    try testing.expect(std.unicode.utf8ValidateSlice(line));
    try testing.expect(has(line, "(HTTP 500: x错"));
    // El mensaje se acota a 140 bytes (el último carácter entero que cabe).
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(a, "HTTP 503: {\"message\": \"");
    for (0..60) |_| try long.appendSlice(a, "错");
    try long.appendSlice(a, "\"}");
    const ex = registry.explainProviderErrorFor(long.items, zai_with_key).?;
    try testing.expect(ex.message.len <= 140);
    try testing.expect(std.unicode.utf8ValidateSlice(ex.message));

    const evil = try registry.apiErrorLineFor(a, "UnsupportedParamsError", "HTTP 400: {\"message\": \"a\x1b[2Jb\x07c\x7fd\"}", zai_with_key);
    for (evil) |ch| try testing.expect(ch >= 0x20 and ch != 0x7f);
    try testing.expect(has(evil, "a [2Jb c d"));
}

test "errores-proveedor-mal-atribuidos: las funciones viejas siguen dando lo mismo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("el gateway local no tiene credencial viva para este modelo", registry.explainProviderError("HTTP 401: unauthorized").?.note);
    try testing.expectEqualStrings("el gateway local no tiene credencial viva para este modelo", registry.explainProviderError("HTTP 503: x").?.note);
    try testing.expect(registry.explainProviderError("HTTP 400: {\"error\":{\"message\":\"bad temperature\"}}") == null);
    try testing.expectEqualStrings(
        "API: PermissionDeniedError · el plan de esa cuenta no incluye este modelo (HTTP 426: Upgrade Required) — el turno se cerró; reintenta",
        try registry.apiErrorLine(a, "PermissionDeniedError", "HTTP 426: {\"error\":{\"message\":\"Upgrade Required\"}}"),
    );
    try testing.expectEqualStrings("API: InternalServerError — el turno se cerró; reintenta", try registry.apiErrorLine(a, "InternalServerError", "HTTP 500: boom"));
}

// =====================================================================
// provider-error-text-viejo
// =====================================================================

/// Transporte guionado: cada llamada consume un paso {status, body} (o falla
/// con `err`); así un 503 recuperado y un 200 con HTML viven en la misma
/// secuencia de queries.
const Step = struct {
    status: u16 = 200,
    body: []const u8 = "",
    err: ?anyerror = null,
};

const SeqTransport = struct {
    steps: []const Step,
    calls: usize = 0,
    last: ?litellm.Request = null,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        const self: *SeqTransport = @ptrCast(@alignCast(ctx));
        self.last = .{ .url = try alloc.dupe(u8, req.url), .body = try alloc.dupe(u8, req.body) };
        const step = self.steps[@min(self.calls, self.steps.len - 1)];
        self.calls += 1;
        if (step.err) |e| return e;
        return .{ .status = step.status, .body = try alloc.dupe(u8, step.body) };
    }

    fn runtime(self: *SeqTransport) litellm.Runtime {
        return .{ .transport = .{ .ctx = self, .call = call }, .sleep_fn = countSleep };
    }
};

test "provider-error-text-viejo: un 503 recuperado no explica el SyntaxError del turno siguiente" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ib = exceptions.InterruptBuffer{};

    // LitellmModel: query 1 = 503 → 200 (recuperado en la MISMA llamada);
    // query 2 = 200 con HTML (SyntaxError). El texto del turno 1 queda legible
    // tras esa llamada, pero el turno 2 ya no lo arrastra.
    var lit = SeqTransport{ .steps = &.{
        .{ .status = 503, .body = "{\"error\":{\"message\":\"overloaded\"}}" },
        .{ .status = 200, .body = VALID_CHAT },
        .{ .status = 200, .body = "<html>bad gateway</html>" },
    } };
    const m = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .search_tool = .bash }, null, lit.runtime());
    _ = try m.query(a, msgs, &ib);
    try testing.expect(std.mem.startsWith(u8, m.lastProviderErrorText(), "HTTP 503: "));
    _ = m.query(a, msgs, &ib) catch |e| try testing.expect(e == error.SyntaxError);
    try testing.expectEqualStrings("", m.lastProviderErrorText());

    // LitellmResponseModel: lo mismo.
    var rseq = SeqTransport{ .steps = &.{
        .{ .status = 503, .body = "boom" },
        .{ .status = 200, .body = VALID_RESPONSE },
        .{ .status = 200, .body = "<html>" },
    } };
    const rm = try litellm_response.LitellmResponseModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, rseq.runtime());
    _ = try rm.query(a, msgs, &ib);
    try testing.expect(std.mem.startsWith(u8, rm.lastProviderErrorText(), "HTTP 503: "));
    _ = rm.query(a, msgs, &ib) catch |e| try testing.expect(e == error.SyntaxError);
    try testing.expectEqualStrings("", rm.lastProviderErrorText());

    // ProviderModel (openrouter): lo mismo.
    var pseq = SeqTransport{ .steps = &.{
        .{ .status = 503, .body = "boom" },
        .{ .status = 200, .body = VALID_CHAT },
        .{ .status = 200, .body = "<html>" },
    } };
    const pm = try providers.ProviderModel.init(a, .{ .spec_name = "openrouter", .model_name = "fake/model" }, null, pseq.runtime());
    _ = try pm.query(a, msgs, &ib);
    try testing.expect(std.mem.startsWith(u8, pm.lastProviderErrorText(), "HTTP 503: "));
    _ = pm.query(a, msgs, &ib) catch |e| try testing.expect(e == error.SyntaxError);
    try testing.expectEqualStrings("", pm.lastProviderErrorText());
}

test "provider-error-text-viejo: el texto sobrevive a que la compactación libere su arena" {
    // El modelo vive en SU arena; el query corre con una arena propia (como
    // runCompactionMode). Con el código viejo, el slice apuntaba a la arena
    // del query: tras deinit() leía memoria liberada.
    var model_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer model_arena.deinit();
    const msgs = try userMessages(model_arena.allocator());
    var env1 = try helpers.makeEnv(model_arena.allocator(), &.{.{ "MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT", "1" }});
    var lit = SeqTransport{ .steps = &.{.{ .status = 503, .body = "{\"error\":\"down\"}" }} };
    const m = try litellm.LitellmModel.init(model_arena.allocator(), .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, &env1, lit.runtime());
    var ib = exceptions.InterruptBuffer{};
    {
        var query_arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer query_arena.deinit();
        _ = m.query(query_arena.allocator(), msgs, &ib) catch |e| try testing.expect(e == error.InternalServerError);
    }
    // La arena del query ya no existe; el texto sigue SIENDO del modelo.
    try testing.expectEqualStrings("HTTP 503: {\"error\":\"down\"}", m.lastProviderErrorText());

    // El cost_error del corte global tampoco depende del allocator del query.
    models.resetGlobalStatsForTests();
    var lim_env = try helpers.makeEnv(model_arena.allocator(), &.{.{ "MSWEA_GLOBAL_CALL_LIMIT", "1" }});
    models.globalStats().* = models.ModelStats.init(&lim_env);
    _ = models.globalStats().add(model_arena.allocator(), 0) catch |e| try testing.expect(e == error.GlobalLimitExceeded);
    try testing.expect(std.mem.indexOf(u8, models.globalStats().lastErrorText(), "Global cost/call limit exceeded: ") != null);
    models.resetGlobalStatsForTests();
}

test "provider-error-text-viejo: un 401 con cuerpo enorme trunca pero conserva la pista de la clave" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ib = exceptions.InterruptBuffer{};
    var big: std.ArrayList(u8) = .empty;
    try big.append(a, 'x');
    for (0..10_000) |_| try big.append(a, 'k');

    var lit = SeqTransport{ .steps = &.{.{ .status = 401, .body = big.items }} };
    const m = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, lit.runtime());
    _ = m.query(a, msgs, &ib) catch |e| try testing.expect(e == error.AuthenticationError);
    const auth = m.lastAuthErrorText();
    try testing.expect(std.mem.indexOf(u8, auth, "You can permanently set your API key with") != null);
    try testing.expect(auth.len <= litellm.ProviderErrorSlot.capacity);
    const provider = m.lastProviderErrorText();
    try testing.expect(std.mem.startsWith(u8, provider, "HTTP 401: xkkk"));
    try testing.expect(provider.len <= litellm.ProviderErrorSlot.capacity);
    try testing.expect(std.unicode.utf8ValidateSlice(auth));

    // LitellmResponseModel y ProviderModel truncan igual (spec openrouter).
    var rseq = SeqTransport{ .steps = &.{.{ .status = 401, .body = big.items }} };
    const rm = try litellm_response.LitellmResponseModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, rseq.runtime());
    _ = rm.query(a, msgs, &ib) catch |e| try testing.expect(e == error.AuthenticationError);
    try testing.expect(rm.lastAuthErrorText().len <= litellm.ProviderErrorSlot.capacity);
    try testing.expect(std.mem.indexOf(u8, rm.lastAuthErrorText(), "mini-extra config set") != null);

    var pseq = SeqTransport{ .steps = &.{.{ .status = 401, .body = big.items }} };
    const pm = try providers.ProviderModel.init(a, .{ .spec_name = "openrouter", .model_name = "fake/model" }, null, pseq.runtime());
    _ = pm.query(a, msgs, &ib) catch |e| try testing.expect(e == error.AuthenticationError);
    try testing.expect(std.mem.indexOf(u8, pm.lastAuthErrorText(), "mini-extra config set OPENROUTER_API_KEY") != null);
    try testing.expect(pm.lastProviderErrorText().len <= litellm.ProviderErrorSlot.capacity);
}

test "errores-proveedor-mal-atribuidos: Model.errorContext sigue la ruta y la clave de cada modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty: std.json.Value = .{ .object = std.json.ObjectMap.empty };

    // z.ai sin clave / con clave.
    var no_keys = try helpers.makeEnv(a, &.{});
    const zai = try models.getModel(a, "zai/glm-5.3-flash", &empty, &no_keys, .{});
    const zctx = zai.errorContext();
    try testing.expect(!zctx.gateway);
    try testing.expectEqualStrings("GLM_API_KEY", zctx.key_env);
    try testing.expectEqualStrings("z.ai", zctx.provider_label);
    try testing.expect(!zctx.key_present);
    var glm = try helpers.makeEnv(a, &.{.{ "GLM_API_KEY", "k" }});
    try testing.expect((try models.getModel(a, "zai/glm-5.3-flash", &empty, &glm, .{})).errorContext().key_present);
    // Una clave vacía cuenta como ausente (el request sale con "Bearer ").
    var glm_empty = try helpers.makeEnv(a, &.{.{ "GLM_API_KEY", "" }});
    try testing.expect(!(try models.getModel(a, "zai/glm-5.3-flash", &empty, &glm_empty, .{})).errorContext().key_present);

    // cliproxy: el gateway de siempre.
    const opus = try models.getModel(a, "claude-opus-5-5", &empty, &no_keys, .{});
    try testing.expect(opus.errorContext().gateway);

    // OpenAI genérico, y Kimi SIEMPRE con KIMI_API_KEY (decisión del dueño,
    // opción A de ruteo-proveedor-y-clave: sin fallback a OPENAI_API_KEY).
    var oai = try helpers.makeEnv(a, &.{.{ "OPENAI_API_KEY", "k" }});
    const fake = try models.getModel(a, "openai/fake", &empty, &oai, .{});
    try testing.expectEqualStrings("OPENAI_API_KEY", fake.errorContext().key_env);
    try testing.expectEqualStrings("OpenAI", fake.errorContext().provider_label);
    try testing.expect(!fake.errorContext().gateway);
    const kimi = try models.getModel(a, "kimi-k3", &empty, &oai, .{});
    try testing.expectEqualStrings("KIMI_API_KEY", kimi.errorContext().key_env);
    try testing.expect(!kimi.errorContext().key_present);
    var kimi_env = try helpers.makeEnv(a, &.{ .{ "OPENAI_API_KEY", "k" }, .{ "KIMI_API_KEY", "k" } });
    try testing.expectEqualStrings("KIMI_API_KEY", (try models.getModel(a, "kimi-k3", &empty, &kimi_env, .{})).errorContext().key_env);

    // ProviderModel: la clave de su spec.
    var or_cfg: std.json.ObjectMap = .empty;
    try or_cfg.put(a, "model_class", .{ .string = "openrouter" });
    const orm = try models.getModel(a, "fake/model", &.{ .object = or_cfg }, &no_keys, .{});
    const octx = orm.errorContext();
    try testing.expect(!octx.gateway);
    try testing.expectEqualStrings("OPENROUTER_API_KEY", octx.key_env);
    try testing.expect(!octx.key_present);

    // Sin HTTP: el contexto por defecto (comportamiento de siempre).
    var det_cfg: std.json.ObjectMap = .empty;
    try det_cfg.put(a, "model_class", .{ .string = "deterministic" });
    const det = try models.getModel(a, null, &.{ .object = det_cfg }, null, .{});
    const dctx = det.errorContext();
    try testing.expect(dctx.gateway);
    try testing.expectEqualStrings("", dctx.key_env);
}

// =====================================================================
// ruteo-proveedor-y-clave
// =====================================================================

const routes = models.provider_routes;

test "ruteo-proveedor-y-clave: cada prefijo resuelve base, override, clave y estilo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { name: []const u8, base_env: []const u8, default_base: []const u8, key_env: []const u8, auth: routes.AuthStyle }{
        .{ .name = "gemini/gemini-x", .base_env = "GEMINI_API_BASE", .default_base = "https://generativelanguage.googleapis.com/v1beta/openai", .key_env = "GEMINI_API_KEY", .auth = .bearer },
        .{ .name = "deepseek/r1", .base_env = "DEEPSEEK_API_BASE", .default_base = "https://api.deepseek.com/v1", .key_env = "DEEPSEEK_API_KEY", .auth = .bearer },
        .{ .name = "groq/llama-4", .base_env = "GROQ_API_BASE", .default_base = "https://api.groq.com/openai/v1", .key_env = "GROQ_API_KEY", .auth = .bearer },
        .{ .name = "mistral/large", .base_env = "MISTRAL_API_BASE", .default_base = "https://api.mistral.ai/v1", .key_env = "MISTRAL_API_KEY", .auth = .bearer },
        .{ .name = "xai/grok-5", .base_env = "XAI_API_BASE", .default_base = "https://api.x.ai/v1", .key_env = "XAI_API_KEY", .auth = .bearer },
        .{ .name = "moonshotai/x1.5", .base_env = "MOONSHOT_API_BASE", .default_base = "https://api.moonshot.ai/v1", .key_env = "MOONSHOT_API_KEY", .auth = .bearer },
        .{ .name = "openai/gpt-5", .base_env = "OPENAI_API_BASE", .default_base = "https://api.openai.com/v1", .key_env = "OPENAI_API_KEY", .auth = .bearer },
    };
    for (cases) |c| {
        var env = try helpers.makeEnv(a, &.{});
        const r = routes.resolve(c.name, &env);
        try testing.expectEqualStrings(c.default_base, r.base);
        try testing.expect(!r.base_overridden);
        try testing.expectEqualStrings(c.key_env, r.key_env);
        try testing.expectEqual(c.auth, r.auth);

        // El *_API_BASE re-apunta la ruta (y quita el corte por clave).
        var over = try helpers.makeEnv(a, &.{.{ c.base_env, "http://127.0.0.1:9/v1" }});
        const r2 = routes.resolve(c.name, &over);
        try testing.expectEqualStrings("http://127.0.0.1:9/v1", r2.base);
        try testing.expect(r2.base_overridden);
    }

    // anthropic sin env override (como siempre) y con x-api-key. (El id pelado
    // de un modelo del catálogo ganaría antes: la ruta cliproxy manda.)
    var ant = try helpers.makeEnv(a, &.{.{ "ANTHROPIC_API_KEY", "sk-ant" }});
    const ar = routes.resolve("anthropic/claude-sonnet-4-5", &ant);
    try testing.expectEqualStrings("https://api.anthropic.com/v1", ar.base);
    try testing.expectEqualStrings("ANTHROPIC_API_KEY", ar.key_env);
    try testing.expectEqual(routes.AuthStyle.x_api_key, ar.auth);
    const h = try litellm.authHeaders(a, "anthropic/claude-sonnet-4-5", &ant);
    var saw_key = false;
    var saw_version = false;
    for (h) |hdr| {
        if (std.mem.eql(u8, hdr.name, "x-api-key")) {
            try testing.expectEqualStrings("sk-ant", hdr.value);
            saw_key = true;
        }
        if (std.mem.eql(u8, hdr.name, "anthropic-version")) saw_version = true;
    }
    try testing.expect(saw_key and saw_version);
}

test "ruteo-proveedor-y-clave: gemini sin clave corta ANTES de enviar; con base propia no" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ib = exceptions.InterruptBuffer{};

    // Sin GEMINI_API_KEY ni GEMINI_API_BASE: corte sin tocar el transporte.
    var no_key = try helpers.makeEnv(a, &.{});
    var ft = SeqTransport{ .steps = &.{.{ .status = 200, .body = VALID_CHAT }} };
    const m = try litellm.LitellmModel.init(a, .{ .model_name = "gemini/gemini-x", .cost_tracking = "ignore_errors", .search_tool = .bash }, &no_key, ft.runtime());
    try testing.expectError(error.MissingApiKey, m.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 0), ft.calls);
    try testing.expect(std.mem.indexOf(u8, m.lastProviderErrorText(), "GEMINI_API_KEY") != null);
    const line = try registry.apiErrorLineFor(a, "MissingApiKey", m.lastProviderErrorText(), litellm.errorContextFor(m.opts.model_name, &m.env));
    try testing.expectEqualStrings("API: MissingApiKey · falta GEMINI_API_KEY para Gemini — el turno se cerró", line);

    // Con GEMINI_API_BASE propio el corte no aplica (endpoint del usuario).
    var with_base = try helpers.makeEnv(a, &.{.{ "GEMINI_API_BASE", "http://127.0.0.1:9/v1" }});
    var ft2 = SeqTransport{ .steps = &.{.{ .status = 200, .body = VALID_CHAT }} };
    const m2 = try litellm.LitellmModel.init(a, .{ .model_name = "gemini/gemini-x", .cost_tracking = "ignore_errors", .search_tool = .bash }, &with_base, ft2.runtime());
    _ = try m2.query(a, msgs, &ib);
    try testing.expectEqual(@as(usize, 1), ft2.calls);
    try testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", ft2.last.?.url);

    // azure/: sin ruta en esta clase, sin transporte.
    var ft3 = SeqTransport{ .steps = &.{.{ .status = 200, .body = VALID_CHAT }} };
    const m3 = try litellm.LitellmModel.init(a, .{ .model_name = "azure/gpt-deploy", .cost_tracking = "ignore_errors", .search_tool = .bash }, &no_key, ft3.runtime());
    try testing.expectError(error.UnroutableModel, m3.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 0), ft3.calls);
    try testing.expect(std.mem.indexOf(u8, m3.lastProviderErrorText(), "azure/") != null);

    // El fallback OpenAI de toda la vida sigue sin cortar («test/x»).
    var ft4 = SeqTransport{ .steps = &.{.{ .status = 200, .body = VALID_CHAT }} };
    const m4 = try litellm.LitellmModel.init(a, .{ .model_name = "test/x", .cost_tracking = "ignore_errors", .search_tool = .bash }, &no_key, ft4.runtime());
    _ = try m4.query(a, msgs, &ib);
    try testing.expectEqual(@as(usize, 1), ft4.calls);
}

test "ruteo-proveedor-y-clave: kimi ya no cae a OPENAI_API_KEY (opción A del dueño)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ib = exceptions.InterruptBuffer{};

    // k3 del catálogo con SOLO la clave de OpenAI: corta nombrando KIMI_API_KEY.
    var oai_only = try helpers.makeEnv(a, &.{.{ "OPENAI_API_KEY", "sk-openai" }});
    var ft = SeqTransport{ .steps = &.{.{ .status = 200, .body = VALID_CHAT }} };
    const m = try litellm.LitellmModel.init(a, .{ .model_name = "k3", .cost_tracking = "ignore_errors", .search_tool = .bash }, &oai_only, ft.runtime());
    try testing.expectError(error.MissingApiKey, m.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 0), ft.calls);
    try testing.expectEqualStrings("falta KIMI_API_KEY para Kimi", m.lastProviderErrorText());
    const line = try registry.apiErrorLineFor(a, "MissingApiKey", m.lastProviderErrorText(), litellm.errorContextFor(m.opts.model_name, &m.env));
    try testing.expectEqualStrings("API: MissingApiKey · falta KIMI_API_KEY para Kimi — el turno se cerró", line);

    // Con KIMI_API_KEY el request sale con esa clave (Bearer kimi-key) a la
    // base del catálogo.
    var kimi_env = try helpers.makeEnv(a, &.{ .{ "OPENAI_API_KEY", "sk-openai" }, .{ "KIMI_API_KEY", "kimi-key" } });
    var ft2 = SeqTransport{ .steps = &.{.{ .status = 200, .body = VALID_CHAT }} };
    const m2 = try litellm.LitellmModel.init(a, .{ .model_name = "k3", .cost_tracking = "ignore_errors", .search_tool = .bash }, &kimi_env, ft2.runtime());
    _ = try m2.query(a, msgs, &ib);
    try testing.expectEqual(@as(usize, 1), ft2.calls);
    try testing.expectEqualStrings(models.model_registry.kimi_default_base ++ "/chat/completions", ft2.last.?.url);
    try testing.expect(std.mem.indexOf(u8, ft2.last.?.body, "k3") != null);

    // authHeaders de openrouter/ manda la de OpenRouter, nunca la de OpenAI.
    var or_env = try helpers.makeEnv(a, &.{ .{ "OPENAI_API_KEY", "sk-openai" }, .{ "OPENROUTER_API_KEY", "or-key" } });
    const or_h = try litellm.authHeaders(a, "openrouter/qwen/qwq", &or_env);
    try testing.expectEqual(@as(usize, 1), or_h.len);
    try testing.expectEqualStrings("authorization", or_h[0].name);
    try testing.expectEqualStrings("Bearer or-key", or_h[0].value);
}

// =====================================================================
// politica-reintentos
// =====================================================================

test "politica-reintentos: 402/409/422 y 301/302 son definitivos; 408/429 siguen reintentables" {
    try testing.expectEqual(litellm.ApiError.bad_request_error, litellm.classifyHttpError(402));
    try testing.expectEqual(litellm.ApiError.bad_request_error, litellm.classifyHttpError(405));
    try testing.expectEqual(litellm.ApiError.bad_request_error, litellm.classifyHttpError(409));
    try testing.expectEqual(litellm.ApiError.bad_request_error, litellm.classifyHttpError(422));
    try testing.expectEqual(litellm.ApiError.redirect_error, litellm.classifyHttpError(301));
    try testing.expectEqual(litellm.ApiError.redirect_error, litellm.classifyHttpError(302));
    try testing.expect(litellm.isAbortError(.bad_request_error));
    try testing.expect(litellm.isAbortError(.redirect_error));
    try testing.expectEqual(error.BadRequestError, litellm.apiErrorToZig(.bad_request_error));
    try testing.expectEqual(error.UnexpectedRedirectError, litellm.apiErrorToZig(.redirect_error));
    // Los casos fijados no cambian.
    try testing.expectEqual(litellm.ApiError.rate_limit_error, litellm.classifyHttpError(429));
    try testing.expectEqual(litellm.ApiError.timeout_error, litellm.classifyHttpError(408));
    try testing.expectEqual(litellm.ApiError.internal_server_error, litellm.classifyHttpError(503));
    try testing.expect(!litellm.isAbortError(.rate_limit_error));
    try testing.expect(!litellm.isAbortError(.internal_server_error));
}

/// Sleep que captura lo que el bucle de reintentos espera (y el RetryStatus
/// publicado durante esa espera).
const SleepSpy = struct {
    seconds: f64 = 0,
    saw_attempt: u32 = 0,
    saw_max: u32 = 0,
    saw_status: u16 = 0,
    saw_reason: exceptions.RetryReason = .none,
    retry_ptr: ?*const exceptions.RetryStatus = null,

    fn sleep(ctx: ?*anyopaque, seconds: f64) void {
        const self: *SleepSpy = @ptrCast(@alignCast(ctx.?));
        const r: *const exceptions.RetryStatus = self.retry_ptr.?;
        self.seconds = seconds;
        self.saw_attempt = r.attempt.load(.acquire);
        self.saw_max = r.max.load(.acquire);
        self.saw_status = r.status.load(.acquire);
        self.saw_reason = r.reason.load(.acquire);
    }
};

test "politica-reintentos: 422 aborta con el cuerpo; 429 de cuota (1113) para ya; 429 normal reintenta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ib = exceptions.InterruptBuffer{};
    const q422 = "{\"error\":{\"message\":\"unprocessable entity\"}}";

    var t422 = SeqTransport{ .steps = &.{.{ .status = 422, .body = q422 }} };
    const m422 = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .search_tool = .bash }, null, t422.runtime());
    try testing.expectError(error.BadRequestError, m422.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 1), t422.calls);
    try testing.expectEqualStrings("HTTP 422: " ++ q422, m422.lastProviderErrorText());
    const line = try registry.apiErrorLineFor(a, "BadRequestError", m422.lastProviderErrorText(), litellm.errorContextFor(m422.opts.model_name, &m422.env));
    try testing.expectEqualStrings("API: BadRequestError (HTTP 422: unprocessable entity) — el turno se cerró", line);

    // Cuota agotada de z.ai: un solo intento con el código real a la vista.
    const quota_body = "{\"error\":{\"code\":\"1113\",\"message\":\"cuota agotada\"}}";
    var tq = SeqTransport{ .steps = &.{.{ .status = 429, .body = quota_body }} };
    const mq = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .search_tool = .bash }, null, tq.runtime());
    try testing.expectError(error.RateLimitError, mq.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 1), tq.calls);
    try testing.expect(std.mem.indexOf(u8, mq.lastProviderErrorText(), "1113") != null);

    // El código entero también cuenta; 1302 es rate normal (reintenta y sale).
    try testing.expectEqualStrings("1113", litellm.quotaExhaustedCode(quota_body).?);
    try testing.expectEqualStrings("1308", litellm.quotaExhaustedCode("{\"error\":{\"code\":1308}}").?);
    try testing.expect(litellm.quotaExhaustedCode("{\"error\":{\"code\":\"1302\"}}") == null);
    try testing.expect(litellm.quotaExhaustedCode("{}") == null);

    var env1 = try helpers.makeEnv(a, &.{.{ "MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT", "1" }});
    var tr = SeqTransport{ .steps = &.{.{ .status = 429, .body = "{\"error\":{\"code\":\"1302\"}}" }} };
    const mr = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .search_tool = .bash }, &env1, tr.runtime());
    try testing.expectError(error.RateLimitError, mr.query(a, msgs, &ib));
    try testing.expect(std.mem.startsWith(u8, mr.lastProviderErrorText(), "HTTP 429: "));
    // 429 y luego 200: dos llamadas, turno recuperado.
    var tok = SeqTransport{ .steps = &.{ .{ .status = 429, .body = "{\"error\":{\"code\":\"1302\"}}" }, .{ .status = 200, .body = VALID_CHAT } } };
    const mok = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .search_tool = .bash }, null, tok.runtime());
    _ = try mok.query(a, msgs, &ib);
    try testing.expectEqual(@as(usize, 2), tok.calls);
    try testing.expect(std.mem.startsWith(u8, mok.lastProviderErrorText(), "HTTP 429: "));
}

test "politica-reintentos: Retry-After se respeta hasta 120 s; más corta con RateLimitError" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ib = exceptions.InterruptBuffer{};

    // retry_after_s=7 con backoff 4: espera max(4,7)=7.
    var spy = SleepSpy{};
    const RT7 = struct {
        fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = req;
            self.n += 1;
            if (self.n == 1) return .{ .status = 429, .body = try alloc.dupe(u8, "{\"error\":\"slow down\"}"), .retry_after_s = 7 };
            return .{ .status = 200, .body = try alloc.dupe(u8, VALID_CHAT) };
        }
        n: usize = 0,
    };
    var rt7 = RT7{};
    const m7 = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .search_tool = .bash }, null, .{ .transport = .{ .ctx = &rt7, .call = RT7.call }, .sleep_fn = SleepSpy.sleep, .sleep_ctx = &spy });
    spy.retry_ptr = &ib.retry;
    _ = try m7.query(a, msgs, &ib);
    try testing.expectEqual(@as(usize, 2), rt7.n);
    try testing.expect(spy.seconds >= 7);
    // Lo que el footer lee durante la espera: intento 1 de 10, HTTP 429.
    try testing.expectEqual(@as(u32, 1), spy.saw_attempt);
    try testing.expectEqual(@as(u32, 10), spy.saw_max);
    try testing.expectEqual(@as(u16, 429), spy.saw_status);
    try testing.expect(exceptions.RetryReason.http == spy.saw_reason);
    // Al terminar el query no queda estado publicado.
    try testing.expectEqual(@as(u32, 0), ib.retry.attempt.load(.acquire));

    // retry_after_s=3600 (> tope): un solo intento y RateLimitError con el
    // Retry-After en el texto.
    const RTBIG = struct {
        fn call(_: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
            _ = req;
            return .{ .status = 429, .body = try alloc.dupe(u8, "{\"error\":\"slow down\"}"), .retry_after_s = 3600 };
        }
    };
    var rtbig = RTBIG{};
    const mbig = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .search_tool = .bash }, null, .{ .transport = .{ .ctx = &rtbig, .call = RTBIG.call }, .sleep_fn = SleepSpy.sleep, .sleep_ctx = &spy });
    try testing.expectError(error.RateLimitError, mbig.query(a, msgs, &ib));
    try testing.expect(std.mem.indexOf(u8, mbig.lastProviderErrorText(), "(Retry-After 3600s)") != null);
}

test "politica-reintentos: URL inválida corta; conexión para en 3 intentos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ib = exceptions.InterruptBuffer{};

    var tu = SeqTransport{ .steps = &.{.{ .err = error.UnsupportedUriScheme }} };
    const mu = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .search_tool = .bash }, null, tu.runtime());
    try testing.expectError(error.ApiConnectionError, mu.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 1), tu.calls);
    try testing.expect(std.mem.startsWith(u8, mu.lastProviderErrorText(), "URL inválida "));

    var tc = SeqTransport{ .steps = &.{.{ .err = error.ConnectionRefused }} };
    const mc = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .search_tool = .bash }, null, tc.runtime());
    try testing.expectError(error.ApiConnectionError, mc.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, litellm.connection_attempt_cap), tc.calls);
    try testing.expect(std.mem.startsWith(u8, mc.lastProviderErrorText(), "Request failed: "));

    // La política sigue mandando si es MÁS chica que el tope de conexión.
    var env2 = try helpers.makeEnv(a, &.{.{ "MSWEA_MODEL_RETRY_STOP_AFTER_ATTEMPT", "2" }});
    var tp = SeqTransport{ .steps = &.{.{ .err = error.ConnectionRefused }} };
    const mp = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors", .search_tool = .bash }, &env2, tp.runtime());
    try testing.expectError(error.ApiConnectionError, mp.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 2), tp.calls);
}

/// Servidor para httpclient: /ra responde 429 con Retry-After: 7; /redir
/// responde 302 a /ok; /ok responde 200.
const RA_SERVER =
    \\import http.server, sys, os, threading, time
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        if self.path == "/redir":
    \\            self.send_response(302); self.send_header("Location", "/ok"); self.send_header("Content-Length", "0"); self.end_headers()
    \\            return
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        self.send_response(429); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Retry-After", "7"); self.send_header("Content-Length", "9"); self.end_headers(); self.wfile.write(b"{\"ok\":1}")
    \\ppid = os.getppid()
    \\def watchdog():
    \\    while os.getppid() == ppid: time.sleep(0.5)
    \\    os._exit(0)
    \\threading.Thread(target=watchdog, daemon=True).start()
    \\http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
;

test "politica-reintentos: el POST lee Retry-After de la cabecera y el GET sigue redirecciones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/ra.py", .{tmp.sub_path[0..]});
    try helpers.writeFile(a, rel, RA_SERVER);
    var threaded = std.Io.Threaded.init(a, .{});
    const port_s = try std.fmt.allocPrint(a, "{d}", .{20087});
    var child = try std.process.spawn(threaded.io(), .{
        .argv = &[_][]const u8{ "python3", rel, port_s },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(threaded.io());
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        if (httpclient.get(a, "http://127.0.0.1:20087/ok", .{})) |r| {
            if (r.status == 200) break;
        } else |_| sleepMs(50);
    }
    try testing.expect(tries < 200);

    // POST: 429 con Retry-After: 7 → retry_after_s == 7 (y cuerpo intacto).
    const r429 = try httpclient.post(a, "http://127.0.0.1:20087/ra", "{}", .{});
    try testing.expectEqual(@as(u16, 429), r429.status);
    try testing.expectEqualStrings("{\"ok\":1}", r429.body);
    try testing.expectEqual(@as(u32, 7), r429.retry_after_s.?);
    // El transporte real de litellm lo copia al Response del modelo.
    const transport = litellm.defaultTransport();
    const via = try transport.call(transport.ctx, a, .{ .url = "http://127.0.0.1:20087/ra", .body = "{}" });
    try testing.expectEqual(@as(u32, 7), via.retry_after_s.?);

    // GET: el 302 a /ok se sigue como siempre (dataset depende de eso).
    const redir = try httpclient.get(a, "http://127.0.0.1:20087/redir", .{});
    try testing.expectEqual(@as(u16, 200), redir.status);
    try testing.expectEqualStrings("ok", redir.body);
}

test "ruteo DeepSeek directo: bare/prefijado usa DEEPSEEK_API_KEY y off envia thinking disabled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ib = exceptions.InterruptBuffer{};

    // Sin DEEPSEEK_API_KEY (ni aunque exista OPENAI_API_BASE), deepseek-flash y deepseek-v4.1-flash
    // van al endpoint de DeepSeek y cortan nombrando DEEPSEEK_API_KEY antes de tocar la red.
    var no_ds_key = try helpers.makeEnv(a, &.{
        .{ "OPENAI_API_KEY", "sk-openai" },
        .{ "OPENAI_API_BASE", "https://api.kimi.com/coding/v1" },
    });
    for ([_][]const u8{ "deepseek-flash", "deepseek-v4.1-flash", "deepseek/deepseek-flash" }) |name| {
        const r = routes.resolve(name, &no_ds_key);
        try testing.expectEqualStrings(models.model_registry.deepseek_default_base, r.base);
        try testing.expectEqualStrings("DEEPSEEK_API_KEY", r.key_env);
        try testing.expect(routes.isKnownName(name));

        var ft = SeqTransport{ .steps = &.{.{ .status = 200, .body = VALID_CHAT }} };
        const m = try litellm.LitellmModel.init(a, .{ .model_name = name, .cost_tracking = "ignore_errors", .search_tool = .bash }, &no_ds_key, ft.runtime());
        try testing.expectError(error.MissingApiKey, m.query(a, msgs, &ib));
        try testing.expectEqual(@as(usize, 0), ft.calls);
        try testing.expectEqualStrings("falta DEEPSEEK_API_KEY para DeepSeek", m.lastProviderErrorText());
    }

    // Con DEEPSEEK_API_KEY y /effort off → envía thinking: {"type":"disabled"} sin reasoning_effort:"off".
    var ds_env = try helpers.makeEnv(a, &.{.{ "DEEPSEEK_API_KEY", "ds-key" }});
    var ft_off = SeqTransport{ .steps = &.{.{ .status = 200, .body = VALID_CHAT }} };
    const off_kwargs = try helpers.parseJson(a, "{\"reasoning_effort\":\"off\"}");
    const m_off = try litellm.LitellmModel.init(a, .{
        .model_name = "deepseek-flash",
        .model_kwargs = off_kwargs,
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
    }, &ds_env, ft_off.runtime());
    _ = try m_off.query(a, msgs, &ib);
    try testing.expectEqual(@as(usize, 1), ft_off.calls);
    try testing.expectEqualStrings(models.model_registry.deepseek_default_base ++ "/chat/completions", ft_off.last.?.url);
    try testing.expect(std.mem.indexOf(u8, ft_off.last.?.body, "\"thinking\": {\"type\": \"disabled\"}") != null);
    try testing.expect(std.mem.indexOf(u8, ft_off.last.?.body, "\"reasoning_effort\"") == null);

    // Con effort high → envía reasoning_effort:"high" sin thinking disabled.
    var ft_high = SeqTransport{ .steps = &.{.{ .status = 200, .body = VALID_CHAT }} };
    const high_kwargs = try helpers.parseJson(a, "{\"reasoning_effort\":\"high\"}");
    const m_high = try litellm.LitellmModel.init(a, .{
        .model_name = "deepseek/deepseek-flash",
        .model_kwargs = high_kwargs,
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
    }, &ds_env, ft_high.runtime());
    _ = try m_high.query(a, msgs, &ib);
    try testing.expect(std.mem.indexOf(u8, ft_high.last.?.body, "\"reasoning_effort\": \"high\"") != null);
    try testing.expect(std.mem.indexOf(u8, ft_high.last.?.body, "\"thinking\"") == null);
}
