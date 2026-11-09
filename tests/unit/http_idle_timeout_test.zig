//! CONTRATO unit:http-idle-timeout — el plazo del request al modelo cuenta
//! INACTIVIDAD, no tiempo total (plan «reintentos persistentes», 2026-11-09).
//!
//! Antes, los 600 s de THRIFTY_HTTP_TIMEOUT eran un plazo total aunque la
//! respuesta llegara en streaming: Opus con esfuerzo max mandó 49k tokens de
//! razonamiento en 459 s y el paso siguiente pasaba de 600 s; el plazo lo
//! cortó dos veces y el turno murió toda la noche (sesión j58y71hh). Ahora:
//! - httpclient: `idle_timeout_seconds` se reinicia con cada pedazo; un goteo
//!   largo pasa y un servidor mudo vence con HttpIdleTimeout. El plazo total
//!   (`timeout_seconds`) sigue igual.
//! - litellm: `Request.timeout_s` es la inactividad (error.HttpTimeout, «sin
//!   respuesta en Ns») y `total_timeout_s` el tope de seguridad
//!   (error.HttpDeadlineExceeded, 3600 s, THRIFTY_HTTP_TOTAL_TIMEOUT).
//! - Las tres clases HTTP tratan el tope total como un timeout más: un
//!   reintento y TimeoutError con su propio texto.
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
const testing = std.testing;

const PORT: u16 = 21851;
const BASE = "http://127.0.0.1:21851";

/// /trickle: SSE con 8 pedazos cada 0.4 s (~3.2 s) y cierre limpio.
/// /stall: la cabecera y un pedazo; después, silencio 30 s.
/// /hang: acepta y no contesta en 30 s.
const SERVER =
    \\import http.server, time, sys, os, threading
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def _ok(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_GET(self):
    \\        self._ok()
    \\    def _chunk(self, data):
    \\        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n"); self.wfile.flush()
    \\    def do_POST(self):
    \\        self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        if self.path in ("/trickle", "/stall"):
    \\            self.send_response(200)
    \\            self.send_header("Content-Type", "text/event-stream")
    \\            self.send_header("Transfer-Encoding", "chunked")
    \\            self.end_headers()
    \\            if self.path == "/stall":
    \\                self._chunk(b'data: {"i": 0}\n\n')
    \\                time.sleep(30)
    \\                return
    \\            for i in range(8):
    \\                self._chunk(b'data: {"i": %d}\n\n' % i)
    \\                time.sleep(0.4)
    \\            self._chunk(b"data: fin\n\n")
    \\            self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
    \\            return
    \\        if self.path == "/hang":
    \\            time.sleep(30)
    \\        self._ok()
    \\ppid = os.getppid()
    \\def watchdog():
    \\    while os.getppid() == ppid: time.sleep(0.5)
    \\    os._exit(0)
    \\threading.Thread(target=watchdog, daemon=True).start()
    \\s = http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H)
    \\s.daemon_threads = True
    \\s.serve_forever()
;

const Server = struct {
    child: std.process.Child,
    threaded: std.Io.Threaded,

    fn start(self: *Server, a: std.mem.Allocator, tmp: *testing.TmpDir) !void {
        const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/idle.py", .{tmp.sub_path[0..]});
        try helpers.writeFile(a, rel, SERVER);
        self.threaded = std.Io.Threaded.init(a, .{});
        const port = try std.fmt.allocPrint(a, "{d}", .{PORT});
        self.child = try std.process.spawn(self.threaded.io(), .{
            .argv = &[_][]const u8{ "python3", rel, port },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (httpclient.get(a, BASE ++ "/ok", .{})) |r| {
                if (r.status == 200) return;
            } else |_| sleepMs(50);
        }
        return error.ServerNotReady;
    }

    fn stop(self: *Server) void {
        self.child.kill(self.threaded.io());
    }
};

fn sleepMs(ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

fn nowMs() i64 {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    return std.Io.Clock.awake.now(t.io()).toMilliseconds();
}

const CountChunks = struct {
    chunks: usize = 0,

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *CountChunks = @ptrCast(@alignCast(ctx));
        if (bytes.len > 0) self.chunks += 1;
    }
};

test "inactividad: un goteo de 3 s pasa con idle de 1 s; el plazo total de 1 s lo corta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv: Server = undefined;
    try srv.start(a, &tmp);
    defer srv.stop();

    // Streaming (con sink): cada pedazo reinicia la ventana de 1 s.
    var sink = CountChunks{};
    const streamed = try httpclient.post(a, BASE ++ "/trickle", "{}", .{
        .idle_timeout_seconds = 1,
        .body_sink = .{ .ctx = &sink, .write = CountChunks.write },
    });
    try testing.expectEqual(@as(u16, 200), streamed.status);
    try testing.expect(std.mem.indexOf(u8, streamed.body, "data: fin") != null);
    try testing.expect(sink.chunks >= 8);

    // Sin sink: el cuerpo también se lee por pedazos y cuenta como avance.
    const plain = try httpclient.post(a, BASE ++ "/trickle", "{}", .{ .idle_timeout_seconds = 1 });
    try testing.expect(std.mem.indexOf(u8, plain.body, "data: fin") != null);

    // El plazo total de siempre sí lo corta.
    const started = nowMs();
    try testing.expectError(error.HttpTimeout, httpclient.post(a, BASE ++ "/trickle", "{}", .{ .timeout_seconds = 1 }));
    try testing.expect(nowMs() - started < 2_500);
}

test "inactividad: un servidor que se calla vence con HttpIdleTimeout en segundos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv: Server = undefined;
    try srv.start(a, &tmp);
    defer srv.stop();

    // Un pedazo y silencio: con sink.
    var sink = CountChunks{};
    var started = nowMs();
    try testing.expectError(error.HttpIdleTimeout, httpclient.post(a, BASE ++ "/stall", "{}", .{
        .idle_timeout_seconds = 1,
        .body_sink = .{ .ctx = &sink, .write = CountChunks.write },
    }));
    try testing.expect(sink.chunks >= 1);
    try testing.expect(nowMs() - started < 3_000);

    // Nada de nada (ni cabecera), sin sink.
    started = nowMs();
    try testing.expectError(error.HttpIdleTimeout, httpclient.post(a, BASE ++ "/hang", "{}", .{ .idle_timeout_seconds = 1 }));
    try testing.expect(nowMs() - started < 3_000);

    // El abort sigue ganando a un plazo holgado.
    var flag = std.atomic.Value(bool).init(true);
    try testing.expectError(error.Aborted, httpclient.post(a, BASE ++ "/hang", "{}", .{ .idle_timeout_seconds = 5, .cancel = &flag }));
}

test "litellm: inactividad → HttpTimeout, tope total → HttpDeadlineExceeded, goteo largo pasa" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv: Server = undefined;
    try srv.start(a, &tmp);
    defer srv.stop();

    const transport = litellm.defaultTransport();
    // Silencio tras un pedazo: el error de siempre («sin respuesta en Ns»).
    try testing.expectError(error.HttpTimeout, transport.call(transport.ctx, a, .{ .url = BASE ++ "/stall", .body = "{}", .timeout_s = 1 }));
    // Un goteo de 3 s con inactividad de 1 s: pasa entero.
    const ok = try transport.call(transport.ctx, a, .{ .url = BASE ++ "/trickle", .body = "{}", .timeout_s = 1 });
    try testing.expectEqual(@as(u16, 200), ok.status);
    try testing.expect(std.mem.indexOf(u8, ok.body, "data: fin") != null);
    // El mismo goteo con tope total de 1 s: HttpDeadlineExceeded.
    try testing.expectError(error.HttpDeadlineExceeded, transport.call(transport.ctx, a, .{ .url = BASE ++ "/trickle", .body = "{}", .timeout_s = 5, .total_timeout_s = 1 }));
}

// ---------- clases HTTP con transporte falso ----------

const FakeTransport = struct {
    fail: ?anyerror = null,
    calls: usize = 0,
    last_timeout_s: u32 = 0,
    last_total_s: u32 = 0,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last_timeout_s = req.timeout_s;
        self.last_total_s = req.total_timeout_s;
        if (self.fail) |e| return e;
        return .{ .status = 200, .body = try alloc.dupe(u8, VALID_CHAT) };
    }

    fn runtime(self: *FakeTransport) litellm.Runtime {
        return .{ .transport = .{ .ctx = self, .call = call }, .sleep_fn = noSleep };
    }
};

fn noSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

const VALID_CHAT =
    \\{"id":"x","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"hecho","tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{\"command\":\"echo hola\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"cost":0.01}}
;

fn userMessages(a: std.mem.Allocator) ![]const std.json.Value {
    var user: std.json.ObjectMap = .empty;
    try user.put(a, "role", .{ .string = "user" });
    try user.put(a, "content", .{ .string = "hola" });
    const out = try a.alloc(std.json.Value, 1);
    out[0] = .{ .object = user };
    return out;
}

test "el tope total vencido es un timeout más: un reintento y TimeoutError con su texto, en las tres clases" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ib = exceptions.InterruptBuffer{};

    var ft = FakeTransport{ .fail = error.HttpDeadlineExceeded };
    const m = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, ft.runtime());
    try testing.expectError(error.TimeoutError, m.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 2), ft.calls);
    try testing.expectEqualStrings("Timeout: la respuesta superó el plazo total de 3600s", m.lastProviderErrorText());

    var rt = FakeTransport{ .fail = error.HttpDeadlineExceeded };
    const rm = try litellm_response.LitellmResponseModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, null, rt.runtime());
    try testing.expectError(error.TimeoutError, rm.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 2), rt.calls);
    try testing.expect(std.mem.indexOf(u8, rm.lastProviderErrorText(), "plazo total de 3600s") != null);

    var pt = FakeTransport{ .fail = error.HttpDeadlineExceeded };
    const pm = try providers.ProviderModel.init(a, .{ .spec_name = "openrouter", .model_name = "fake/model" }, null, pt.runtime());
    try testing.expectError(error.TimeoutError, pm.query(a, msgs, &ib));
    try testing.expectEqual(@as(usize, 2), pt.calls);
    try testing.expect(std.mem.indexOf(u8, pm.lastProviderErrorText(), "plazo total de 3600s") != null);

    // El aviso de la TUI explica cuál plazo venció y sugiere reintentar.
    const line = try registry.apiErrorLineFor(a, "TimeoutError", m.lastProviderErrorText(), .{});
    try testing.expectEqualStrings("API: TimeoutError (la respuesta superó el plazo total de 3600s) — el turno se cerró; reintenta", line);
}

test "THRIFTY_HTTP_TOTAL_TIMEOUT fija el tope total (0 = sin tope; inválido → 3600) y viaja en el Request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try userMessages(a);
    var ib = exceptions.InterruptBuffer{};

    var none = try helpers.makeEnv(a, &.{});
    try testing.expectEqual(@as(u32, 3600), litellm.resolveHttpTotalTimeout(&none));
    var zero = try helpers.makeEnv(a, &.{.{ "THRIFTY_HTTP_TOTAL_TIMEOUT", "0" }});
    try testing.expectEqual(@as(u32, 0), litellm.resolveHttpTotalTimeout(&zero));
    var bad = try helpers.makeEnv(a, &.{.{ "THRIFTY_HTTP_TOTAL_TIMEOUT", "mucho" }});
    try testing.expectEqual(@as(u32, 3600), litellm.resolveHttpTotalTimeout(&bad));
    var env = try helpers.makeEnv(a, &.{ .{ "THRIFTY_HTTP_TOTAL_TIMEOUT", "120" }, .{ "THRIFTY_HTTP_TIMEOUT", "9" } });
    try testing.expectEqual(@as(u32, 120), litellm.resolveHttpTotalTimeout(&env));

    var ft = FakeTransport{};
    const m = try litellm.LitellmModel.init(a, .{ .model_name = "openai/fake", .cost_tracking = "ignore_errors" }, &env, ft.runtime());
    _ = try m.query(a, msgs, &ib);
    try testing.expectEqual(@as(u32, 9), ft.last_timeout_s);
    try testing.expectEqual(@as(u32, 120), ft.last_total_s);

    var pt = FakeTransport{};
    const pm = try providers.ProviderModel.init(a, .{ .spec_name = "openrouter", .model_name = "fake/model" }, &env, pt.runtime());
    _ = try pm.query(a, msgs, &ib);
    try testing.expectEqual(@as(u32, 120), pt.last_total_s);
}
