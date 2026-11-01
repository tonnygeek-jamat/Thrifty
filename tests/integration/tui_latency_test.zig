//! CONTRATO integration:tui-latency — lo que cuesta el arnés entre una
//! respuesta del modelo y el request siguiente, con piezas reales:
//! ThriftyApp + modelo HTTP + bash local, contra un servidor falso que
//! responde al instante y registra cuándo mandó cada respuesta y cuándo
//! llegó el request siguiente.
//!
//! - Seis pasos de `true`: la suma de esos huecos queda muy por debajo del
//!   piso que ponía una espera fija de 120 ms por query (6 × 120 = 720 ms).
//! - Los siete requests del turno van por UNA conexión (pool keep-alive,
//!   como fx); `THRIFTY_HTTP_KEEPALIVE=0` vuelve a una por llamada.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// argv: puerto, log, pasos. Cada request recibe `true` hasta juntar
/// <pasos> resultados de herramienta; después, la respuesta final. Responde
/// en SSE si el request pide stream. El log guarda, por request, cuándo
/// llegó, cuándo salió la respuesta y el puerto del cliente (su conexión).
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port, log, steps = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        t_arrive = time.time()
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        done = sum(1 for m in body["messages"] if m.get("role") == "tool")
    \\        if done < steps:
    \\            call = {"id": "c%d" % done, "type": "function",
    \\                    "function": {"name": "bash", "arguments": json.dumps({"command": "true"})}}
    \\            msg, finish = {"role": "assistant", "content": "", "tool_calls": [call]}, "tool_calls"
    \\        else:
    \\            msg, finish = {"role": "assistant", "content": "listo-latencia"}, "stop"
    \\        usage = {"prompt_tokens": 10, "completion_tokens": 5}
    \\        if body.get("stream"):
    \\            delta = dict(msg)
    \\            if "tool_calls" in delta:
    \\                delta["tool_calls"] = [dict(c, index=i) for i, c in enumerate(delta["tool_calls"])]
    \\            events = [{"choices": [{"index": 0, "delta": delta, "finish_reason": None}]},
    \\                      {"choices": [{"index": 0, "delta": {}, "finish_reason": finish}], "usage": usage}]
    \\            data = b"".join(b"data: " + json.dumps(e).encode() + b"\n\n" for e in events) + b"data: [DONE]\n\n"
    \\            ctype = "text/event-stream"
    \\        else:
    \\            data = json.dumps({"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": finish}], "usage": usage}).encode()
    \\            ctype = "application/json"
    \\        self.send_response(200); self.send_header("Content-Type", ctype)
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers()
    \\        self.wfile.write(data); self.wfile.flush()
    \\        with open(log, "a") as f:
    \\            f.write(json.dumps({"t_arrive": t_arrive, "t_sent": time.time(), "conn": self.client_address[1], "tools": done}) + "\n")
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

fn neverCancel(_: *anyopaque) bool {
    return false;
}

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack[haystack.len -| 6000..] });
        return error.TestExpectedContains;
    }
}

fn sleepMs(ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

const Hit = struct { t_arrive: f64, t_sent: f64, conn: i64, tools: i64 };

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    dir: []const u8,
    log: []const u8,
    server: std.process.Child,

    fn init(alloc: std.mem.Allocator, sub_path: []const u8, port: []const u8, steps: []const u8) !*Fixture {
        const self = try alloc.create(Fixture);
        self.alloc = alloc;
        self.threaded = std.Io.Threaded.init(alloc, .{});
        const io = self.threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        self.dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, sub_path });
        try helpers.makeDir(alloc, self.dir);
        self.log = try std.fmt.allocPrint(alloc, "{s}/requests.log", .{self.dir});
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_latency.py", .{self.dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        self.server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port, self.log, steps },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port});
        var ready = false;
        var tries: usize = 0;
        while (tries < 200 and !ready) : (tries += 1) {
            if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{base}), .{})) |r| {
                ready = r.status == 200;
            } else |_| sleepMs(50);
        }
        if (!ready) return error.ServerNotReady;
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    fn app(self: *Fixture, port: []const u8, keepalive_env: ?[]const u8) !*tui.app.ThriftyApp {
        const alloc = self.alloc;
        var env = try helpers.makeEnv(alloc, &.{
            .{ "OPENAI_API_BASE", try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port}) },
            .{ "OPENAI_API_KEY", "fake-key" },
        });
        if (keepalive_env) |v| try env.put("THRIFTY_HTTP_KEEPALIVE", v);
        var base_cfg: std.json.ObjectMap = .empty;
        try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
        const cfg: std.json.Value = .{ .object = base_cfg };
        const model = try miniswe.models.getModel(alloc, "openai/fake", &cfg, &env, .{});
        switch (model) {
            .litellm => |m| m.runtime = litellm.defaultRuntime(),
            else => {},
        }
        return tui.app.ThriftyApp.init(alloc, .{
            .model = model,
            .model_name = "openai/fake",
            .model_label = "openai/fake",
            .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = self.dir, .timeout = 30 }) },
            .cwd = self.dir,
            .rows = 30,
            .cols = 100,
            .step_limit = 0,
            .cancel_hook = neverCancel,
        });
    }

    /// Lo que registró el servidor, un renglón por request.
    fn hits(self: *Fixture) ![]Hit {
        const raw = try helpers.readFileAlloc(self.alloc, self.log);
        var out: std.ArrayList(Hit) = .empty;
        var it = std.mem.tokenizeScalar(u8, raw, '\n');
        while (it.next()) |line| {
            const v = try helpers.parseJson(self.alloc, line);
            const o = v.object;
            try out.append(self.alloc, .{
                .t_arrive = numberOf(o.get("t_arrive").?),
                .t_sent = numberOf(o.get("t_sent").?),
                .conn = o.get("conn").?.integer,
                .tools = o.get("tools").?.integer,
            });
        }
        return out.items;
    }
};

fn numberOf(v: std.json.Value) f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}

/// Milisegundos que el arnés tardó entre cada respuesta y el request que la
/// siguió, sumados sobre todos los pasos.
fn harnessGapMs(hs: []const Hit) i64 {
    var total: f64 = 0;
    for (hs[0 .. hs.len - 1], hs[1..]) |a, b| total += (b.t_arrive - a.t_sent) * 1000.0;
    return @intFromFloat(total);
}

test "seis pasos instantáneos: el arnés no suma una espera fija por respuesta del modelo" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], "20980", "6");
    defer fx.deinit();

    const app = try fx.app("20980", null);
    defer app.deinit();
    try submit(app, "seis pasos");

    try expectContains(try app.transcriptTextForTesting(alloc), "listo-latencia");
    const hs = try fx.hits();
    try testing.expectEqual(@as(usize, 7), hs.len);
    const gap = harnessGapMs(hs);
    if (gap >= 450) std.debug.print("\nhuecos del arnés en 6 pasos: {d} ms\n", .{gap});
    try testing.expect(gap < 450);
}

/// Conexiones distintas (puertos del cliente) que vio el servidor.
fn distinctConns(hs: []const Hit) usize {
    var n: usize = 0;
    for (hs, 0..) |h, i| {
        const seen_before = for (hs[0..i]) |prev| {
            if (prev.conn == h.conn) break true;
        } else false;
        if (!seen_before) n += 1;
    }
    return n;
}

fn turnConns(port: []const u8, keepalive_env: ?[]const u8) !usize {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], port, "6");
    defer fx.deinit();
    const app = try fx.app(port, keepalive_env);
    defer app.deinit();
    try submit(app, "seis pasos");
    try expectContains(try app.transcriptTextForTesting(alloc), "listo-latencia");
    const hs = try fx.hits();
    try testing.expectEqual(@as(usize, 7), hs.len);
    return distinctConns(hs);
}

test "los siete requests de un turno van por una sola conexión" {
    if (!supports_shell) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 1), try turnConns("20982", null));
}

test "THRIFTY_HTTP_KEEPALIVE=0 vuelve a una conexión por llamada" {
    if (!supports_shell) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 7), try turnConns("20983", "0"));
}
