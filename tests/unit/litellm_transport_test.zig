//! CONTRATO unit:litellm-transport - el transporte por defecto del LitellmModel
//! es HTTP REAL (no el stub que falla): hace POST del body con las cabeceras
//! del request y devuelve status+body del servidor. Validado contra un
//! servidor local falso que inspecciona el pedido.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const litellm = miniswe.models.litellm;
const httpclient = miniswe.httpclient;

const PORT: u16 = 18773;

const SERVER_SCRIPT_TEMPLATE =
    \\import http.server, json
    \\
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def _send(self, code, body):
    \\        self.send_response(code)
    \\        self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(body)))
    \\        self.end_headers()
    \\        self.wfile.write(body)
    \\    def do_GET(self):
    \\        if self.path == "/healthz":
    \\            return self._send(200, b"ok")
    \\        return self._send(404, b"{}")
    \\    def do_POST(self):
    \\        n = int(self.headers.get("Content-Length", 0))
    \\        body = self.rfile.read(n).decode()
    \\        if self.path == "/inspect":
    \\            auth = self.headers.get("Authorization", "")
    \\            ctype = self.headers.get("Content-Type", "")
    \\            return self._send(200, json.dumps({
    \\                "authorization": auth,
    \\                "content_type": ctype,
    \\                "body": body,
    \\            }).encode())
    \\        if self.path == "/v1/chat/completions":
    \\            return self._send(200, json.dumps({
    \\                "id": "chatcmpl-1", "object": "chat.completion", "created": 0,
    \\                "model": "fake",
    \\                "choices": [{"index": 0, "message": {"role": "assistant", "content": "ok"}, "finish_reason": "stop"}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5},
    \\            }).encode())
    \\        return self._send(404, b"{}")
    \\    def log_message(self, *a):
    \\        pass
    \\
    \\http.server.HTTPServer(("127.0.0.1", PORT), H).serve_forever()
;

fn replacePort(alloc: std.mem.Allocator, script: []const u8, port: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < script.len) {
        if (std.mem.startsWith(u8, script[i..], "PORT")) {
            const num = try std.fmt.allocPrint(alloc, "{d}", .{port});
            try out.appendSlice(alloc, num);
            i += 4;
        } else {
            try out.append(alloc, script[i]);
            i += 1;
        }
    }
    return out.items;
}

fn sleepMs(ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

const FakeServer = struct {
    child: std.process.Child,
    threaded: *std.Io.Threaded,
    base: []const u8,

    fn start(alloc: std.mem.Allocator, tmp_rel: []const u8) !*FakeServer {
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_transport.py", .{tmp_rel});
        try helpers.writeFile(alloc, script, try replacePort(alloc, SERVER_SCRIPT_TEMPLATE, PORT));
        const self = try alloc.create(FakeServer);
        const th = try alloc.create(std.Io.Threaded);
        th.* = std.Io.Threaded.init(alloc, .{});
        const argv = [_][]const u8{ "python3", script };
        self.threaded = th;
        self.child = try std.process.spawn(th.io(), .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        self.base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{PORT});
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            const url = try std.fmt.allocPrint(alloc, "{s}/healthz", .{self.base});
            if (httpclient.get(alloc, url, .{})) |r| {
                if (r.status == 200) return self;
            } else |_| {}
            sleepMs(50);
        }
        return error.ServerNotReady;
    }

    fn stop(self: *FakeServer) void {
        // kill() es idempotente y recoge al hijo (id queda null)
        self.child.kill(self.threaded.io());
    }
};

test "defaultTransport: POST real con url, headers y body; devuelve status+body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const srv = try FakeServer.start(a, rel);
    defer srv.stop();

    const transport = litellm.defaultTransport();
    const url = try std.fmt.allocPrint(a, "{s}/inspect", .{srv.base});
    const req = litellm.Request{
        .url = url,
        .headers = &.{
            .{ .name = "Authorization", .value = "Bearer sk-local" },
        },
        .body = "{\"ping\":1}",
    };
    const resp = try transport.call(transport.ctx, a, req);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    const parsed = try helpers.parseJson(a, resp.body);
    try std.testing.expectEqualStrings("Bearer sk-local", helpers.str(parsed.object.get("authorization").?));
    try std.testing.expectEqualStrings("application/json", helpers.str(parsed.object.get("content_type").?));
    try std.testing.expectEqualStrings("{\"ping\":1}", helpers.str(parsed.object.get("body").?));
}

test "defaultTransport contra endpoint chat/completions: body JSON parseable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const srv = try FakeServer.start(a, rel);
    defer srv.stop();

    const transport = litellm.defaultTransport();
    const url = try std.fmt.allocPrint(a, "{s}/v1/chat/completions", .{srv.base});
    const resp = try transport.call(transport.ctx, a, .{ .url = url, .body = "{}" });
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    const parsed = try helpers.parseJson(a, resp.body);
    try std.testing.expectEqualStrings("chat.completion", helpers.str(parsed.object.get("object").?));
}
