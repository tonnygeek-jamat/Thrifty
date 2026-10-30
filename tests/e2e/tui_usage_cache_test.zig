//! CONTRATO e2e:usage-cache — el split de cache sale del BINARIO real
//! (CONTRATO_CACHE_TOKENS.md).
//!
//! `zig-out/bin/mini-tui` bajo PTY 24×80 contra un servidor HTTP local que
//! responde un `chat/completions` con `prompt_tokens_details`. Es la única
//! capa que prueba el camino completo: config del arnés → LitellmModel →
//! transporte HTTP real → msg.extra → ThriftyApp → footer fx → bytes del
//! frame en el terminal.
//!
//! Antes del fix el frame decía `cached 0 0%` en toda sesión, incluso con el
//! proveedor reportando cache.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");

const supports_pty = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const c = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
    extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
};

const o_rdwr: c_int = 0x2;

const tiocswinsz: c_int = switch (builtin.target.os.tag) {
    .macos => @bitCast(@as(u32, 0x80087467)),
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => 0,
};

/// Servidor mínimo: `GET /healthz` para el arranque y `POST /chat/completions`
/// devolviendo SIEMPRE el payload del archivo.
const SERVER_SCRIPT =
    \\import http.server, sys
    \\
    \\port = int(sys.argv[1])
    \\payload = sys.argv[2]
    \\
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def _send(self, code, body, ctype="application/json"):
    \\        self.send_response(code)
    \\        self.send_header("Content-Type", ctype)
    \\        self.send_header("Content-Length", str(len(body)))
    \\        self.end_headers()
    \\        if self.command != "HEAD":
    \\            self.wfile.write(body)
    \\    def do_GET(self):
    \\        self._send(200, b"ok", "text/plain")
    \\    def do_POST(self):
    \\        n = int(self.headers.get("Content-Length", 0))
    \\        self.rfile.read(n)
    \\        with open(payload, "rb") as f:
    \\            self._send(200, f.read())
    \\    def log_message(self, *a):
    \\        pass
    \\
    \\http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
;

/// Config del arnés para el binario: un paso por turno (una sola llamada
/// facturada) y costo tolerante para un modelo que no está en el registro.
const MINI_CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 1
    \\model:
    \\  cost_tracking: ignore_errors
    \\  context_window: 1000000
    \\  model_kwargs:
    \\    drop_params: true
;

const PAYLOAD_WITH_CACHE =
    \\{"id":"chatcmpl-1","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"corro el comando",
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash",
    \\     "arguments":"{\"command\":\"true\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":16384,"completion_tokens":800,
    \\   "prompt_tokens_details":{"cached_tokens":12288}}}
;

const PAYLOAD_WITHOUT_CACHE =
    \\{"id":"chatcmpl-2","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"corro el comando",
    \\   "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash",
    \\     "arguments":"{\"command\":\"true\"}"}}]},
    \\   "finish_reason":"tool_calls"}],
    \\ "usage":{"prompt_tokens":37100,"completion_tokens":1700}}
;

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

const Scenario = struct {
    payload: []const u8,
    needle: []const u8,
    port: u16,
    /// Columnas del PTY. El badge contrae la ventana antes que las bandas
    /// (render.zig "drops the window size before it drops a band"), así que
    /// ver el denominador real exige una fila donde quepa entero.
    cols: u16 = 80,
};

/// Corre el binario real hasta que el frame contiene `needle` (o vence el
/// plazo). Devuelve los bytes crudos que el terminal recibió.
fn runScenario(alloc: std.mem.Allocator, s: Scenario) ![]const u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    const script_path = try std.fmt.allocPrint(alloc, "{s}/srv_usage_cache.py", .{dir});
    const payload_path = try std.fmt.allocPrint(alloc, "{s}/payload.json", .{dir});
    const config_path = try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir});
    try helpers.writeFile(alloc, script_path, SERVER_SCRIPT);
    try helpers.writeFile(alloc, payload_path, s.payload);
    try helpers.writeFile(alloc, config_path, MINI_CONFIG);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // --- servidor falso del proveedor ---
    const port_str = try std.fmt.allocPrint(alloc, "{d}", .{s.port});
    const srv_argv = [_][]const u8{ "python3", script_path, port_str, payload_path };
    var server = try std.process.spawn(io, .{
        .argv = &srv_argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{s.port});

    var ready = false;
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        const url = try std.fmt.allocPrint(alloc, "{s}/healthz", .{base});
        if (miniswe.httpclient.get(alloc, url, .{})) |r| {
            if (r.status == 200) {
                ready = true;
                break;
            }
        } else |_| {}
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    // --- PTY 24x80 ---
    const master_fd = c.posix_openpt(o_rdwr);
    try std.testing.expect(master_fd >= 0);
    defer closeFd(&threaded, master_fd);
    try std.testing.expectEqual(@as(c_int, 0), c.grantpt(master_fd));
    try std.testing.expectEqual(@as(c_int, 0), c.unlockpt(master_fd));
    const slave_name = c.ptsname(master_fd) orelse return error.PtsnameFailed;
    const slave_fd = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    defer closeFd(&threaded, slave_fd);
    var ws: std.posix.winsize = .{ .row = 24, .col = s.cols, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master_fd, tiocswinsz, &ws);

    // --- binario real ---
    var env = try helpers.processEnv(alloc);
    try env.put("MSWEA_CONFIG_DIR", dir); // mini.yaml con step_limit=1
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);

    const slave_file = std.Io.File{ .handle = slave_fd, .flags = .{ .nonblocking = false } };
    const argv = [_][]const u8{ "zig-out/bin/mini-tui", "--model", "openai/fake-cache" };
    var child = try std.process.spawn(io, .{
        .argv = &argv,
        .environ_map = &env,
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master_fd, null);

    // Un turno: "hola" + Enter crudo (el PTY lo bufferea hasta que la TUI
    // entra en raw mode; el probe CPR reinyecta lo que llegue antes).
    const keys = "hola\r";
    _ = c.write(master_fd, keys.ptr, keys.len);

    var captured: std.ArrayList(u8) = .empty;
    const deadline_ns = std.Io.Timestamp.now(io, .real).nanoseconds + 20_000_000_000;
    var found = false;
    while (std.Io.Timestamp.now(io, .real).nanoseconds < deadline_ns) {
        var fds = [_]std.posix.pollfd{.{ .fd = master_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, 100) catch break;
        if (n == 0) continue;
        var buf: [8192]u8 = undefined;
        const got = std.posix.read(master_fd, &buf) catch break;
        if (got == 0) break;
        try captured.appendSlice(alloc, buf[0..got]);
        if (std.mem.indexOf(u8, captured.items, s.needle) != null) {
            found = true;
            break;
        }
    }
    if (!found) {
        std.debug.print("\n[e2e] no apareció '{s}'. Frame capturado:\n{s}\n", .{ s.needle, captured.items });
        return error.BadgeMissing;
    }
    return captured.items;
}

test "el binario real publica la banda de cache que reporta el proveedor" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const frame = try runScenario(alloc, .{
        .payload = PAYLOAD_WITH_CACHE,
        // Se espera al badge COMPLETO: a 80 columnas el badge contrae
        // `ctx 1%` y el denominador desaparece, que es justo lo que este
        // contrato quiere ver.
        .needle = "16.4k/1M 1%",
        .port = 18793,
        .cols = 120,
    });
    try std.testing.expect(std.mem.indexOf(u8, frame, "cached 12.3k 75%") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "cached 0 0%") == null);
    // Ventana real del config (GLM-5.3 = 1M, no 200k inventado): la última
    // llamada usó 16.384 de 1.000.000 ⇒ 1%, en gramática compacta (`1M`).
    try std.testing.expect(std.mem.indexOf(u8, frame, "16.4k/1M 1%") != null);
}

test "el binario real publica la banda uncached entera cuando no hay cache (fx)" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const frame = try runScenario(alloc, .{
        .payload = PAYLOAD_WITHOUT_CACHE,
        .needle = "cached 0 0% · uncached 37.1k",
        .port = 18794,
    });
    try std.testing.expect(std.mem.indexOf(u8, frame, "cached 0 0% · uncached 37.1k") != null);
}
