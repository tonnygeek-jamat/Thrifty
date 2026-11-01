//! CONTRATO e2e:answer-render — el BINARIO pinta la respuesta del modelo
//! limpia y con color.
//!
//! `zig-out/bin/mini-tui` en un PTY contra un servidor falso que contesta
//! con markdown típico (encabezados, tabla ancha, lista, cita y bloque de
//! código), con el tema elegido por `TX_THEME`:
//! - la tabla sale en caja (╭ ╰) y el código en su marco con la etiqueta;
//!   no queda markdown crudo (`|---|`, `<br>`);
//! - lo que se escribe en la terminal trae los colores del tema de Thrifty
//!   (encabezado, código en línea, caja), y con `TX_THEME=light` los de la
//!   paleta clara;
//! - un fence sangrado 4 espacios dentro de una lista sale como código con
//!   su lenguaje (sin los ``` a la vista) y el código que sigue llega tal
//!   cual a la terminal (`<br>` y `>>` intactos, ningún byte 0x1f).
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

/// argv: puerto, archivo con la respuesta. Cada POST la recibe (SSE si el
/// request pide stream).
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port, answer_path = int(sys.argv[1]), sys.argv[2]
    \\answer = open(answer_path, encoding="utf-8").read()
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        msg = {"role": "assistant", "content": answer}
    \\        usage = {"prompt_tokens": 10, "completion_tokens": 5}
    \\        if body.get("stream"):
    \\            events = [{"choices": [{"index": 0, "delta": msg, "finish_reason": None}]},
    \\                      {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}], "usage": usage}]
    \\            data = b"".join(b"data: " + json.dumps(e).encode() + b"\n\n" for e in events) + b"data: [DONE]\n\n"
    \\            ctype = "text/event-stream"
    \\        else:
    \\            data = json.dumps({"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": "stop"}], "usage": usage}).encode()
    \\            ctype = "application/json"
    \\        self.send_response(200); self.send_header("Content-Type", ctype)
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers()
    \\        self.wfile.write(data); self.wfile.flush()
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const ANSWER =
    \\## Resumen del análisis
    \\
    \\El pool vive en `httpclient.zig`.
    \\
    \\| Archivo | Función | Qué hace | Riesgo |
    \\|---|---|---|---|
    \\| src/miniswe/httpclient.zig | pooledPost | Reusa la conexión ociosa del pool si sigue viva.<br>No reenvía un cuerpo completo. | medio |
    \\| src/miniswe/tui/app.zig | runQueryThread | Corre el query del modelo en su propio hilo | bajo |
    \\
    \\- **Spawn**: crea el proceso
    \\
    \\> nota al margen
    \\
    \\```zig
    \\const pool = try acquirePool();
    \\```
    \\
    \\FIN-RENDER
;

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

fn sleepMs(ms: i64) void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

fn pump(alloc: std.mem.Allocator, master: std.posix.fd_t, captured: *std.ArrayList(u8), wait_ms: i32) !void {
    var fds = [_]std.posix.pollfd{.{ .fd = master, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = std.posix.poll(&fds, wait_ms) catch return;
    if (n == 0) return;
    var buf: [65536]u8 = undefined;
    const got = std.posix.read(master, &buf) catch 0;
    if (got > 0) try captured.appendSlice(alloc, buf[0..got]);
}

/// Espera `marker` en lo capturado DESPUÉS de `from`.
fn waitForAfter(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), from: usize, marker: []const u8) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < 30_000) {
        if (std.mem.indexOfPos(u8, captured.items, @min(from, captured.items.len), marker) != null) return;
        if (std.mem.indexOf(u8, captured.items, "panic:") != null) break;
        try pump(alloc, master, captured, 50);
    }
    const tail = captured.items[captured.items.len -| 4000..];
    std.debug.print("\n--- nunca apareció «{s}»; final del pintado:\n{s}\n", .{ marker, tail });
    return error.MarkerNotShown;
}

fn send(master: std.posix.fd_t, bytes: []const u8) void {
    _ = c.write(master, bytes.ptr, bytes.len);
}

const Pty = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,

    fn open(cols: u16) !Pty {
        const master = c.posix_openpt(o_rdwr);
        if (master < 0) return error.OpenPtFailed;
        if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.PtyFailed;
        const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        var size: std.posix.winsize = .{ .row = 40, .col = cols, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(master, tiocswinsz, &size);
        return .{ .master = master, .slave = slave };
    }
};

/// "/q" + enter y espera la salida limpia del binario.
fn quit(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), child: *std.process.Child, exited: *bool) !void {
    send(master, "/q");
    try waitForAfter(alloc, io, master, captured, 0, "/quit");
    send(master, "\r");
    const pid = child.id.?;
    const started = nowMs(io);
    var status: c_int = 0;
    while (nowMs(io) - started < 15_000) {
        try pump(alloc, master, captured, 20);
        if (std.c.waitpid(pid, &status, 1) == pid) {
            exited.* = true;
            break;
        }
    }
    if (!exited.*) {
        const tail = captured.items[captured.items.len -| 4000..];
        std.debug.print("\n--- /q no cerró el binario; final del pintado:\n{s}\n", .{tail});
        return error.DidNotExit;
    }
    try std.testing.expectEqual(@as(c_int, 0), status);
}

const config =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
    \\  show_thinking: true
    \\model:
    \\  cost_tracking: ignore_errors
    \\
;

/// Un turno en el binario con `TX_THEME=theme` a `cols` columnas; devuelve
/// todo lo que el binario escribió en la terminal.
fn runAnswer(alloc: std.mem.Allocator, io: std.Io, threaded: *std.Io.Threaded, sub_path: []const u8, port: []const u8, theme: []const u8, cols: u16) ![]const u8 {
    return runAnswerWith(alloc, io, threaded, sub_path, port, theme, cols, ANSWER, "FIN-RENDER");
}

/// Como `runAnswer`, pero el modelo contesta `answer` y el turno termina
/// cuando la terminal muestra `marker`.
fn runAnswerWith(alloc: std.mem.Allocator, io: std.Io, threaded: *std.Io.Threaded, sub_path: []const u8, port: []const u8, theme: []const u8, cols: u16, answer_md: []const u8, marker: []const u8) ![]const u8 {
    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, sub_path });
    try helpers.makeDir(alloc, dir);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), config);
    const answer_path = try std.fmt.allocPrint(alloc, "{s}/answer.md", .{dir});
    try helpers.writeFile(alloc, answer_path, answer_md);
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_answer.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{s}", .{port});

    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port, answer_path },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{base}), .{})) |r| {
            ready = r.status == 200;
        } else |_| sleepMs(50);
    }
    if (!ready) return error.ServerNotReady;

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);
    try env.put("TX_THEME", theme);

    const pty = try Pty.open(cols);
    defer closeFd(threaded, pty.master);
    defer closeFd(threaded, pty.slave);
    const slave_file = std.Io.File{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    var child = try std.process.spawn(io, .{
        .argv = &.{ try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo}), "--model", "openai/fake" },
        .environ_map = &env,
        .cwd = .{ .path = dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    var exited = false;
    var captured: std.ArrayList(u8) = .empty;
    defer if (!exited) helpers.killChildDraining(alloc, io, &child, pty.master, null);
    try waitForAfter(alloc, io, pty.master, &captured, 0, "Run /help for commands");

    const at = captured.items.len;
    send(pty.master, "resume\r");
    try waitForAfter(alloc, io, pty.master, &captured, at, marker);
    const answer = try alloc.dupe(u8, captured.items[at..]);
    try quit(alloc, io, pty.master, &captured, &child, &exited);
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "panic:") == null);
    return answer;
}

test "e2e: la tabla sale en caja, el código en su marco y con los colores del tema oscuro" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wire = try runAnswer(alloc, io, &threaded, tmp.sub_path[0..], "20977", "dark", 100);
    try std.testing.expect(std.mem.indexOf(u8, wire, "╭") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "╰") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "╭─ ") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "|---|") == null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "<br>") == null);
    // Colores del tema de Thrifty en lo que llega a la terminal.
    try std.testing.expect(std.mem.indexOf(u8, wire, "\x1b[38;5;141m") != null); // H2
    try std.testing.expect(std.mem.indexOf(u8, wire, "\x1b[38;5;216m") != null); // código en línea
    try std.testing.expect(std.mem.indexOf(u8, wire, "\x1b[38;5;240m╭") != null); // caja
}

test "e2e: con TX_THEME=light la respuesta usa la paleta clara" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wire = try runAnswer(alloc, io, &threaded, tmp.sub_path[0..], "20978", "light", 70);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\x1b[38;5;250m╭") != null); // caja clara
    try std.testing.expect(std.mem.indexOf(u8, wire, "\x1b[38;5;130m") != null); // código en línea claro
    try std.testing.expect(std.mem.indexOf(u8, wire, "\x1b[38;5;240m╭") == null);
}

const LIST_FENCE_ANSWER =
    \\1. Instala las dependencias:
    \\    ```bash
    \\    npm install
    \\    ```
    \\2. Revisa la salida:
    \\
    \\```text
    \\a | b<br>c
    \\>> append
    \\```
    \\
    \\FIN-LISTA
;

test "e2e: un fence sangrado dentro de una lista sale como código bash y el código siguiente llega intacto" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const wire = try runAnswerWith(alloc, io, &threaded, tmp.sub_path[0..], "20979", "dark", 80, LIST_FENCE_ANSWER, "FIN-LISTA");
    try std.testing.expect(std.mem.indexOf(u8, wire, "\x1b[38;5;179mbash") != null); // etiqueta del marco
    try std.testing.expect(std.mem.indexOf(u8, wire, "```") == null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "npm") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "a | b<br>c") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, ">> append") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, wire, 0x1f) == null);
}
