//! CONTRATO e2e:tui-retoques — los tres retoques en el BINARIO.
//!
//! `zig-out/bin/mini-tui` en una PTY de 40x110 contra un servidor falso:
//! - arranca con el header del robot (y "Run /help for commands");
//! - un turno con un paso de bash: mientras el modelo piensa después de la
//!   herramienta, "• Thinking" se pinta con una fila en blanco encima;
//! - "/q" + enter (lo que antes contestaba que /quit no estaba cableado)
//!   cierra el binario con status 0 y el aviso de la sesión guardada.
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

// La salida del comando ("salida-tool") no aparece en su texto
// ("sal''ida-tool"): así el marcador solo puede venir del resultado.
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port = int(sys.argv[1])
    \\turn = [0]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        self.rfile.read(int(self.headers.get("Content-Length", 0)))
    \\        turn[0] += 1
    \\        if turn[0] == 1:
    \\            msg = {"role": "assistant", "content": "Reviso el directorio.",
    \\                   "tool_calls": [{"id": "c1", "type": "function", "function": {
    \\                       "name": "bash", "arguments": json.dumps({"command": "echo sal''ida-tool"})}}]}
    \\            finish = "tool_calls"
    \\        else:
    \\            time.sleep(1.0)
    \\            msg = {"role": "assistant", "content": "listo-final"}
    \\            finish = "stop"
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

fn waitFor(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), marker: []const u8) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < 30_000) {
        if (std.mem.indexOf(u8, captured.items, marker) != null) return;
        if (std.mem.indexOf(u8, captured.items, "panic:") != null) break;
        try pump(alloc, master, captured, 50);
    }
    const tail = captured.items[captured.items.len -| 4000..];
    std.debug.print("\n--- nunca apareció «{s}»; final del pintado:\n{s}\n", .{ marker, tail });
    return error.MarkerNotShown;
}

const ThinkingRow = struct { row: usize, gap: bool };

/// La primera fila "Thinking" que la banda pinta después de `from`, y si la
/// fila de encima salió vacía justo antes (CUP + EL sin texto).
fn thinkingRowAfter(wire: []const u8, from: usize) ?ThinkingRow {
    const at = std.mem.indexOfPos(u8, wire, from, "Thinking") orelse return null;
    const head_end = std.mem.lastIndexOf(u8, wire[0..at], ";1H\x1b[2K") orelse return null;
    const esc = std.mem.lastIndexOf(u8, wire[0..head_end], "\x1b[") orelse return null;
    const row = std.fmt.parseInt(usize, wire[esc + 2 .. head_end], 10) catch return null;
    var buf: [32]u8 = undefined;
    const gap_head = std.fmt.bufPrint(&buf, "\x1b[{d};1H\x1b[2K", .{row - 1}) catch return null;
    return .{ .row = row, .gap = std.mem.endsWith(u8, wire[0..esc], gap_head) };
}

test "e2e: robot en el header, aire sobre Thinking y /q cierra el binario" {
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_retoques.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, "18824" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = "http://127.0.0.1:18824";
    var ready = false;
    var tries: usize = 0;
    while (tries < 200 and !ready) : (tries += 1) {
        if (miniswe.httpclient.get(alloc, base ++ "/ok", .{})) |r| {
            ready = r.status == 200;
        } else |_| std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
    if (!ready) return error.ServerNotReady;

    const master = c.posix_openpt(o_rdwr);
    try std.testing.expect(master >= 0);
    defer closeFd(&threaded, master);
    try std.testing.expectEqual(@as(c_int, 0), c.grantpt(master));
    try std.testing.expectEqual(@as(c_int, 0), c.unlockpt(master));
    const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
    const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    defer closeFd(&threaded, slave);
    var ws: std.posix.winsize = .{ .row = 40, .col = 110, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master, tiocswinsz, &ws);

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);

    const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin, "--model", "openai/fake" },
        .environ_map = &env,
        .cwd = .{ .path = dir },
        .stdin = .{ .file = slave_file },
        .stdout = .{ .file = slave_file },
        .stderr = .{ .file = slave_file },
    });
    var exited = false;
    defer if (!exited) helpers.killChildDraining(alloc, io, &child, master, null);

    var captured: std.ArrayList(u8) = .empty;
    // Header: el robot, y la línea de ayuda que esperan los demás e2e.
    try waitFor(alloc, io, master, &captured, "Run /help for commands");
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "▗▄████▄▖") != null);
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "▝▀█▄▄█▀▘") != null);

    // Turno con herramienta; la respuesta final tarda 1 s: el label se
    // pinta debajo de la salida del comando.
    const before_turn = captured.items.len;
    _ = c.write(master, "revisa\r", 7);
    try waitFor(alloc, io, master, &captured, "listo-final");
    const out_at = std.mem.indexOf(u8, captured.items, "salida-tool") orelse return error.NoToolOutput;
    const row = thinkingRowAfter(captured.items, out_at) orelse return error.NoThinkingAfterTool;
    if (!row.gap) {
        std.debug.print("\n--- Thinking (fila {d}) sin fila de aire encima\n", .{row.row});
        return error.ThinkingWithoutGap;
    }

    // "/q" + enter: el menú completa /quit y el binario sale.
    _ = c.write(master, "/q", 2);
    try waitFor(alloc, io, master, &captured, "/quit");
    _ = c.write(master, "\r", 1);
    const pid = child.id.?;
    const started = nowMs(io);
    var status: c_int = 0;
    while (nowMs(io) - started < 15_000) {
        try pump(alloc, master, &captured, 20);
        if (std.c.waitpid(pid, &status, 1) == pid) {
            exited = true;
            break;
        }
    }
    if (!exited) {
        const tail = captured.items[captured.items.len -| 4000..];
        std.debug.print("\n--- /q no cerró el binario; final del pintado:\n{s}\n", .{tail});
        return error.DidNotExit;
    }
    try std.testing.expectEqual(@as(c_int, 0), status);
    var spins: usize = 0;
    while (spins < 10) : (spins += 1) try pump(alloc, master, &captured, 20);
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "todavía no está cableado") == null);
    try std.testing.expect(std.mem.indexOf(u8, captured.items, "guardada · para seguir") != null);

    // Indicadores de ventana/pestaña en el binario real: OSC 9;4;3 y círculo
    // animado en OSC 2 durante el turno, limpieza al terminar y al salir.
    const turn_and_exit = captured.items[before_turn..];
    try std.testing.expect(std.mem.indexOf(u8, turn_and_exit, "\x1b]9;4;3\x07") != null);
    try std.testing.expect(std.mem.indexOf(u8, turn_and_exit, "\x1b]7501;state=working") != null);
    var circle_hits: usize = 0;
    for ([_][]const u8{ "\x1b]2;◐ revisa\x07", "\x1b]2;◓ revisa\x07", "\x1b]2;◑ revisa\x07", "\x1b]2;◒ revisa\x07" }) |needle| {
        if (std.mem.indexOf(u8, turn_and_exit, needle) != null) circle_hits += 1;
    }
    try std.testing.expect(circle_hits >= 2);
    try std.testing.expect(std.mem.indexOf(u8, turn_and_exit, "\x1b]9;4;0\x07") != null);
    try std.testing.expect(std.mem.indexOf(u8, turn_and_exit, "\x1b]2;revisa\x07") != null);
    try std.testing.expect(std.mem.indexOf(u8, turn_and_exit, "\x1b]2;\x07") != null);
}
