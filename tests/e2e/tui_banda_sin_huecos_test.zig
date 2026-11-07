//! CONTRATO e2e:tui-banda-sin-huecos — el BINARIO no deja filas en blanco en
//! la conversación cuando la banda asentada encoge.
//!
//! `zig-out/bin/mini-tui` en un PTY de 30x100 contra un servidor SSE falso
//! que piensa en trozos (la vista previa del razonamiento crece a 4 filas)
//! y pide un `printf` por paso. Todo lo que el binario escribe se reproduce
//! en `test_vt`, un VT con scrollback, y se lee como lo vería el usuario:
//! - un turno de seis pasos (la banda se asienta al fondo), el menú slash
//!   abierto y cerrado, y un prompt de cuatro líneas (Alt+Enter) con tres
//!   pasos más;
//! - en la conversación (scrollback + pantalla sobre el footer) nunca hay
//!   dos filas en blanco seguidas: cada bloque de herramienta, la tarjeta
//!   del prompt y la respuesta van separados por UNA fila;
//! - cada paso aparece una sola vez y en orden, y nada de la banda (footer,
//!   «Thinking», vista previa) queda en el scrollback;
//! - el footer termina en la última fila;
//! - el primer frame del segundo turno no pinta el razonamiento del primero.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const vt_mod = @import("test_vt");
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

const PORT = "21594";
const ROWS: u16 = 30;
const COLS: u16 = 100;

/// argv: puerto, log de requests, plan ("6,3": herramientas por turno).
/// Cada request piensa ~400 caracteres en trozos de 60 con pausas; cada
/// palabra lleva la marca RZ-<turno>-<paso> (toda fila de la vista previa la
/// muestra). Luego pide `printf 'paso-%s\n' <turno>-<paso>` o, cumplido el
/// plan del turno, contesta FIN-<turno>.
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port, log, plan = int(sys.argv[1]), sys.argv[2], [int(x) for x in sys.argv[3].split(",")]
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def chunk(self, data):
    \\        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n"); self.wfile.flush()
    \\    def ev(self, obj):
    \\        self.chunk(("data: " + json.dumps(obj) + "\n\n").encode())
    \\    def delta(self, d, finish=None):
    \\        self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake",
    \\                 "choices": [{"index": 0, "delta": d, "finish_reason": finish}]})
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        msgs = body["messages"]
    \\        users = [i for i, m in enumerate(msgs) if m.get("role") == "user"]
    \\        turn = len(users)
    \\        done = sum(1 for m in msgs[users[-1]:] if m.get("role") == "tool")
    \\        k = done + 1
    \\        with open(log, "a") as f:
    \\            f.write(json.dumps({"turn": turn, "k": k, "stream": bool(body.get("stream"))}) + "\n")
    \\        self.send_response(200)
    \\        self.send_header("Content-Type", "text/event-stream")
    \\        self.send_header("Transfer-Encoding", "chunked")
    \\        self.end_headers()
    \\        self.chunk(b": keep-alive\n\n")
    \\        text = " ".join("RZ-%d-%d:razono-%02d" % (turn, k, i) for i in range(1, 25))
    \\        for i in range(0, len(text), 60):
    \\            self.delta({"reasoning_content": text[i:i + 60]}); time.sleep(0.08)
    \\        time.sleep(0.2)
    \\        if done < plan[min(turn, len(plan)) - 1]:
    \\            args = json.dumps({"command": "printf 'paso-%%s\\n' %d-%d" % (turn, k)})
    \\            self.delta({"tool_calls": [{"index": 0, "id": "call_%d_%d" % (turn, k), "type": "function",
    \\                                        "function": {"name": "bash", "arguments": ""}}]})
    \\            for i in range(0, len(args), 9):
    \\                self.delta({"tool_calls": [{"index": 0, "function": {"arguments": args[i:i + 9]}}]})
    \\            self.delta({}, "tool_calls")
    \\        else:
    \\            self.delta({"content": "FIN-%d listo." % turn})
    \\            self.delta({}, "stop")
    \\        self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake", "choices": [],
    \\                 "usage": {"prompt_tokens": 11, "completion_tokens": 7}})
    \\        self.chunk(b"data: [DONE]\n\n")
    \\        self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
    \\  show_thinking: true
    \\model:
    \\  cost_tracking: ignore_errors
    \\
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

/// Lee del PTY durante `ms` milisegundos (deja que la banda se asiente).
fn pumpFor(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), ms: i64) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < ms) try pump(alloc, master, captured, 20);
}

/// Espera `marker` en lo capturado DESPUÉS de `from`.
fn waitForAfter(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), from: usize, marker: []const u8) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < 60_000) {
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

/// Espera a que el turno termine EN PANTALLA: el footer está y la fila de
/// actividad («esc to interrupt») ya se fue. Sin plazos fijos: bajo carga el
/// último frame del turno puede tardar.
fn waitIdle(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8)) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < 30_000) {
        try pumpFor(alloc, io, master, captured, 150);
        var vt = try vt_mod.Vt.init(alloc, ROWS, COLS, true);
        defer vt.deinit();
        try vt.feed(captured.items);
        if ((try vt.lastSeparatorRow(alloc)) != null and (try vt.findRow(alloc, "esc to interrupt")) == null) return;
    }
    const tail = captured.items[captured.items.len -| 4000..];
    std.debug.print("\n--- el turno no terminó en pantalla; final del pintado:\n{s}\n", .{tail});
    return error.TurnDidNotEnd;
}

fn trimTrailingBlanks(lines: []const []const u8) []const []const u8 {
    var n = lines.len;
    while (n > 0 and lines[n - 1].len == 0) n -= 1;
    return lines[0..n];
}

fn rowsWith(lines: []const []const u8, needle: []const u8) usize {
    var n: usize = 0;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) n += 1;
    }
    return n;
}

fn firstRowWith(lines: []const []const u8, needle: []const u8) ?usize {
    for (lines, 0..) |line, i| {
        if (std.mem.indexOf(u8, line, needle) != null) return i;
    }
    return null;
}

/// Tras `at` viene exactamente UNA fila en blanco y luego contenido.
fn expectOneBlankAfter(lines: []const []const u8, at: usize, what: []const u8) !void {
    const ok = at + 2 < lines.len and lines[at + 1].len == 0 and lines[at + 2].len > 0;
    if (!ok) {
        std.debug.print("\n--- tras «{s}» (fila {d}) no hay exactamente una fila en blanco:\n", .{ what, at });
        vt_mod.dump(lines, at -| 3, at + 8);
        return error.SpacingNotOneRow;
    }
}

test "e2e: con la banda asentada, pasos, menú slash y un prompt multilínea no dejan huecos" {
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
    try helpers.makeDir(alloc, dir);
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_banda.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    const log = try std.fmt.allocPrint(alloc, "{s}/requests.log", .{dir});
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, PORT, log, "6,3" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer server.kill(io);
    const base = "http://127.0.0.1:" ++ PORT;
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
    var ws: std.posix.winsize = .{ .row = ROWS, .col = COLS, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(master, tiocswinsz, &ws);

    var env = try helpers.processEnv(alloc);
    try env.put("HOME", dir);
    try env.put("MSWEA_CONFIG_DIR", dir);
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
    try env.put("MSWEA_SILENT_STARTUP", "1");
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_SEARCH_TOOL", "bash");
    try env.put("MSWEA_GREPY_ENGINES", "classic");
    try env.put("MSWEA_AIDER", "0");
    try env.put("DO_NOT_TRACK", "1");
    try env.put("OPENAI_API_KEY", "fake-key");
    try env.put("OPENAI_API_BASE", base);
    _ = env.swapRemove("TMUX");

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
    try waitForAfter(alloc, io, master, &captured, 0, "Run /help for commands");

    // Turno 1: seis pasos con vista previa; la banda termina asentada.
    var at = captured.items.len;
    send(master, "haz los pasos\r");
    try waitForAfter(alloc, io, master, &captured, at, "FIN-1");
    try waitIdle(alloc, io, master, &captured);

    // El menú slash abre (la banda crece) y se cierra con backspace.
    at = captured.items.len;
    send(master, "/");
    try waitForAfter(alloc, io, master, &captured, at, "/help");
    send(master, "\x7f");
    try pumpFor(alloc, io, master, &captured, 400);

    // Turno 2: cuatro líneas con Alt+Enter y tres pasos más.
    send(master, "linea-uno\x1b\rlinea-dos\x1b\rlinea-tres\x1b\rlinea-cuatro");
    try waitForAfter(alloc, io, master, &captured, at, "linea-cuatro");
    try pumpFor(alloc, io, master, &captured, 300);
    const second_at = captured.items.len;
    send(master, "\r");
    try waitForAfter(alloc, io, master, &captured, second_at, "FIN-2");
    try waitIdle(alloc, io, master, &captured);
    try pumpFor(alloc, io, master, &captured, 300);

    // Lo que el usuario ve, con la banda todavía pintada.
    var vt = try vt_mod.Vt.init(alloc, ROWS, COLS, true);
    try vt.feed(captured.items);
    const sep = (try vt.lastSeparatorRow(alloc)) orelse return error.NoFooter;
    const all = try vt.history(alloc, sep - 1);
    const start = firstRowWith(all, "hrifty") orelse return error.NoWelcome;
    const region = trimTrailingBlanks(all[start..]);

    if (vt_mod.blankRun(region, 2)) |gap| {
        std.debug.print("\n--- dos filas en blanco seguidas en la conversación (fila {d}):\n", .{gap});
        vt_mod.dump(region, gap -| 6, gap + 8);
        return error.GapInTranscript;
    }
    const markers = [_][]const u8{
        "paso-1-1", "paso-1-2",  "paso-1-3",  "paso-1-4",   "paso-1-5",     "paso-1-6", "FIN-1",
        "linea-uno", "linea-dos", "linea-tres", "linea-cuatro", "paso-2-1", "paso-2-2", "paso-2-3",
        "FIN-2",
    };
    var last: usize = 0;
    for (markers) |m| {
        const n = rowsWith(region, m);
        if (n != 1) {
            std.debug.print("\n--- «{s}» aparece {d} veces en la conversación\n", .{ m, n });
            vt_mod.dump(region, 0, region.len);
            return error.MarkerCount;
        }
        const row = firstRowWith(region, m).?;
        try std.testing.expect(row >= last);
        last = row;
    }
    // Cada bloque de herramienta y la tarjeta del prompt: UNA fila de aire.
    for (markers) |m| {
        if (!std.mem.startsWith(u8, m, "paso-")) continue;
        try expectOneBlankAfter(region, firstRowWith(region, m).?, m);
    }
    try expectOneBlankAfter(region, firstRowWith(region, "linea-cuatro").?, "linea-cuatro");
    // Nada de la banda en el scrollback.
    for (vt.scrollback.items) |line| {
        if (std.mem.startsWith(u8, line, "────") or
            std.mem.indexOf(u8, line, "esc to interrupt") != null or
            std.mem.indexOf(u8, line, "Thinking") != null or
            std.mem.startsWith(u8, line, "  │")) return error.BandInScrollback;
    }
    // La banda asentada termina en la última fila.
    try std.testing.expectEqual(ROWS - 3, sep);
    try std.testing.expect((try vt.rowText(alloc, ROWS)).len > 0);
    // El primer frame del turno 2 no pinta el razonamiento del turno 1.
    const after = captured.items[second_at..];
    try std.testing.expect(std.mem.indexOf(u8, after, "RZ-1-") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "RZ-2-1") != null);

    // "/q" + enter: el binario sale limpio.
    send(master, "/q");
    try waitForAfter(alloc, io, master, &captured, captured.items.len -| 1, "/quit");
    send(master, "\r");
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
    if (!exited) return error.DidNotExit;
    try std.testing.expectEqual(@as(c_int, 0), status);
}
