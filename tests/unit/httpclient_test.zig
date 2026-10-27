//! CONTRATO unit:httpclient - cliente HTTP(S) del clon (std.http.Client con
//! TLS). Se valida contra un servidor local falso (python3) en 127.0.0.1:
//! GET con body exacto, POST con eco del payload, cabeceras extra y codigos
//! de estado. Sin red externa.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const httpclient = miniswe.httpclient;

const PORT: u16 = 18771;

// El valor del literal multilinea YA viene sin los prefijos; solo queda
// sustituir el placeholder PORT por el numero de puerto.
const SERVER_SCRIPT_TEMPLATE =
    \\import http.server
    \\
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def _send(self, code, body=b"", ctype="text/plain"):
    \\        self.send_response(code)
    \\        self.send_header("Content-Type", ctype)
    \\        self.send_header("Content-Length", str(len(body)))
    \\        self.end_headers()
    \\        if self.command != "HEAD":
    \\            self.wfile.write(body)
    \\    def do_GET(self):
    \\        if self.path == "/healthz":
    \\            return self._send(200, b"ok")
    \\        if self.path == "/index.html":
    \\            return self._send(200, b"hello-clone")
    \\        if self.path == "/status/404":
    \\            return self._send(404, b"nope")
    \\        return self._send(404, b"{}")
    \\    def do_POST(self):
    \\        n = int(self.headers.get("Content-Length", 0))
    \\        body = self.rfile.read(n)
    \\        if self.path == "/echo":
    \\            return self._send(200, body, "application/json")
    \\        if self.path == "/headers":
    \\            auth = self.headers.get("Authorization", "")
    \\            ctype = self.headers.get("Content-Type", "")
    \\            return self._send(200, (auth + "|" + ctype + "|" + body.decode()).encode())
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
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_httpclient.py", .{tmp_rel});
        const body = try replacePort(alloc, SERVER_SCRIPT_TEMPLATE, PORT);
        try helpers.writeFile(alloc, script, body);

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

fn startServer(a: std.mem.Allocator, tmp: *std.testing.TmpDir) !*FakeServer {
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    return FakeServer.start(a, rel);
}

test "get: 200 con body exacto del archivo servido" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try startServer(a, &tmp);
    defer srv.stop();

    const url = try std.fmt.allocPrint(a, "{s}/index.html", .{srv.base});
    const r = try httpclient.get(a, url, .{});
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expectEqualStrings("hello-clone", r.body);
}

test "get: estado 404 se propaga tal cual" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try startServer(a, &tmp);
    defer srv.stop();

    const url = try std.fmt.allocPrint(a, "{s}/status/404", .{srv.base});
    const r = try httpclient.get(a, url, .{});
    try std.testing.expectEqual(@as(u16, 404), r.status);
}

test "post: el payload llega integro y el body de respuesta se devuelve" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try startServer(a, &tmp);
    defer srv.stop();

    const url = try std.fmt.allocPrint(a, "{s}/echo", .{srv.base});
    const payload = "{\"model\":\"x\",\"messages\":[{\"role\":\"user\",\"content\":\"hola\"}]}";
    const r = try httpclient.post(a, url, payload, .{});
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expectEqualStrings(payload, r.body);
}

test "post: headers extra y Content-Type por defecto llegan al servidor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const srv = try startServer(a, &tmp);
    defer srv.stop();

    const url = try std.fmt.allocPrint(a, "{s}/headers", .{srv.base});
    const r = try httpclient.post(a, url, "abc", .{
        .headers = &.{.{ .name = "Authorization", .value = "Bearer tok-123" }},
    });
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "Bearer tok-123") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "application/json") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.body, "abc") != null);
}

test "conexion rechazada: un puerto muerto devuelve error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = "http://127.0.0.1:18799/healthz";
    if (httpclient.get(a, url, .{})) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
}
