//! CONTRATO integration:tui-teclas-kitty — las teclas remapeadas editan y
//! envían el prompt que viaja al modelo HTTP real.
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
    \\        resp = {"id":"x","object":"chat.completion","created":0,"model":"fake",
    \\                "choices":[{"index":0,"message":{"role":"assistant","content":"OK-KITTY"},"finish_reason":"stop"}],
    \\                "usage":{"prompt_tokens":10,"completion_tokens":5}}
    \\        data=json.dumps(resp).encode(); self.send_response(200)
    \\        self.send_header("Content-Type","application/json"); self.send_header("Content-Length",str(len(data)))
    \\        self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

fn feed(app: *tui.app.ThriftyApp, bytes: []const u8) !void {
    for (bytes) |byte| try app.ingestByte(byte);
}

test "Ctrl+A kitty y Ctrl+Enter kitty editan y envían el request" {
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_kitty.py", .{dir});
    const log = try std.fmt.allocPrint(alloc, "{s}/bodies.jsonl", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "20160", log },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = "http://127.0.0.1:20160";
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, base ++ "/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    var env = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", base },
        .{ "OPENAI_API_KEY", "fake-key" },
    });
    var cfg: std.json.ObjectMap = .empty;
    try cfg.put(alloc, "cost_tracking", .{ .string = "ignore_errors" });
    const config: std.json.Value = .{ .object = cfg };
    const model = try miniswe.models.getModel(alloc, "openai/fake", &config, &env, .{});
    switch (model) {
        .litellm => |m| m.runtime = litellm.defaultRuntime(),
        .litellm_textbased => |m| m.inner.runtime = litellm.defaultRuntime(),
        else => {},
    }
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model,
        .model_name = "openai/fake",
        .model_label = "openai/fake",
        .cwd = dir,
        .rows = 30,
        .cols = 100,
        .step_limit = 0,
    });
    defer app.deinit();

    try feed(app, "pregunta\x1b[97;5uX\x1b[13;5u");
    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "OK-KITTY") != null);

    const bodies = try helpers.readFileAlloc(alloc, log);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bodies, "\n"), '\n');
    var count: usize = 0;
    var last_user: []const u8 = "";
    while (lines.next()) |line| {
        count += 1;
        const value = try std.json.parseFromSliceLeaky(std.json.Value, alloc, line, .{});
        const messages = value.object.get("messages").?.array.items;
        const last = messages[messages.len - 1];
        last_user = last.object.get("content").?.string;
    }
    try testing.expectEqual(@as(usize, 1), count);
    try testing.expectEqualStrings("Xpregunta", last_user);
}
