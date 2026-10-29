//! CONTRATO unit:turn-abort — Esc corta el trabajo EN VUELO, no al terminar.
//!
//! Antes, cancelar esperaba a que el request HTTP o el comando acabaran por
//! su cuenta (un xhigh de 40 s o un `sleep 600` seguían corriendo). Ahora la
//! bandera de abort del InterruptBuffer viaja hasta el transporte y el
//! proceso: el request se cancela (Io.Select + cancel) y el grupo del comando
//! se mata. Los tres niveles se prueban por separado.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const httpclient = miniswe.httpclient;
const procrun = miniswe.procrun;
const exceptions = miniswe.exceptions;
const litellm = miniswe.models.litellm;
const testing = std.testing;

/// Servidor que acepta el POST y tarda 30 s en contestar.
const SLOW_SERVER =
    \\import http.server, sys, time
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        n = int(self.headers.get("Content-Length", 0)); self.rfile.read(n)
    \\        time.sleep(30)
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"{}")
    \\    def log_message(self, *a):
    \\        pass
    \\httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    \\with open(sys.argv[1], "w") as f:
    \\    f.write(str(httpd.server_port))
    \\httpd.serve_forever()
;

fn sleepMs(ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

fn nowMs() i64 {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    const ts = std.Io.Clock.awake.now(t.io());
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

fn raiseAfter(flag: *std.atomic.Value(bool), ms: i64) void {
    sleepMs(ms);
    flag.store(true, .release);
}

test "httpclient: la bandera de abort corta un POST en vuelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/slow.py", .{tmp.sub_path[0..]});
    const port_rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/slow.port", .{tmp.sub_path[0..]});
    try helpers.writeFile(a, rel, SLOW_SERVER);
    var th = std.Io.Threaded.init(a, .{});
    var child = try std.process.spawn(th.io(), .{
        .argv = &[_][]const u8{ "python3", rel, port_rel },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(th.io());
    var port_text: []const u8 = "";
    var port_tries: usize = 0;
    while (port_tries < 200) : (port_tries += 1) {
        if (helpers.readFileAlloc(a, port_rel)) |text| {
            if (std.mem.trim(u8, text, " \n\r\t").len > 0) {
                port_text = text;
                break;
            }
        } else |_| sleepMs(25);
    }
    const port = std.fmt.parseInt(
        u16,
        std.mem.trim(u8, port_text, " \n\r\t"),
        10,
    ) catch return error.ServerPortNotReady;
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port});
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        const health = try std.fmt.allocPrint(a, "{s}/", .{base});
        if (httpclient.get(a, health, .{})) |r| {
            ready = r.status == 200;
        } else |_| sleepMs(50);
    }
    try testing.expect(ready);

    var flag = std.atomic.Value(bool).init(false);
    const t = try std.Thread.spawn(.{}, raiseAfter, .{ &flag, 300 });
    defer t.join();
    const start = nowMs();
    const post_url = try std.fmt.allocPrint(a, "{s}/v1", .{base});
    const res = httpclient.post(a, post_url, "{}", .{ .cancel = &flag });
    const elapsed = nowMs() - start;
    try testing.expectError(error.Aborted, res);
    // El server tarda 30 s: volver en < 5 s prueba que se cortó en vuelo.
    try testing.expect(elapsed < 5_000);
}

test "procrun: la bandera de abort mata el grupo del comando" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var flag = std.atomic.Value(bool).init(false);
    const t = try std.Thread.spawn(.{}, raiseAfter, .{ &flag, 300 });
    defer t.join();
    const envp = [_:null]?[*:0]const u8{};
    const start = nowMs();
    const res = try procrun.runSessionAbortable(
        a,
        &[_][]const u8{ "/bin/sh", "-c", "echo antes; sleep 30; echo despues" },
        "",
        envp[0..],
        60,
        true,
        &flag,
    );
    const elapsed = nowMs() - start;
    try testing.expect(res.aborted);
    try testing.expect(!res.timed_out);
    try testing.expect(elapsed < 5_000);
    // La salida parcial se conserva (el modelo ve lo que alcanzó a correr).
    try testing.expect(std.mem.indexOf(u8, res.output, "antes") != null);
    try testing.expect(std.mem.indexOf(u8, res.output, "despues") == null);
}

test "local env: abort devuelve observación de interrupción con salida parcial" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try miniswe.environments.local.LocalEnvironment.init(a, .{});
    var ib = exceptions.InterruptBuffer{};
    const t = try std.Thread.spawn(.{}, raiseAfter, .{ &ib.abort, 300 });
    defer t.join();
    var cmd: std.json.ObjectMap = .empty;
    try cmd.put(a, "command", .{ .string = "echo parcial; sleep 30" });
    const out = try env.execute(a, .{ .object = cmd }, "", null, &ib);
    const info = out.object.get("exception_info").?.string;
    try testing.expect(std.mem.indexOf(u8, info, "interrupted by the user") != null);
    try testing.expect(std.mem.indexOf(u8, out.object.get("output").?.string, "parcial") != null);
    try testing.expectEqual(@as(i64, -1), out.object.get("returncode").?.integer);
}

const FailingTransport = struct {
    calls: usize = 0,
    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        _ = alloc;
        const self: *FailingTransport = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        // Simula el corte del request en vuelo: la bandera llega al transporte.
        if (req.cancel) |c| @constCast(c).store(true, .release);
        return error.Aborted;
    }
};

var sleeps: usize = 0;
fn countSleep(ctx: ?*anyopaque, seconds: f64) void {
    _ = ctx;
    _ = seconds;
    sleeps += 1;
}

test "litellm: un request abortado NO se reintenta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ft = FailingTransport{};
    sleeps = 0;
    const m = try litellm.LitellmModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
    }, null, .{ .transport = .{ .ctx = &ft, .call = FailingTransport.call }, .sleep_fn = countSleep });
    var ib = exceptions.InterruptBuffer{};
    var user: std.json.ObjectMap = .empty;
    try user.put(a, "role", .{ .string = "user" });
    try user.put(a, "content", .{ .string = "hola" });
    const res = m.query(a, &.{.{ .object = user }}, &ib);
    try testing.expectError(error.Aborted, res);
    // Antes: error de conexión -> 10 reintentos con espera. Ahora: uno y fuera.
    try testing.expectEqual(@as(usize, 1), ft.calls);
    try testing.expectEqual(@as(usize, 0), sleeps);
}

test "procrun: el comando no hereda la terminal (stdin es /dev/null)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const envp = [_:null]?[*:0]const u8{};
    const start = nowMs();
    // `cat` sin argumentos lee stdin: con la terminal heredada esperaría
    // teclas (o el timeout); con /dev/null termina al instante.
    const res = try procrun.runSession(a, &[_][]const u8{ "/bin/sh", "-c", "cat; echo fin-stdin" }, "", envp[0..], 10, true);
    try testing.expect(nowMs() - start < 5_000);
    try testing.expect(!res.timed_out);
    try testing.expectEqual(@as(i32, 0), res.returncode);
    try testing.expect(std.mem.indexOf(u8, res.output, "fin-stdin") != null);
}
