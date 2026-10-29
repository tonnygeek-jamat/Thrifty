//! CONTRATO integration:proxy-http — el transporte HTTP real sigue derecho en
//! loopback aunque haya HTTP_PROXY, y el fallo contra un host externo nombra
//! la variable de proxy que no se está usando.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const litellm = miniswe.models.litellm;
const testing = std.testing;

const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port = int(sys.argv[1])
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        msg = {"role": "assistant", "content": "listo", "tool_calls": [
    \\            {"id": "c1", "type": "function", "function": {"name": "bash", "arguments": json.dumps({"command": "true"})}}
    \\        ]}
    \\        data = json.dumps({"id":"x","object":"chat.completion","created":0,"model":"fake",
    \\            "choices":[{"index":0,"message":msg,"finish_reason":"tool_calls"}],
    \\            "usage":{"prompt_tokens":1,"completion_tokens":1}}).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

fn noopSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
}

fn userMessages(a: std.mem.Allocator) ![]const std.json.Value {
    var msg: std.json.ObjectMap = .empty;
    try msg.put(a, "role", .{ .string = "user" });
    try msg.put(a, "content", .{ .string = "hola" });
    const out = try a.alloc(std.json.Value, 1);
    out[0] = .{ .object = msg };
    return out;
}

fn modelFor(a: std.mem.Allocator, base: []const u8, proxy: []const u8) !miniswe.models.Model {
    var env = try helpers.makeEnv(a, &.{
        .{ "OPENAI_API_BASE", base },
        .{ "OPENAI_API_KEY", "fake-key" },
        .{ "HTTP_PROXY", proxy },
        .{ "THRIFTY_HTTP_TIMEOUT", "2" },
    });
    var cfg: std.json.ObjectMap = .empty;
    try cfg.put(a, "cost_tracking", .{ .string = "ignore_errors" });
    try cfg.put(a, "search_tool", .{ .string = "bash" });
    const model = try miniswe.models.getModel(a, "openai/fake", &.{ .object = cfg }, &env, .{});
    switch (model) {
        .litellm => |m| {
            m.runtime.sleep_fn = noopSleep;
            m.timeout_s = 2;
        },
        else => {},
    }
    return model;
}

test "loopback ignora HTTP_PROXY y un host con proxy explica la limitación" {
    if (!supports_shell) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const repo = try std.process.currentPathAlloc(io, a);
    const dir = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const script = try std.fmt.allocPrint(a, "{s}/srv_proxy.py", .{dir});
    try helpers.writeFile(a, script, SERVER_SCRIPT);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "18828" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = "http://127.0.0.1:18828";
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(a, base, .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    var ib = miniswe.exceptions.InterruptBuffer{};
    const local = try modelFor(a, base, "http://127.0.0.1:65535");
    const response = switch (local) {
        .litellm => |m| try m.query(a, try userMessages(a), &ib),
        else => return error.TestUnexpectedResult,
    };
    try testing.expect(response == .object);

    const external = try modelFor(a, "http://thrifty-proxy-test.invalid/v1", "http://127.0.0.1:65535");
    const failing = switch (external) {
        .litellm => |m| m.query(a, try userMessages(a), &ib),
        else => error.TestUnexpectedResult,
    };
    if (failing) |_| return error.TestExpectedError else |e| try testing.expect(e == error.ApiConnectionError);
    const text = switch (external) {
        .litellm => |m| m.lastProviderErrorText(),
        else => return error.TestUnexpectedResult,
    };
    try testing.expect(std.mem.indexOf(u8, text, "HTTP_PROXY") != null);
    try testing.expect(std.mem.indexOf(u8, text, "request went direct") != null);
}
