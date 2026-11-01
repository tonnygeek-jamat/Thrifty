//! CONTRATO unit:tui-latency — la TUI no agrega esperas fijas entre la
//! respuesta del modelo y lo que sigue del turno.
//!
//! Lo que fija este contrato:
//! - Cuando el modelo responde, el turno sigue de inmediato: la espera del
//!   query despierta con la respuesta, no al final de un tick de repintado
//!   (fx despierta por evento; un sueño fijo de 120 ms costaba ~60 ms por
//!   llamada al modelo y ~120 ms con respuestas instantáneas).
//! - Mientras el modelo piensa, la TUI sigue repintando al mismo ritmo
//!   (reloj del turno, vista previa del razonamiento, teclado).
//! - Los POST con `keep_alive` reusan la conexión del anterior (fx: pool
//!   del proceso; contra open.bigmodel.cn ≈85 ms menos por llamada), y el
//!   pool nunca entrega una conexión muerta o sucia: la ociosa que el
//!   servidor cerró, la de otro origen o la que pasó el TTL se descartan
//!   antes de mandar nada; un abort, un `Connection: close` o un envío
//!   cortado no vuelven al pool. Solo un envío cortado a medias se rehace
//!   solo; un request que salió entero nunca se reenvía (cobraría dos
//!   veces). Sin `keep_alive`, cada POST abre la suya como siempre.
const std = @import("std");
const builtin = @import("builtin");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const app_mod = miniswe.tui.app;
const httpclient = miniswe.httpclient;
const test_models = miniswe.models.test_models;
const testing = std.testing;

fn toolcallReply(alloc: std.mem.Allocator, id: []const u8, cmd: []const u8) !std.json.Value {
    var args: std.json.ObjectMap = .empty;
    try args.put(alloc, "command", .{ .string = cmd });
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    try function.put(alloc, "arguments", .{ .string = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = args }, .{}) });
    var call: std.json.ObjectMap = .empty;
    try call.put(alloc, "id", .{ .string = id });
    try call.put(alloc, "type", .{ .string = "function" });
    try call.put(alloc, "function", .{ .object = function });
    var calls = std.json.Array.init(alloc);
    try calls.append(.{ .object = call });
    var act: std.json.ObjectMap = .empty;
    try act.put(alloc, "command", .{ .string = cmd });
    try act.put(alloc, "tool_call_id", .{ .string = id });
    var actions = std.json.Array.init(alloc);
    try actions.append(.{ .object = act });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    try extra.put(alloc, "cost", .{ .float = 0.01 });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "tool_calls", .{ .array = calls });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

/// Salida especial del modelo determinista: el query duerme `secs` y sigue
/// con la siguiente salida (simula a un modelo que tarda en responder).
fn thinkFor(alloc: std.mem.Allocator, secs: []const u8) !std.json.Value {
    var act: std.json.ObjectMap = .empty;
    try act.put(alloc, "command", .{ .string = try std.fmt.allocPrint(alloc, "/sleep {s}", .{secs}) });
    var actions = std.json.Array.init(alloc);
    try actions.append(.{ .object = act });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

fn finalReply(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = text });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "cost", .{ .float = 0.01 });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

fn appWith(alloc: std.mem.Allocator, replies: []const std.json.Value) !*app_mod.ThriftyApp {
    const model = try test_models.DeterministicToolcallModel.init(alloc, .{ .outputs = replies });
    return app_mod.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .timeout = 60 }) },
    });
}

fn send(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn nowMs() i64 {
    const ts = std.Io.Clock.awake.now(std.testing.io);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack[haystack.len -| 4000..] });
        return error.TestExpectedContains;
    }
}

test "ocho pasos con un modelo instantáneo no esperan un tick fijo por respuesta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // 8 pasos de `true` y la respuesta final: 9 queries que vuelven al
    // instante. Con un sueño fijo de 120 ms por query el turno no baja de
    // 9 × 120 = 1080 ms; despertando con la respuesta cuesta lo que cuestan
    // los 8 comandos (decenas de ms).
    var replies: [9]std.json.Value = undefined;
    for (replies[0..8], 0..) |*r, i| r.* = try toolcallReply(alloc, try std.fmt.allocPrint(alloc, "call_{d}", .{i}), "true");
    replies[8] = try finalReply(alloc, "listo-latencia");
    const app = try appWith(alloc, &replies);
    defer app.deinit();

    const start = nowMs();
    try send(app, "corre ocho pasos");
    const elapsed = nowMs() - start;

    try expectContains(try app.transcriptTextForTesting(alloc), "listo-latencia");
    if (elapsed >= 700) std.debug.print("\nel turno de 9 queries instantáneos tardó {d} ms\n", .{elapsed});
    try testing.expect(elapsed < 700);
}

/// Cuenta las vueltas de la espera mientras el query está en vuelo: cada
/// vuelta sondea el teclado (Esc, steering) llamando al hook una vez.
const PollsWhileThinking = struct {
    app: *app_mod.ThriftyApp = undefined,
    polls: usize = 0,

    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.app.query_pending.load(.acquire)) self.polls += 1;
        return false;
    }
};

test "mientras el modelo piensa la TUI sigue sondeando y repintando al ritmo de siempre" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Un query de 0.6 s con el tick de 120 ms: ~5 vueltas de la espera, y
    // en cada una la TUI lee el teclado y repinta (reloj, vista previa).
    // Una espera que solo despertara con la respuesta dejaría una vuelta.
    const replies = [_]std.json.Value{ try thinkFor(alloc, "0.6"), try finalReply(alloc, "listo-pensando") };
    const app = try appWith(alloc, &replies);
    defer app.deinit();
    var hook = PollsWhileThinking{ .app = app };
    app.opts.cancel_hook = PollsWhileThinking.poll;
    app.opts.cancel_ctx = &hook;

    const before = app.frame_seq;
    try send(app, "piensa un rato");
    const painted = app.frame_seq - before;

    try expectContains(try app.transcriptTextForTesting(alloc), "listo-pensando");
    if (hook.polls < 4) std.debug.print("\nsolo {d} vueltas de la espera en un query de 0.6 s\n", .{hook.polls});
    try testing.expect(hook.polls >= 4);
    // Cada vuelta que no es la última repinta, además de los repintados del
    // resto del turno.
    try testing.expect(painted >= hook.polls);
}

// --- Pool de conexiones de los POST del modelo ---------------------------

/// argv: archivo del puerto, log, modo. Puerto que asigna el sistema (sin
/// choques con servidores huérfanos). Cada POST deja en el log su cuerpo y
/// el puerto del cliente (su conexión). Modos:
/// - keep: keep-alive normal;
/// - drop: cierra el socket tras responder SIN avisar (la conexión ociosa
///   del cliente queda muerta: el caso real de un servidor que la recicla);
/// - close: responde con `Connection: close`;
/// - slow: el POST con cuerpo "lento" tarda 2 s en responder;
/// - rst_big: a un cuerpo de más de 1 MiB le corta la conexión con RST sin
///   leerlo (el envío del cliente falla a medias);
/// - cut: al POST con cuerpo "cortame" lo lee entero y cierra sin responder
///   (un servidor que se cae después de procesar);
/// - idle: cierra la conexión que pasa más de 0.3 s ociosa (su keep-alive);
/// - gzip: si el cliente acepta gzip, responde gzip + chunked.
const POOL_SERVER =
    \\import gzip, http.server, json, socket, struct, sys, time
    \\port_file, log, mode = sys.argv[1], sys.argv[2], sys.argv[3]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    timeout = 0.3 if mode == "idle" else None
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        size = int(self.headers.get("Content-Length", 0))
    \\        if mode == "gzip" and "gzip" in self.headers.get("Accept-Encoding", ""):
    \\            body = self.rfile.read(size).decode()
    \\            with open(log, "a") as f:
    \\                f.write(json.dumps({"conn": self.client_address[1], "body": body}) + "\n")
    \\            data = gzip.compress(json.dumps({"eco": body}).encode())
    \\            self.send_response(200); self.send_header("Content-Type", "application/json")
    \\            self.send_header("Content-Encoding", "gzip"); self.send_header("Transfer-Encoding", "chunked")
    \\            self.end_headers()
    \\            self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n0\r\n\r\n"); self.wfile.flush()
    \\            return
    \\        if mode == "rst_big" and size > (1 << 20):
    \\            with open(log, "a") as f:
    \\                f.write(json.dumps({"conn": self.client_address[1], "body": "grande-cortado"}) + "\n")
    \\            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    \\            self.close_connection = True
    \\            self.connection.close()
    \\            return
    \\        body = self.rfile.read(size).decode()
    \\        with open(log, "a") as f:
    \\            f.write(json.dumps({"conn": self.client_address[1], "body": body}) + "\n")
    \\        if mode == "cut" and body == "cortame":
    \\            self.close_connection = True
    \\            self.connection.close()
    \\            return
    \\        if mode == "slow" and body == "lento":
    \\            time.sleep(2)
    \\        data = json.dumps({"eco": body}).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data)))
    \\        if mode == "close":
    \\            self.send_header("Connection", "close")
    \\        self.end_headers(); self.wfile.write(data); self.wfile.flush()
    \\        if mode == "drop":
    \\            self.close_connection = True
    \\httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    \\with open(port_file, "w") as f:
    \\    f.write(str(httpd.server_port))
    \\httpd.serve_forever()
;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

fn sleepMs(ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

const PoolServer = struct {
    threaded: std.Io.Threaded,
    child: std.process.Child,
    log: []const u8,
    url: []const u8,

    fn start(a: std.mem.Allocator, tmp: *testing.TmpDir, mode: []const u8) !*PoolServer {
        const self = try a.create(PoolServer);
        const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        const script = try std.fmt.allocPrint(a, "{s}/pool.py", .{dir});
        const port_file = try std.fmt.allocPrint(a, "{s}/pool.port", .{dir});
        self.log = try std.fmt.allocPrint(a, "{s}/pool.log", .{dir});
        try helpers.writeFile(a, script, POOL_SERVER);
        try helpers.writeFile(a, self.log, "");
        self.threaded = std.Io.Threaded.init(a, .{});
        self.child = try std.process.spawn(self.threaded.io(), .{
            .argv = &.{ "python3", script, port_file, self.log, mode },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var port_text: []const u8 = "";
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (helpers.readFileAlloc(a, port_file)) |text| {
                if (std.mem.trim(u8, text, " \n\r\t").len > 0) {
                    port_text = text;
                    break;
                }
            } else |_| {}
            sleepMs(25);
        }
        const port = std.fmt.parseInt(u16, std.mem.trim(u8, port_text, " \n\r\t"), 10) catch return error.ServerPortNotReady;
        const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port});
        var ready = false;
        tries = 0;
        while (tries < 200 and !ready) : (tries += 1) {
            if (httpclient.get(a, try std.fmt.allocPrint(a, "{s}/ok", .{base}), .{})) |r| {
                ready = r.status == 200;
            } else |_| sleepMs(25);
        }
        if (!ready) return error.ServerNotReady;
        self.url = try std.fmt.allocPrint(a, "{s}/v1/chat/completions", .{base});
        return self;
    }

    fn stop(self: *PoolServer) void {
        self.child.kill(self.threaded.io());
    }

    /// Puerto del cliente de cada POST que llegó al servidor, en orden.
    fn conns(self: *PoolServer, a: std.mem.Allocator) ![]i64 {
        const raw = try helpers.readFileAlloc(a, self.log);
        var out: std.ArrayList(i64) = .empty;
        var it = std.mem.tokenizeScalar(u8, raw, '\n');
        while (it.next()) |line| try out.append(a, (try helpers.parseJson(a, line)).object.get("conn").?.integer);
        return out.items;
    }
};

fn raiseAfter(flag: *std.atomic.Value(bool), ms: i64) void {
    sleepMs(ms);
    flag.store(true, .release);
}

test "dos POST con keep_alive van por la misma conexión" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try PoolServer.start(a, &tmp, "keep");
    defer srv.stop();

    const r1 = try httpclient.post(a, srv.url, "uno", .{ .keep_alive = true });
    const r2 = try httpclient.post(a, srv.url, "dos", .{ .keep_alive = true });
    try testing.expectEqual(@as(u16, 200), r1.status);
    try expectContains(r2.body, "dos");
    const cs = try srv.conns(a);
    try testing.expectEqual(@as(usize, 2), cs.len);
    try testing.expectEqual(cs[0], cs[1]);
}

test "sin keep_alive cada POST abre su conexión, como siempre" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try PoolServer.start(a, &tmp, "keep");
    defer srv.stop();

    _ = try httpclient.post(a, srv.url, "uno", .{});
    _ = try httpclient.post(a, srv.url, "dos", .{});
    const cs = try srv.conns(a);
    try testing.expectEqual(@as(usize, 2), cs.len);
    try testing.expect(cs[0] != cs[1]);
}

test "si el servidor cerró la conexión ociosa, el POST siguiente se rehace al instante y llega una sola vez" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try PoolServer.start(a, &tmp, "drop");
    defer srv.stop();

    _ = try httpclient.post(a, srv.url, "uno", .{ .keep_alive = true });
    // Que el FIN del servidor llegue antes del siguiente request.
    sleepMs(100);
    const start = nowMs();
    const r2 = try httpclient.post(a, srv.url, "dos", .{ .keep_alive = true });
    const elapsed = nowMs() - start;
    try expectContains(r2.body, "dos");
    const cs = try srv.conns(a);
    // El intento sobre la conexión muerta nunca llegó: dos requests, cada
    // uno en su conexión, y sin backoff de por medio.
    try testing.expectEqual(@as(usize, 2), cs.len);
    try testing.expect(cs[0] != cs[1]);
    try testing.expect(elapsed < 1500);
}

test "un POST abortado no deja su conexión en el pool" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try PoolServer.start(a, &tmp, "slow");
    defer srv.stop();

    _ = try httpclient.post(a, srv.url, "uno", .{ .keep_alive = true });
    var flag = std.atomic.Value(bool).init(false);
    const t = try std.Thread.spawn(.{}, raiseAfter, .{ &flag, 300 });
    const aborted = httpclient.post(a, srv.url, "lento", .{ .keep_alive = true, .cancel = &flag });
    t.join();
    try testing.expectError(error.Aborted, aborted);
    const r3 = try httpclient.post(a, srv.url, "tres", .{ .keep_alive = true });
    try expectContains(r3.body, "tres");
    const cs = try srv.conns(a);
    try testing.expectEqual(@as(usize, 3), cs.len);
    // "lento" iba por la conexión de "uno"; al abortarse quedó a medias y
    // no se reusa: "tres" abre otra.
    try testing.expectEqual(cs[0], cs[1]);
    try testing.expect(cs[2] != cs[1]);
}

test "una respuesta con Connection: close no se reusa y el POST siguiente no falla" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try PoolServer.start(a, &tmp, "close");
    defer srv.stop();

    _ = try httpclient.post(a, srv.url, "uno", .{ .keep_alive = true });
    const r2 = try httpclient.post(a, srv.url, "dos", .{ .keep_alive = true });
    try expectContains(r2.body, "dos");
    const cs = try srv.conns(a);
    try testing.expectEqual(@as(usize, 2), cs.len);
    try testing.expect(cs[0] != cs[1]);
}

test "una conexión ociosa más que el TTL se descarta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try PoolServer.start(a, &tmp, "keep");
    defer srv.stop();

    const saved = httpclient.pool_idle_ttl_ms;
    httpclient.pool_idle_ttl_ms = 100;
    defer httpclient.pool_idle_ttl_ms = saved;
    _ = try httpclient.post(a, srv.url, "uno", .{ .keep_alive = true });
    sleepMs(300);
    _ = try httpclient.post(a, srv.url, "dos", .{ .keep_alive = true });
    const cs = try srv.conns(a);
    try testing.expectEqual(@as(usize, 2), cs.len);
    try testing.expect(cs[0] != cs[1]);
}

const Collect = struct {
    got: std.ArrayList(u8) = .empty,
    alloc: std.mem.Allocator,

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *Collect = @ptrCast(@alignCast(ctx));
        self.got.appendSlice(self.alloc, bytes) catch {};
    }
};

test "con body_sink (streaming) la conexión también vuelve al pool" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try PoolServer.start(a, &tmp, "keep");
    defer srv.stop();

    var c1 = Collect{ .alloc = a };
    var c2 = Collect{ .alloc = a };
    _ = try httpclient.post(a, srv.url, "uno", .{ .keep_alive = true, .body_sink = .{ .ctx = &c1, .write = Collect.write } });
    _ = try httpclient.post(a, srv.url, "dos", .{ .keep_alive = true, .body_sink = .{ .ctx = &c2, .write = Collect.write } });
    try expectContains(c1.got.items, "uno");
    try expectContains(c2.got.items, "dos");
    const cs = try srv.conns(a);
    try testing.expectEqual(@as(usize, 2), cs.len);
    try testing.expectEqual(cs[0], cs[1]);
}

test "una conexión cuyo envío falló a medias no envenena el pool" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try PoolServer.start(a, &tmp, "rst_big");
    defer srv.stop();

    _ = try httpclient.post(a, srv.url, "uno", .{ .keep_alive = true });
    // 4 MiB que el servidor corta con RST: el envío falla sin respuesta.
    const big = try a.alloc(u8, 4 << 20);
    @memset(big, 'x');
    try testing.expect(std.meta.isError(httpclient.post(a, srv.url, big, .{ .keep_alive = true })));
    // La conexión rota no vuelve al pool: el siguiente POST normal funciona.
    const r3 = try httpclient.post(a, srv.url, "tres", .{ .keep_alive = true });
    try expectContains(r3.body, "tres");
}

test "si el servidor recibió el request entero y cortó sin responder, no se reenvía solo" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try PoolServer.start(a, &tmp, "cut");
    defer srv.stop();

    _ = try httpclient.post(a, srv.url, "uno", .{ .keep_alive = true });
    // Va por la conexión reusada; el servidor lo procesó y se cayó antes de
    // responder: reenviarlo cobraría otra generación. El error sube (litellm
    // decide, con su política) y el servidor lo vio UNA vez.
    try testing.expect(std.meta.isError(httpclient.post(a, srv.url, "cortame", .{ .keep_alive = true })));
    const raw = try helpers.readFileAlloc(a, srv.log);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw, "cortame"));
}

test "al volver a un origen cuya conexión ociosa murió, el POST no falla" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp_a = testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = testing.tmpDir(.{});
    defer tmp_b.cleanup();
    // A cierra sus conexiones ociosas a los 0.3 s; B no.
    const srv_a = try PoolServer.start(a, &tmp_a, "idle");
    defer srv_a.stop();
    const srv_b = try PoolServer.start(a, &tmp_b, "keep");
    defer srv_b.stop();

    _ = try httpclient.post(a, srv_a.url, "a1", .{ .keep_alive = true });
    _ = try httpclient.post(a, srv_b.url, "b1", .{ .keep_alive = true });
    sleepMs(500);
    _ = try httpclient.post(a, srv_b.url, "b2", .{ .keep_alive = true });
    const start = nowMs();
    const back = try httpclient.post(a, srv_a.url, "a2", .{ .keep_alive = true });
    try expectContains(back.body, "a2");
    try testing.expect(nowMs() - start < 1500);
}

test "una respuesta gzip con chunked también deja la conexión en el pool" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try PoolServer.start(a, &tmp, "gzip");
    defer srv.stop();

    const r1 = try httpclient.post(a, srv.url, "uno", .{ .keep_alive = true });
    const r2 = try httpclient.post(a, srv.url, "dos", .{ .keep_alive = true });
    try expectContains(r1.body, "uno");
    try expectContains(r2.body, "dos");
    const cs = try srv.conns(a);
    try testing.expectEqual(@as(usize, 2), cs.len);
    try testing.expectEqual(cs[0], cs[1]);
}
