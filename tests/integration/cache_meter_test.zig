//! CONTRATO integration:cache-meter — el medidor de cache con piezas reales
//! (PLAN_PARIDAD_CACHE_DSH §7 fases A, B y D).
//!
//! ThriftyApp + LitellmModel con transporte HTTP de verdad contra un
//! servidor falso de OpenAI que reporta uso con cache, + bash local, + la
//! base de sesiones en disco:
//! - el cierre conversacional guarda hora, modelo, costo y el
//!   `reasoning_content`, y el request siguiente lo reenvía literal (A1, D2);
//! - la línea del turno suma todas sus llamadas con el hit a un decimal (T3);
//! - cada request es extensión byte a byte del anterior: tool loop con tools
//!   paralelas, cierre conversacional y turno siguiente (A4);
//! - el resumen de `/compact` entra al badge y a `/usage` (T5);
//! - una respuesta sin `usage` no tumba el ctx ni entra al hit (T7);
//! - una llamada cortada con Esc queda como abortada, sin tokens (T12);
//! - `-c` restaura el mismo número de llamadas, el mismo costo y los
//!   resúmenes (T6).
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// argv: puerto, log. Cada request deja en `log` una línea JSON con los
/// bytes CRUDOS de cada mensaje y de `tools` (para el guardián del prefijo).
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\dec = json.JSONDecoder()
    \\def raw_array(body, key):
    \\    at = body.find('"%s":' % key)
    \\    if at < 0: return None
    \\    i = body.index("[", at)
    \\    out = []; i += 1
    \\    while True:
    \\        while body[i] in " \n\r\t,": i += 1
    \\        if body[i] == "]": return out
    \\        _, end = dec.raw_decode(body, i)
    \\        out.append(body[i:end]); i = end
    \\def text_of(m):
    \\    c = m.get("content")
    \\    if isinstance(c, list):
    \\        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    \\    return c or ""
    \\def usage(p, c, out):
    \\    return {"prompt_tokens": p, "completion_tokens": out, "prompt_tokens_details": {"cached_tokens": c}}
    \\def reply(msg, finish, u):
    \\    r = {"id": "resp-%d" % int(time.time() * 1000), "object": "chat.completion", "created": 7, "model": "fake",
    \\         "choices": [{"index": 0, "message": msg, "finish_reason": finish}]}
    \\    if u is not None: r["usage"] = u
    \\    return r
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        raw = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode("utf-8")
    \\        body = json.loads(raw)
    \\        tools = raw_array(raw, "tools")
    \\        with open(log, "a") as f:
    \\            f.write(json.dumps({"msgs": raw_array(raw, "messages"), "tools": json.dumps(tools)}) + "\n")
    \\        msgs = body["messages"]; last = msgs[-1]; lt = text_of(last)
    \\        if last.get("role") == "tool":
    \\            resp = reply({"role": "assistant", "content": "FIN-HERRAMIENTAS", "reasoning_content": "RAZONA-FINAL"},
    \\                         "stop", usage(12000, 11750, 30))
    \\        elif "Resume la conversación anterior" in lt:
    \\            resp = reply({"role": "assistant", "content": "## Objetivo\nRESUMEN-DEL-MODELO"}, "stop", usage(25000, 24000, 200))
    \\        elif "HERRAMIENTAS" in lt:
    \\            calls = [{"id": "c%d_%d" % (int(time.time() * 1000), i), "type": "function",
    \\                      "function": {"name": "bash", "arguments": json.dumps({"command": "echo salida-%s" % k})}}
    \\                     for i, k in enumerate(["a", "b"])]
    \\            resp = reply({"role": "assistant", "content": None, "reasoning_content": "RAZONA-PASO", "tool_calls": calls},
    \\                         "tool_calls", usage(10000, 9000, 50))
    \\        elif "CONTEXTO-GRANDE" in lt:
    \\            resp = reply({"role": "assistant", "content": "RESPUESTA-CHARLA", "reasoning_content": "RAZONA-CHARLA"},
    \\                         "stop", usage(60000, 59990, 20))
    \\        elif "SIN-USAGE" in lt:
    \\            resp = reply({"role": "assistant", "content": "RESPUESTA-SIN-USAGE"}, "stop", None)
    \\        elif "ESPERA" in lt:
    \\            time.sleep(30); resp = reply({"role": "assistant", "content": "TARDE"}, "stop", usage(1, 0, 1))
    \\        else:
    \\            resp = reply({"role": "assistant", "content": "RESPUESTA-CHARLA", "reasoning_content": "RAZONA-CHARLA"},
    \\                         "stop", usage(13000, 12990, 20))
    \\        data = json.dumps(resp).encode()
    \\        try:
    \\            self.send_response(200); self.send_header("Content-Type", "application/json")
    \\            self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\        except OSError:
    \\            pass
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const model_name = "openai/gpt-meter";

fn registerPricing(alloc: std.mem.Allocator) !void {
    if (litellm.registeredCostFor(model_name) != null) return;
    try litellm.registerCosts(alloc,
        \\[{"model_name":"openai/gpt-meter","input_cost_per_token":0.000001,"output_cost_per_token":0.000002,"cache_input_cost_per_token":0.0000001}]
    );
}

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    server: std.process.Child,
    dir: []const u8,
    sessions: []const u8,
    log: []const u8,
    base: []const u8,

    fn init(self: *Fixture, alloc: std.mem.Allocator, tmp: *testing.TmpDir, port: []const u8) !void {
        try registerPricing(alloc);
        self.alloc = alloc;
        self.threaded = std.Io.Threaded.init(alloc, .{});
        const io = self.threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        self.dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        self.sessions = try std.fmt.allocPrint(alloc, "{s}/sessions", .{self.dir});
        self.log = try std.fmt.allocPrint(alloc, "{s}/requests.jsonl", .{self.dir});
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_meter.py", .{self.dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        self.server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port, self.log },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        self.base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port});
        var ready = false;
        var tries: usize = 0;
        while (tries < 200 and !ready) : (tries += 1) {
            if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{self.base}), .{})) |r| {
                ready = r.status == 200;
            } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        if (!ready) return error.ServerNotReady;
    }

    fn deinit(self: *Fixture) void {
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    fn app(self: *Fixture, context_window: ?u32) !*tui.app.ThriftyApp {
        const alloc = self.alloc;
        const env = try alloc.create(helpers.EnvMap);
        env.* = try helpers.makeEnv(alloc, &.{
            .{ "OPENAI_API_BASE", try std.fmt.allocPrint(alloc, "{s}/v1", .{self.base}) },
            .{ "OPENAI_API_KEY", "fake-key" },
        });
        const model = try litellm.LitellmModel.init(alloc, .{
            .model_name = model_name,
            .cost_tracking = "ignore_errors",
            .search_tool = .bash,
        }, env, litellm.defaultRuntime());
        return tui.app.ThriftyApp.init(alloc, .{
            .model = model.interface(),
            .model_name = model_name,
            .model_label = model_name,
            .cwd = self.dir,
            .sessions_dir = self.sessions,
            .context_window = context_window,
            .step_limit = 0,
            .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = self.dir, .timeout = 30 }) },
            .rows = 30,
            .cols = 120,
        });
    }

    const Logged = struct { msgs: []const []const u8, tools: []const u8 };

    fn requests(self: *Fixture) ![]Logged {
        const raw = try helpers.readFileAlloc(self.alloc, self.log);
        var out: std.ArrayList(Logged) = .empty;
        var it = std.mem.tokenizeScalar(u8, raw, '\n');
        while (it.next()) |line| {
            const parsed = try std.json.parseFromSliceLeaky(Logged, self.alloc, line, .{ .allocate = .alloc_always });
            try out.append(self.alloc, parsed);
        }
        return out.items;
    }
};

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn stripSgr(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) i += 1;
            if (i < text.len) i += 1;
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn transcript(alloc: std.mem.Allocator, app: *tui.app.ThriftyApp) ![]const u8 {
    return stripSgr(alloc, try app.transcriptTextForTesting(alloc));
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack[haystack.len -| 6000..] });
        return error.TestExpectedContains;
    }
}

/// El último mensaje assistant del historial.
fn lastAssistant(app: *tui.app.ThriftyApp) ?std.json.Value {
    var i = app.messages.items.len;
    while (i > 0) {
        i -= 1;
        const m = app.messages.items[i];
        if (m != .object) continue;
        const role = m.object.get("role") orelse continue;
        if (role == .string and std.mem.eql(u8, role.string, "assistant")) return m;
    }
    return null;
}

test "cierre conversacional: hora, modelo, costo y razonamiento, y el request siguiente lo reenvía literal" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx: Fixture = undefined;
    try fx.init(alloc, &tmp, "21731");
    defer fx.deinit();
    const app = try fx.app(null);
    defer app.deinit();

    try submit(app, "hola, una charla");
    const close = lastAssistant(app) orelse return error.NoAssistant;
    try testing.expectEqualStrings("RESPUESTA-CHARLA", close.object.get("content").?.string);
    try testing.expectEqualStrings("RAZONA-CHARLA", close.object.get("reasoning_content").?.string);
    const extra = close.object.get("extra").?.object;
    try testing.expect(extra.get("timestamp").? == .float);
    try testing.expectEqualStrings(model_name, extra.get("model").?.string);
    try testing.expect(extra.get("cost").?.float > 0);
    try testing.expectEqual(@as(i64, 12990), extra.get("cached_tokens").?.integer);
    try testing.expect(std.mem.startsWith(u8, extra.get("response").?.object.get("id").?.string, "resp-"));

    try submit(app, "otra pregunta");
    const reqs = try fx.requests();
    try testing.expectEqual(@as(usize, 2), reqs.len);
    var replayed = false;
    for (reqs[1].msgs) |m| {
        const parsed = try helpers.parseJson(alloc, m);
        const content = parsed.object.get("content") orelse continue;
        if (content != .string or !std.mem.eql(u8, content.string, "RESPUESTA-CHARLA")) continue;
        const rc = parsed.object.get("reasoning_content") orelse continue;
        if (rc == .string and std.mem.eql(u8, rc.string, "RAZONA-CHARLA")) replayed = true;
    }
    if (!replayed) for (reqs[1].msgs) |m| std.debug.print("\n--- msg: {s}", .{m[0..@min(m.len, 300)]});
    try testing.expect(replayed);
}

test "la línea del turno suma todas sus llamadas y publica el hit con un decimal" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx: Fixture = undefined;
    try fx.init(alloc, &tmp, "21732");
    defer fx.deinit();
    const app = try fx.app(null);
    defer app.deinit();

    try submit(app, "HERRAMIENTAS corre dos");
    // Dos llamadas: 10 000 (9 000 cache) + 12 000 (11 750 cache).
    // Turno: 20 750 de 22 000 = 94.3%; nuevos 1 250; salida 80.
    try expectContains(try transcript(alloc, app), "(↑1.2k new · 20k cached 94.3% ↓80)");
    // Una sola llamada sin cache sigue con la gramática de siempre.
    try submit(app, "SIN-USAGE dime algo");
    try expectContains(try transcript(alloc, app), "(↑0 ↓0)");
}

test "cada request extiende al anterior byte a byte (tools paralelas, cierre y turno nuevo)" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx: Fixture = undefined;
    try fx.init(alloc, &tmp, "21733");
    defer fx.deinit();
    const app = try fx.app(null);
    defer app.deinit();

    try submit(app, "HERRAMIENTAS corre dos");
    try submit(app, "y ahora una charla");
    try submit(app, "HERRAMIENTAS otra vez");
    try submit(app, "cierra");
    const reqs = try fx.requests();
    try testing.expectEqual(@as(usize, 6), reqs.len);
    for (reqs[0 .. reqs.len - 1], reqs[1..], 0..) |prev, next, n| {
        try testing.expectEqualStrings(prev.tools, next.tools);
        try testing.expect(next.msgs.len > prev.msgs.len);
        for (prev.msgs, 0..) |m, i| {
            if (!std.mem.eql(u8, m, next.msgs[i])) {
                std.debug.print("\n--- request {d} → {d}: el mensaje {d} cambió\n--- antes: {s}\n--- después: {s}\n", .{ n, n + 1, i, m, next.msgs[i] });
                return error.PrefixBroken;
            }
        }
    }
}

test "/compact: el resumen entra al badge y a /usage, y -c lo restaura con el mismo N y $" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx: Fixture = undefined;
    try fx.init(alloc, &tmp, "21734");
    defer fx.deinit();

    // La orden manual trabaja cuando el contexto rebasa 50K: el proveedor
    // mide 60K en estos dos turnos (contrato #58). Con un límite de 1M la
    // automática (500K) no se mete en el escenario.
    const big_a = try std.mem.concat(alloc, u8, &.{ "CONTEXTO-GRANDE ", &(@as([40_000]u8, @splat('a'))) });
    const big_b = try std.mem.concat(alloc, u8, &.{ "CONTEXTO-GRANDE ", &(@as([40_000]u8, @splat('b'))) });
    var id: []const u8 = undefined;
    var calls_live: usize = 0;
    var cost_live: f64 = 0;
    var prompt_live: u64 = 0;
    {
        const app = try fx.app(1_000_000);
        defer app.deinit();
        try app.submitTextForTesting(big_a);
        try app.submitTextForTesting(big_b);
        const before = app.cumulativeTokens();
        try submit(app, "/compact");
        try testing.expectEqual(@as(u32, 1), app.compactionGenerations());
        const summary = app.summaryTokens();
        try testing.expectEqual(@as(usize, 1), summary.calls);
        try testing.expectEqual(@as(u64, 25_000), summary.totals.prompt);
        // El badge (cumulativeTokens) cuenta el resumen.
        try testing.expectEqual(before.prompt + 25_000, app.cumulativeTokens().prompt);
        const card = try stripSgr(alloc, try app.usageCardText(alloc));
        try expectContains(card, "summary ×1 · ↑25k · cached 24k 96%");
        try expectContains(card, "3 calls");
        try expectContains(card, "uncached/call");
        calls_live = app.usageTurns();
        cost_live = app.totalCost();
        prompt_live = app.cumulativeTokens().prompt;
        id = try alloc.dupe(u8, app.savedSessionId().?);
    }
    try testing.expectEqual(@as(usize, 3), calls_live);
    try testing.expect(cost_live > 0);

    const back = try fx.app(1_000_000);
    defer back.deinit();
    try back.resumeAtStartup(.{ .id = id }, true);
    try testing.expectEqual(calls_live, back.usageTurns());
    try testing.expectApproxEqAbs(cost_live, back.totalCost(), 1e-12);
    try testing.expectEqual(prompt_live, back.cumulativeTokens().prompt);
    try testing.expectEqual(@as(usize, 1), back.summaryTokens().calls);
}

test "una respuesta sin usage no tumba el ctx ni entra al hit, y /usage la cuenta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx: Fixture = undefined;
    try fx.init(alloc, &tmp, "21735");
    defer fx.deinit();
    const app = try fx.app(200_000);
    defer app.deinit();

    try submit(app, "hola");
    try testing.expectEqual(@as(u64, 13_000), app.contextTokens());
    try submit(app, "SIN-USAGE ahora");
    try testing.expectEqual(@as(u64, 13_000), app.contextTokens());
    try testing.expectEqual(@as(usize, 1), app.missingUsageCount());
    try testing.expectEqual(@as(u64, 13_000), app.lastCallTokens().?.prompt);
    const card = try stripSgr(alloc, try app.usageCardText(alloc));
    try expectContains(card, "1 llamada sin usage");
    try expectContains(card, "2 calls");
}

/// Teclea Esc cuando el request lleva unos sondeos en vuelo.
const EscWhen = struct {
    app: *tui.app.ThriftyApp = undefined,
    polls: usize = 0,
    sent: bool = false,
    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.sent or !self.app.query_pending.load(.acquire)) return false;
        self.polls += 1;
        if (self.polls < 4) return false;
        self.sent = true;
        self.app.handleTurnInput("\x1b");
        return false;
    }
};

test "una llamada cortada con Esc queda como abortada, sin inventar tokens" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx: Fixture = undefined;
    try fx.init(alloc, &tmp, "21736");
    defer fx.deinit();
    const app = try fx.app(null);
    defer app.deinit();

    var hook = EscWhen{ .app = app };
    app.opts.cancel_hook = EscWhen.poll;
    app.opts.cancel_ctx = &hook;
    try submit(app, "ESPERA mucho");
    try testing.expect(hook.sent);
    app.opts.cancel_hook = null;
    try testing.expectEqual(@as(usize, 1), app.abortedCallCount());
    try testing.expectEqual(@as(u64, 0), app.cumulativeTokens().prompt);
    const card = try stripSgr(alloc, try app.usageCardText(alloc));
    try expectContains(card, "1 abortada (Esc/steering, uso desconocido)");
}

/// argv: puerto, log. Proveedor con un límite REAL de 50 000 tokens
/// (chars/4 del body) por debajo de la ventana registrada: lo que lo pasa
/// recibe el 400 de overflow de OpenAI con la cifra.
const OVERFLOW_SCRIPT =
    \\import http.server, json, sys
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\LIMIT = 50000
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def send(self, status, obj):
    \\        data = json.dumps(obj).encode()
    \\        self.send_response(status); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\    def do_POST(self):
    \\        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        tokens = len(raw) // 4
    \\        body = json.loads(raw)
    \\        last = body["messages"][-1].get("content") or ""
    \\        if not isinstance(last, str): last = json.dumps(last)
    \\        over = tokens > LIMIT
    \\        with open(log, "a") as f: f.write(json.dumps({"tokens": tokens, "over": over}) + "\n")
    \\        if over:
    \\            return self.send(400, {"error": {"message": "This model's maximum context length is %d tokens. However, your messages resulted in %d tokens." % (LIMIT, tokens), "type": "invalid_request_error", "code": "context_length_exceeded"}})
    \\        text = "## Objetivo\nRESUMEN" if "Resume la conversación anterior" in last else "OK-GRANDE"
    \\        self.send(200, {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                        "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}],
    \\                        "usage": {"prompt_tokens": tokens, "completion_tokens": 5}})
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

test "un proveedor con límite menor que la ventana registrada: se aprende y no vuelve a desbordar" {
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_overflow.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/overflow.jsonl", .{dir});
    try helpers.writeFile(alloc, script, OVERFLOW_SCRIPT);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "21737", log },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = "http://127.0.0.1:21737";
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, base ++ "/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    const env = try alloc.create(helpers.EnvMap);
    env.* = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", base ++ "/v1" },
        .{ "OPENAI_API_KEY", "fake-key" },
    });
    const model = try litellm.LitellmModel.init(alloc, .{ .model_name = "openai/gpt-overflow", .cost_tracking = "ignore_errors" }, env, litellm.defaultRuntime());
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .model_name = "openai/gpt-overflow",
        .model_label = "openai/gpt-overflow",
        .cwd = dir,
        .context_window = 1_048_576,
        .step_limit = 0,
        .rows = 30,
        .cols = 120,
    });
    defer app.deinit();

    // 20 turnos de ~5k tokens contra un límite real de 50k: el 10.º desborda
    // (se aprende 50k), y después la compactación automática corre antes de
    // llegar al límite (sin aprender, el ~19.º volvería a desbordar).
    var turn: usize = 0;
    var noticed = false;
    while (turn < 20) : (turn += 1) {
        const big = try alloc.alloc(u8, 20_000);
        @memset(big, @intCast('a' + turn % 26));
        try app.submitTextForTesting(try std.mem.concat(alloc, u8, &.{ "charla ", big }));
        // El transcript tiene tope de bytes: el aviso se busca en su turno.
        if (std.mem.indexOf(u8, try transcript(alloc, app), "ventana real ≈50k (el proveedor rechazó por tamaño; el registro decía 1M)") != null) noticed = true;
    }
    const raw = try helpers.readFileAlloc(alloc, log);
    const overs = std.mem.count(u8, raw, "\"over\": true");
    try testing.expectEqual(@as(usize, 1), overs);
    try testing.expectEqual(@as(?u32, 50_000), app.opts.context_window);
    try testing.expect(noticed);
    try testing.expect(app.compactionGenerations() >= 2);
}
