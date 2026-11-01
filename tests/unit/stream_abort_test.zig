//! CONTRATO unit:stream-abort — cortar un POST a mitad del cuerpo no hace
//! panic (PLAN_PARIDAD_CACHE_DSH §5 B1).
//!
//! Con el head ya recibido, la cancelación de Io (Esc, steering o el plazo)
//! hace que la lectura del cuerpo falle con `error.ReadFailed` SIN error de
//! cuerpo HTTP: `bodyErr()` vale null. Antes `postOnce` lo desenvolvía con
//! `.?` y la TUI moría con «attempt to use null value». Aquí, contra un
//! servidor falso que manda el head y un pedazo y se queda colgado:
//! - en streaming (body_sink), Esc tras el primer pedazo → error.Aborted;
//! - en streaming, el plazo vencido a mitad del cuerpo → error.HttpTimeout;
//! - sin streaming, Esc a mitad de un cuerpo con Content-Length →
//!   error.Aborted;
//! - y en los tres casos la llamada vuelve en segundos.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const httpclient = miniswe.httpclient;
const testing = std.testing;

/// argv: puerto. /sse manda el head SSE y un evento; /length promete 1000
/// bytes y manda 10. Los dos se cuelgan 30 s.
const SERVER_SCRIPT =
    \\import http.server, sys, time
    \\port = int(sys.argv[1])
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        if self.path == "/sse":
    \\            self.send_response(200)
    \\            self.send_header("Content-Type", "text/event-stream")
    \\            self.send_header("Transfer-Encoding", "chunked")
    \\            self.end_headers()
    \\            data = b'data: {"choices":[{"index":0,"delta":{"reasoning_content":"PRIMERO"}}]}\n\n'
    \\            self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n"); self.wfile.flush()
    \\        else:
    \\            self.send_response(200)
    \\            self.send_header("Content-Type", "application/json")
    \\            self.send_header("Content-Length", "1000")
    \\            self.end_headers()
    \\            self.wfile.write(b'{"partial"'); self.wfile.flush()
    \\        time.sleep(30)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

const Server = struct {
    threaded: std.Io.Threaded,
    child: std.process.Child,
    base: []const u8,

    fn start(self: *Server, alloc: std.mem.Allocator, tmp: *testing.TmpDir, port: []const u8) !void {
        self.threaded = std.Io.Threaded.init(alloc, .{});
        const io = self.threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_stream_abort.py", .{dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        self.child = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, port },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        self.base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port});
        var tries: usize = 0;
        while (tries < 200) : (tries += 1) {
            if (httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{self.base}), .{})) |r| {
                if (r.status == 200) return;
            } else |_| {}
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        return error.ServerNotReady;
    }

    fn stop(self: *Server) void {
        self.child.kill(self.threaded.io());
        self.threaded.deinit();
    }
};

/// Sink que levanta el abort en cuanto llega el primer pedazo del cuerpo:
/// el Esc cae con el head ya leído y el cuerpo a medias.
const AbortOnFirstChunk = struct {
    flag: *std.atomic.Value(bool),
    chunks: usize = 0,

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *AbortOnFirstChunk = @ptrCast(@alignCast(ctx));
        if (bytes.len == 0) return;
        self.chunks += 1;
        self.flag.store(true, .release);
    }
};

const CountChunks = struct {
    chunks: usize = 0,

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *CountChunks = @ptrCast(@alignCast(ctx));
        if (bytes.len > 0) self.chunks += 1;
    }
};

test "streaming: Esc después del primer pedazo devuelve Aborted sin panic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv: Server = undefined;
    try srv.start(a, &tmp, "21701");
    defer srv.stop();

    var flag = std.atomic.Value(bool).init(false);
    var sink = AbortOnFirstChunk{ .flag = &flag };
    const io = srv.threaded.io();
    const started = nowMs(io);
    const result = httpclient.post(a, try std.fmt.allocPrint(a, "{s}/sse", .{srv.base}), "{}", .{
        .cancel = &flag,
        .body_sink = .{ .ctx = &sink, .write = AbortOnFirstChunk.write },
    });
    try testing.expectError(error.Aborted, result);
    try testing.expect(sink.chunks >= 1);
    try testing.expect(nowMs(io) - started < 5_000);
}

test "streaming: el plazo vencido a mitad del cuerpo devuelve HttpTimeout sin panic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv: Server = undefined;
    try srv.start(a, &tmp, "21702");
    defer srv.stop();

    var sink = CountChunks{};
    const io = srv.threaded.io();
    const started = nowMs(io);
    const result = httpclient.post(a, try std.fmt.allocPrint(a, "{s}/sse", .{srv.base}), "{}", .{
        .timeout_seconds = 1,
        .body_sink = .{ .ctx = &sink, .write = CountChunks.write },
    });
    try testing.expectError(error.HttpTimeout, result);
    try testing.expect(sink.chunks >= 1);
    try testing.expect(nowMs(io) - started < 6_000);
}

fn raiseAfter(flag: *std.atomic.Value(bool), ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
    flag.store(true, .release);
}

test "sin streaming: Esc a mitad de un cuerpo con Content-Length devuelve Aborted sin panic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var srv: Server = undefined;
    try srv.start(a, &tmp, "21703");
    defer srv.stop();

    var flag = std.atomic.Value(bool).init(false);
    const raiser = try std.Thread.spawn(.{}, raiseAfter, .{ &flag, 600 });
    defer raiser.join();
    const io = srv.threaded.io();
    const started = nowMs(io);
    const result = httpclient.post(a, try std.fmt.allocPrint(a, "{s}/length", .{srv.base}), "{}", .{ .cancel = &flag });
    try testing.expectError(error.Aborted, result);
    try testing.expect(nowMs(io) - started < 5_000);
}
