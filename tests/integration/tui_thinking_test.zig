//! CONTRATO integration:tui-thinking — razonamiento en vivo con piezas reales.
//!
//! ThriftyApp + modelo real por HTTP + bash local, contra un servidor falso
//! que responde en SSE (chunked, con pausas) cuando el request lo pide:
//! - el request lleva `stream: true` + `stream_options.include_usage`;
//! - mientras el modelo "piensa", los frames muestran la cola del
//!   razonamiento ANTES de que llegue la respuesta;
//! - la tool call llega en fragmentos, se arma y corre de verdad;
//! - el razonamiento no queda en el documento;
//! - con la vista previa apagada el request no pide streaming;
//! - si el proveedor rechaza `stream_options` (400), el turno sigue sin
//!   streaming y el siguiente ya no lo pide.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// argv: puerto, log de requests, modo ("ok" | "reject_stream_options").
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port, log, mode = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    \\REASONING = ["PASO-UNO: leo el ", "archivo de config.\n\n", "PASO-DOS: el **path** ", "viene vacío"]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def plain(self, status, obj):
    \\        data = json.dumps(obj).encode()
    \\        self.send_response(status); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\    def chunk(self, data):
    \\        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n"); self.wfile.flush()
    \\    def ev(self, obj):
    \\        self.chunk(("data: " + json.dumps(obj) + "\n\n").encode())
    \\    def delta(self, d, finish=None):
    \\        self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake",
    \\                 "choices": [{"index": 0, "delta": d, "finish_reason": finish}]})
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        with open(log, "a") as f:
    \\            f.write(json.dumps({"stream": body.get("stream"), "stream_options": body.get("stream_options")}) + "\n")
    \\        after_tool = body["messages"][-1].get("role") == "tool"
    \\        if mode == "reject_stream_options" and "stream_options" in body:
    \\            return self.plain(400, {"error": {"message": "Unrecognized request argument supplied: stream_options"}})
    \\        if not body.get("stream"):
    \\            if after_tool:
    \\                msg = {"role": "assistant", "content": "listo-plano", "reasoning_content": "PASO-PLANO"}
    \\                return self.plain(200, {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                    "choices": [{"index": 0, "message": msg, "finish_reason": "stop"}],
    \\                    "usage": {"prompt_tokens": 10, "completion_tokens": 5}})
    \\            msg = {"role": "assistant", "content": "Escribo el archivo.", "reasoning_content": "PASO-PLANO",
    \\                   "tool_calls": [{"id": "c1", "type": "function", "function": {
    \\                       "name": "bash", "arguments": json.dumps({"command": "echo hola-plano > out.txt"})}}]}
    \\            return self.plain(200, {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": "tool_calls"}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}})
    \\        self.send_response(200)
    \\        self.send_header("Content-Type", "text/event-stream")
    \\        self.send_header("Transfer-Encoding", "chunked")
    \\        self.end_headers()
    \\        if after_tool:
    \\            self.delta({"role": "assistant", "reasoning_content": "PASO-FINAL"})
    \\            self.delta({"content": "listo-"})
    \\            self.delta({"content": "thinking"})
    \\            self.delta({}, "stop")
    \\        else:
    \\            self.chunk(b": keep-alive\n\n")
    \\            for piece in REASONING:
    \\                self.delta({"reasoning_content": piece}); time.sleep(0.3)
    \\            time.sleep(1.0)
    \\            self.delta({"content": "Escribo el archivo."})
    \\            self.delta({"tool_calls": [{"index": 0, "id": "call_s", "type": "function",
    \\                                        "function": {"name": "bash", "arguments": ""}}]})
    \\            args = json.dumps({"command": "echo hola-stream > out.txt"})
    \\            for k in range(0, len(args), 7):
    \\                self.delta({"tool_calls": [{"index": 0, "function": {"arguments": args[k:k + 7]}}]})
    \\            self.delta({}, "tool_calls")
    \\        self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake", "choices": [],
    \\                 "usage": {"prompt_tokens": 11, "completion_tokens": 7}})
    \\        self.chunk(b"data: [DONE]\n\n")
    \\        self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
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

const WireSink = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn write(ctx: *anyopaque, data: []const u8) void {
        const self: *WireSink = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(self.alloc, data) catch {};
    }
};

const Fixture = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    dir: []const u8,
    log: []const u8,
    server: std.process.Child,
    sink: WireSink,

    fn init(alloc: std.mem.Allocator, sub_path: []const u8, port: []const u8, mode: []const u8) !*Fixture {
        const self = try alloc.create(Fixture);
        self.alloc = alloc;
        self.sink = .{ .alloc = alloc };
        self.threaded = std.Io.Threaded.init(alloc, .{});
        const io = self.threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        self.dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, sub_path });
        try helpers.makeDir(alloc, self.dir);
        self.log = try std.fmt.allocPrint(alloc, "{s}/requests.log", .{self.dir});
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_thinking.py", .{self.dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        self.server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port, self.log, mode },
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
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.server.kill(self.threaded.io());
        self.threaded.deinit();
    }

    fn app(self: *Fixture, port: []const u8, show_thinking: bool) !*tui.app.ThriftyApp {
        const alloc = self.alloc;
        var env = try helpers.makeEnv(alloc, &.{
            .{ "OPENAI_API_BASE", try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port}) },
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
        return tui.app.ThriftyApp.init(alloc, .{
            .model = model,
            .model_name = "openai/fake",
            .model_label = "openai/fake",
            .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = self.dir }) },
            .cwd = self.dir,
            .rows = 30,
            .cols = 100,
            .step_limit = 0,
            .show_thinking = show_thinking,
            .cancel_hook = neverCancel,
            .frame_sink = .{ .ctx = &self.sink, .write = WireSink.write },
        });
    }

    /// Una línea JSON por request: {"stream": ..., "stream_options": ...}.
    fn requests(self: *Fixture) ![]std.json.Value {
        const raw = try helpers.readFileAlloc(self.alloc, self.log);
        var out: std.ArrayList(std.json.Value) = .empty;
        var it = std.mem.tokenizeScalar(u8, raw, '\n');
        while (it.next()) |line| try out.append(self.alloc, try helpers.parseJson(self.alloc, line));
        return out.items;
    }

    fn outFile(self: *Fixture) ![]const u8 {
        return helpers.readFileAlloc(self.alloc, try std.fmt.allocPrint(self.alloc, "{s}/out.txt", .{self.dir}));
    }
};

fn streamed(req: std.json.Value) bool {
    const s = req.object.get("stream") orelse return false;
    return s == .bool and s.bool;
}

test "en vivo: la cola del razonamiento se ve antes de la respuesta" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], "20965", "ok");
    defer fx.deinit();

    const app = try fx.app("20965", true);
    defer app.deinit();
    try submit(app, "escribe out.txt");

    const transcript = try app.transcriptTextForTesting(alloc);
    try expectContains(transcript, "listo-thinking");
    // La tool call llegó en 6 fragmentos y corrió de verdad.
    try testing.expectEqualStrings("hola-stream\n", try fx.outFile());

    const reqs = try fx.requests();
    try testing.expectEqual(@as(usize, 2), reqs.len);
    for (reqs) |r| {
        try testing.expect(streamed(r));
        try testing.expect(r.object.get("stream_options").?.object.get("include_usage").?.bool);
    }

    // En los frames: la vista previa (limpia de markdown) antes de la
    // respuesta final; en el documento, nada del razonamiento.
    const wire = fx.sink.bytes.items;
    const seen = std.mem.indexOf(u8, wire, "PASO-DOS: el path viene vacío") orelse {
        try expectContains(wire, "PASO-DOS: el path viene vacío");
        unreachable;
    };
    const gutter = std.mem.lastIndexOf(u8, wire[0..seen], "│") orelse return error.NoGutter;
    try testing.expect(seen - gutter < 40);
    const answer = std.mem.indexOf(u8, wire, "listo-thinking") orelse return error.NoAnswer;
    try testing.expect(seen < answer);
    try testing.expect(std.mem.indexOf(u8, transcript, "PASO-UNO") == null);
    try testing.expect(std.mem.indexOf(u8, transcript, "PASO-DOS") == null);
}

test "con la vista previa apagada el request no pide streaming" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], "20966", "ok");
    defer fx.deinit();

    const app = try fx.app("20966", false);
    defer app.deinit();
    try submit(app, "escribe out.txt");

    try expectContains(try app.transcriptTextForTesting(alloc), "listo-plano");
    try testing.expectEqualStrings("hola-plano\n", try fx.outFile());
    for (try fx.requests()) |r| {
        try testing.expect(!streamed(r));
        try testing.expect(r.object.get("stream_options").? == .null);
    }
    try testing.expect(std.mem.indexOf(u8, fx.sink.bytes.items, "PASO-PLANO") == null);

    // /thinking on a mitad de sesión: el turno siguiente ya va en streaming.
    try submit(app, "/thinking on");
    try submit(app, "otra vez");
    try expectContains(try app.transcriptTextForTesting(alloc), "listo-thinking");
    const reqs = try fx.requests();
    try testing.expect(streamed(reqs[reqs.len - 1]));
}

test "si el proveedor rechaza stream_options el turno sigue sin streaming" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx = try Fixture.init(alloc, tmp.sub_path[0..], "20967", "reject_stream_options");
    defer fx.deinit();

    const app = try fx.app("20967", true);
    defer app.deinit();
    try submit(app, "escribe out.txt");

    const transcript = try app.transcriptTextForTesting(alloc);
    try expectContains(transcript, "listo-plano");
    try testing.expectEqualStrings("hola-plano\n", try fx.outFile());
    try testing.expect(std.mem.indexOf(u8, transcript, "HTTP 400") == null);
    // 1.º con streaming (400), 2.º el mismo sin él; el de después de la
    // herramienta ya no lo intenta.
    const reqs = try fx.requests();
    try testing.expectEqual(@as(usize, 3), reqs.len);
    try testing.expect(streamed(reqs[0]));
    try testing.expect(!streamed(reqs[1]));
    try testing.expect(!streamed(reqs[2]));
}
