//! CONTRATO integration:tui-model-filter — el modelo elegido tecleando en
//! /model es el que viaja en el request real.
//!
//! ThriftyApp + la fábrica de modelos del binario (configWithReasoningEffort
//! + getModel con transporte HTTP de verdad) contra un servidor falso que
//! responde por todas las rutas (z.ai, cliproxy, OpenAI). Se teclea el
//! filtro del modelo, enter abre el effort (también filtrable) y el request
//! siguiente lleva el modelo y el effort elegidos.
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
    \\        resp = {"id": "x", "object": "chat.completion", "created": 0, "model": body.get("model"),
    \\                "choices": [{"index": 0, "message": {"role": "assistant", "content": "OK-MODELO"}, "finish_reason": "stop"}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const FactoryCtx = struct {
    env: *helpers.EnvMap,
};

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

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

test "filtrar tecleando, elegir el modelo y su effort: el request lleva ambos" {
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_models.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "18813", log },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = "http://127.0.0.1:18813";
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, base ++ "/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    // Todas las rutas del catálogo van al servidor falso.
    const env = try alloc.create(helpers.EnvMap);
    env.* = try helpers.makeEnv(alloc, &.{
        .{ "ZAI_API_BASE", base },
        .{ "GLM_API_KEY", "fake-key" },
        .{ "CLIPROXY_API_BASE", base },
        .{ "KIMI_API_BASE", base },
        .{ "OPENAI_API_BASE", base },
        .{ "OPENAI_API_KEY", "fake-key" },
    });
    var ctx = FactoryCtx{ .env = env };
    const initial = try makeModel(&ctx, alloc, "openai/gpt-inicial", "auto");
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = initial,
        .model_name = "openai/gpt-inicial",
        .model_label = "openai/gpt-inicial",
        .model_factory = .{ .ctx = &ctx, .make = makeModel },
        .rows = 40,
        .cols = 110,
    });
    defer app.deinit();

    // /model → "glm 5.3 flashx" → enter: modelo elegido, se abre su effort.
    try submit(app, "/model");
    try submit(app, "glm 5.3 flashx");
    try testing.expectEqualStrings("", app.composerTextForTesting());
    // El effort también se filtra: "hi" deja sólo "high".
    try submit(app, "hi");
    try testing.expectEqualStrings("", app.composerTextForTesting());

    try submit(app, "hola");
    const raw = try helpers.readFileAlloc(alloc, log);
    const last = std.mem.trimEnd(u8, raw, "\n");
    if (last.len == 0) return error.NoRequest;
    const line = if (std.mem.lastIndexOfScalar(u8, last, '\n')) |at| last[at + 1 ..] else last;
    const body = try helpers.parseJson(alloc, line);
    try testing.expectEqualStrings("glm-5.3-flashx", helpers.str(body.object.get("model").?));
    try testing.expectEqualStrings("high", helpers.str(body.object.get("reasoning_effort").?));
    try expectContains(line, "hola");
}
