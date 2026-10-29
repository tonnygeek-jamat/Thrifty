//! CONTRATO integration:query-arena-release — HTTP y bash reales sin arenas
//! retenidas al cierre del turno.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const litellm = miniswe.models.litellm;
const testing = std.testing;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port = int(sys.argv[1])
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length","2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body=json.loads(self.rfile.read(int(self.headers.get("Content-Length",0))))
    \\        last=body["messages"][-1]
    \\        text=last.get("content") if isinstance(last.get("content"),str) else ""
    \\        if "TOOL" in text:
    \\            args=json.dumps({"command":"echo arena-viva"})
    \\            msg={"role":"assistant","content":None,"tool_calls":[{"id":"c1","type":"function",
    \\              "function":{"name":"bash","arguments":args}}]}
    \\            finish="tool_calls"
    \\        else:
    \\            msg, finish = {"role":"assistant","content":"FIN-ARENA"}, "stop"
    \\        resp={"id":"x","object":"chat.completion","created":0,"model":"fake",
    \\          "choices":[{"index":0,"message":msg,"finish_reason":finish}],
    \\          "usage":{"prompt_tokens":10,"completion_tokens":5}}
    \\        data=json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type","application/json")
    \\        self.send_header("Content-Length",str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1",port),H).serve_forever()
;

fn submit(app: *tui.app.ThriftyApp, text: []const u8) !void {
    for (text) |byte| try app.ingestByte(byte);
    try app.ingestByte('\r');
}

test "las arenas de HTTP y comando se devuelven tras el turno" {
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "20874" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, "http://127.0.0.1:20874/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    const env = try alloc.create(helpers.EnvMap);
    env.* = try helpers.makeEnv(alloc, &.{
        .{ "OPENAI_API_BASE", "http://127.0.0.1:20874/v1" },
        .{ "OPENAI_API_KEY", "fake-key" },
    });
    const model = try litellm.LitellmModel.init(alloc, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
    }, env, litellm.defaultRuntime());
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .model = model.interface(),
        .cwd = dir,
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir, .timeout = 20 }) },
        .rows = 30,
        .cols = 100,
    });
    defer app.deinit();
    try submit(app, "TOOL");
    try submit(app, "otra");
    try testing.expectEqual(@as(usize, 4), app.queryArenaCount());
    try testing.expectEqual(@as(usize, 0), app.liveQueryArenaCount());
    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "FIN-ARENA") != null);
}
