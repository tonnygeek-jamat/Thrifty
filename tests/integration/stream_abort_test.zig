//! CONTRATO integration:stream-abort — Esc y steering con la respuesta en
//! streaming a medias (PLAN_PARIDAD_CACHE_DSH §5 B1).
//!
//! ThriftyApp + modelo real por HTTP contra un servidor falso que manda el
//! head SSE y el primer pedazo del razonamiento y se cuelga 30 s. Con la
//! vista previa ya pintada:
//! - Esc cierra el turno en segundos con «■ Cancelled» (antes: panic
//!   «attempt to use null value» en httpclient), y la sesión sigue;
//! - un mensaje de steering corta el request y lo vuelve a pedir con el
//!   mensaje dentro.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// argv: puerto, log. Steering o turno normal → respuesta SSE completa;
/// "CUELGA" → head + un pedazo y 30 s de silencio.
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port, log = int(sys.argv[1]), sys.argv[2]
    \\def text_of(m):
    \\    c = m.get("content")
    \\    if isinstance(c, list):
    \\        return " ".join(p.get("text", "") for p in c if isinstance(p, dict))
    \\    return c or ""
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def chunk(self, data):
    \\        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n"); self.wfile.flush()
    \\    def delta(self, d, finish=None):
    \\        ev = {"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake",
    \\              "choices": [{"index": 0, "delta": d, "finish_reason": finish}]}
    \\        self.chunk(("data: " + json.dumps(ev) + "\n\n").encode())
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f: f.write(json.dumps(body) + "\n")
    \\        lt = text_of(body["messages"][-1])
    \\        try:
    \\            self.send_response(200)
    \\            self.send_header("Content-Type", "text/event-stream")
    \\            self.send_header("Transfer-Encoding", "chunked")
    \\            self.end_headers()
    \\            if "CUELGA" in lt and "user_steering" not in lt:
    \\                self.delta({"role": "assistant", "reasoning_content": "PRIMER-PEDAZO del razonamiento"})
    \\                time.sleep(30)
    \\                return
    \\            self.delta({"role": "assistant", "content": "FIN-CON-STEER" if "user_steering" in lt else "FIN-NORMAL"})
    \\            self.delta({}, "stop")
    \\            ev = {"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake", "choices": [],
    \\                  "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\            self.chunk(("data: " + json.dumps(ev) + "\n\n").encode())
    \\            self.chunk(b"data: [DONE]\n\n")
    \\            self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
    \\        except OSError:
    \\            pass
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const WireSink = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn write(ctx: *anyopaque, data: []const u8) void {
        const self: *WireSink = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(self.alloc, data) catch {};
    }
};

/// Teclea `bytes` cuando la vista previa del razonamiento ya se pintó: el
/// head SSE y el primer pedazo llegaron y el cuerpo sigue abierto.
const TypeAfterPreview = struct {
    app: *tui.app.ThriftyApp = undefined,
    sink: *WireSink,
    bytes: []const u8,
    sent: bool = false,

    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.sent) return false;
        if (std.mem.indexOf(u8, self.sink.bytes.items, "PRIMER-PEDAZO") == null) return false;
        self.sent = true;
        self.app.handleTurnInput(self.bytes);
        return false;
    }
};

fn nowMs() i64 {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    return @intCast(@divTrunc(std.Io.Clock.awake.now(t.io()).nanoseconds, std.time.ns_per_ms));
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

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    server: std.process.Child,
    dir: []const u8,
    log: []const u8,
    sink: WireSink,
    app: *tui.app.ThriftyApp,

    fn init(self: *Fixture, alloc: std.mem.Allocator, tmp: *testing.TmpDir, port: []const u8) !void {
        self.alloc = alloc;
        self.sink = .{ .alloc = alloc };
        self.threaded = std.Io.Threaded.init(alloc, .{});
        const io = self.threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        self.dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        self.log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{self.dir});
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_stream_abort.py", .{self.dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        self.server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port, self.log },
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
            } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        if (!ready) return error.ServerNotReady;

        var env = try helpers.makeEnv(alloc, &.{
            .{ "OPENAI_API_BASE", base },
            .{ "OPENAI_API_KEY", "fake-key" },
        });
        var base_cfg: std.json.ObjectMap = .empty;
        try base_cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
        const cfg: std.json.Value = .{ .object = base_cfg };
        const model = try miniswe.models.getModel(alloc, "openai/fake", &cfg, &env, .{});
        switch (model) {
            .litellm => |m| m.runtime = litellm.defaultRuntime(),
            .litellm_textbased => |m| m.inner.runtime = litellm.defaultRuntime(),
            else => {},
        }
        self.app = try tui.app.ThriftyApp.init(alloc, .{
            .model = model,
            .model_name = "openai/fake",
            .model_label = "openai/fake",
            .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = self.dir }) },
            .cwd = self.dir,
            .rows = 30,
            .cols = 100,
            .step_limit = 0,
            .show_thinking = true,
            .frame_sink = .{ .ctx = &self.sink, .write = WireSink.write },
        });
    }

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    fn bodies(self: *Fixture) ![]const u8 {
        return helpers.readFileAlloc(self.alloc, self.log) catch "";
    }
};

test "Esc con el stream a medias cierra el turno sin panic y la sesión sigue" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx: Fixture = undefined;
    try fx.init(alloc, &tmp, "21711");
    defer fx.deinit();

    var hook = TypeAfterPreview{ .app = fx.app, .sink = &fx.sink, .bytes = "\x1b" };
    fx.app.opts.cancel_hook = TypeAfterPreview.poll;
    fx.app.opts.cancel_ctx = &hook;
    const start = nowMs();
    try submit(fx.app, "CUELGA a mitad");
    try testing.expect(hook.sent);
    try testing.expect(nowMs() - start < 8_000);
    try expectContains(try fx.app.transcriptTextForTesting(alloc), "■ Cancelled");

    fx.app.opts.cancel_hook = null;
    try submit(fx.app, "hola de nuevo");
    try expectContains(try fx.app.transcriptTextForTesting(alloc), "FIN-NORMAL");
}

test "steering con el stream a medias corta y vuelve a pedir con el mensaje" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fx: Fixture = undefined;
    try fx.init(alloc, &tmp, "21712");
    defer fx.deinit();

    // Enter encola; el segundo, con el composer vacío, es «enviar ya» (#59).
    var hook = TypeAfterPreview{ .app = fx.app, .sink = &fx.sink, .bytes = "mejor en rust\r\r" };
    fx.app.opts.cancel_hook = TypeAfterPreview.poll;
    fx.app.opts.cancel_ctx = &hook;
    const start = nowMs();
    try submit(fx.app, "CUELGA a mitad");
    try testing.expect(hook.sent);
    try testing.expect(nowMs() - start < 8_000);
    const t = try fx.app.transcriptTextForTesting(alloc);
    try expectContains(t, "FIN-CON-STEER");
    try testing.expect(std.mem.indexOf(u8, t, "■ Cancelled") == null);
    const sent = try fx.bodies();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, sent, "\n"));
    try expectContains(sent, "<user_steering>");
}
