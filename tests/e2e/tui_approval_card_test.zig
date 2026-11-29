//! CONTRATO e2e:approval-card — la tarjeta de aprobación en el BINARIO real.
//!
//! `zig-out/bin/mini-tui` bajo PTY contra un servidor HTTP local que pide un
//! comando destructivo de varias líneas (`rm -rf` + un heredoc de Python).
//! Lo que se mira son los bytes que recibe el terminal:
//!
//! - la tarjeta llega enmarcada (`╭─ Approve command?`, riel `│`, `╰─`), con
//!   cada línea del comando en su fila y las opciones debajo;
//! - `n` rechaza (✖, nada corre) y `y` aprueba (✔, el comando corre).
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

const port = "18475";

/// Cada petición del usuario recibe el mismo comando: borra `victim` y corre
/// un heredoc de Python. Tras el resultado de la herramienta, el turno cierra.
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port = int(sys.argv[1])
    \\done = [0]
    \\COMMAND = "rm -rf victim && python3 - <<'EOF'\nimport os\nprint('heredoc-corrio')\nEOF"
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        if body["messages"][-1].get("role") == "tool":
    \\            done[0] += 1
    \\            msg = {"role": "assistant", "content": "listo-tarjeta-%d" % done[0]}
    \\            finish = "stop"
    \\        else:
    \\            msg = {"role": "assistant", "content": "Borro el directorio.",
    \\                   "tool_calls": [{"id": "c%d" % done[0], "type": "function", "function": {
    \\                       "name": "bash", "arguments": json.dumps({"command": COMMAND})}}]}
    \\            finish = "tool_calls"
    \\        resp = {"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                "choices": [{"index": 0, "message": msg, "finish_reason": finish}],
    \\                "usage": {"prompt_tokens": 10, "completion_tokens": 5}}
    \\        data = json.dumps(resp).encode()
    \\        self.send_response(200); self.send_header("Content-Type", "application/json")
    \\        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
    \\model:
    \\  cost_tracking: ignore_errors
;

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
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

/// Deja pasar `ms` leyendo lo que llegue. La app descarta como tecleo
/// adelantado lo que entra antes de que la tarjeta termine de pintarse (una
/// tecla anterior a la pregunta no puede aprobar un `rm -rf`): la respuesta
/// se manda cuando la tarjeta ya está quieta, como la mandaría una persona.
fn settle(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), ms: i64) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < ms) try pump(alloc, master, captured, 25);
}

/// `text` sin secuencias de escape: lo que quedaría escrito en las celdas.
fn plain(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = @max(miniswe.tui.display_width.ansiSequenceEnd(text, i), i + 1);
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.items;
}

fn expectShown(shown: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, shown, needle) != null) return;
    std.debug.print("\n--- la tarjeta no trae «{s}»; lo pintado (sin escapes):\n{s}\n", .{ needle, shown[shown.len -| 3000..] });
    return error.CardPieceMissing;
}

test "e2e: la aprobación llega como tarjeta enmarcada; n rechaza y y aprueba" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    const victim = try std.fmt.allocPrint(alloc, "{s}/victim", .{dir});
    try helpers.makeDir(alloc, victim);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/keep.txt", .{victim}), "no me borres\n");
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_tarjeta.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    const base = "http://127.0.0.1:" ++ port;

    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, port },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, base ++ "/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    const master = c.posix_openpt(o_rdwr);
    if (master < 0) return error.OpenPtFailed;
    defer closeFd(&threaded, master);
    if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.PtyFailed;
    const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
    const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    defer closeFd(&threaded, slave);
    var size: std.posix.winsize = .{ .row = 40, .col = 110, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master, tiocswinsz, &size);

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);

    const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--no-yolo", "--model", "openai/fake" },
        .environ_map = &env,
        .cwd = .{ .path = dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    defer helpers.killChildDraining(alloc, io, &child, master, null);

    var captured: std.ArrayList(u8) = .empty;
    try waitForAfter(alloc, io, master, &captured, 0, "Run /help for commands");
    try waitForAfter(alloc, io, master, &captured, 0, "ask · ");

    // ---- Rechazo: la tarjeta completa y nada corre ----
    var at = captured.items.len;
    send(master, "borra victim\r");
    try waitForAfter(alloc, io, master, &captured, at, "Approve command?");
    try waitForAfter(alloc, io, master, &captured, at, "[Enter/y] Yes");
    {
        const shown = try plain(alloc, captured.items[at..]);
        // El título va en el borde de arriba del marco.
        try expectShown(shown, "╭─ Approve command? ─");
        // Cada línea del comando en su fila, detrás del riel.
        try expectShown(shown, "│ rm -rf victim && python3 - <<'EOF'");
        try expectShown(shown, "│ import os");
        try expectShown(shown, "│ print('heredoc-corrio')");
        try expectShown(shown, "│ EOF");
        try expectShown(shown, "╰─");
        try expectShown(shown, "[Enter/y] Yes   [Esc/n] No");
        // El marco cierra antes de las opciones.
        const frame_end = std.mem.lastIndexOf(u8, shown, "╰─").?;
        try std.testing.expect(frame_end < std.mem.lastIndexOf(u8, shown, "[Enter/y] Yes").?);
        // El comando ya no va pegado al título, como en el aviso viejo.
        try std.testing.expect(std.mem.indexOf(u8, shown, "Approve command? rm -rf") == null);
    }
    try settle(alloc, io, master, &captured, 300);
    send(master, "n");
    try waitForAfter(alloc, io, master, &captured, at, "✖ Rejected by user");
    try waitForAfter(alloc, io, master, &captured, at, "listo-tarjeta-1");
    try std.testing.expect(helpers.fileExists(alloc, victim));
    // Rechazar no deja un aviso de plantilla rota debajo de la tarjeta: el
    // resultado del rechazo trae los mismos campos que el de un comando real
    // (antes faltaba `exception_info` y salía «observation_template falló»).
    try std.testing.expect(std.mem.indexOfPos(u8, captured.items, at, "observation_template") == null);

    // ---- Aprobación: el comando corre entero (rm y el heredoc) ----
    at = captured.items.len;
    send(master, "borra victim otra vez\r");
    try waitForAfter(alloc, io, master, &captured, at, "Approve command?");
    try waitForAfter(alloc, io, master, &captured, at, "[Enter/y] Yes");
    try settle(alloc, io, master, &captured, 300);
    send(master, "y");
    try waitForAfter(alloc, io, master, &captured, at, "✔ Approved");
    try waitForAfter(alloc, io, master, &captured, at, "listo-tarjeta-2");
    try std.testing.expect(!helpers.fileExists(alloc, victim));
    try std.testing.expect(std.mem.indexOfPos(u8, captured.items, at, "Rejected by user") == null);
}
