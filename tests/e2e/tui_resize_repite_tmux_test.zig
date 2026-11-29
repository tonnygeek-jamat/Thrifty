//! CONTRATO e2e:tui-resize-repite-tmux — ronda 5 (R5): lo que queda de la
//! ronda 4 que el binario todavía no repinta EXACTO en un tmux de verdad
//! queda fijado como «repetir, nunca perder»: ninguna fila de la
//! conversación se pierde, las repetidas no pasan de un tope, nada de la
//! banda llega al historial y nunca quedan dos filas en blanco seguidas.
//!
//! - El visor de ctrl+o abierto durante un resize (cerrar y volver al
//!   tamaño de antes): el cursor está en la pantalla alterna y no se mide; el
//!   reconcile cuenta de más las filas bajo el caret (hasta 4 repetidas).
//! - Una tabla en la costura de un cambio de ancho (100 → 46 → 100): la
//!   tabla re-envuelta por tmux no tiene filas que se correspondan con la de
//!   ahora y se repinta desde su principio (hasta 14 repetidas).
//! - Un arrastre (8 tamaños cada 40 ms) mientras llega la respuesta final.
//! El diario pierde filas en los tres. Servidor tmux privado (`-f
//! /dev/null`), sin tmux se salta.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");

const supports_pty = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const PORT = "21753";
const ROWS: u16 = 30;
const COLS: u16 = 100;

/// Modelo falso (SSE). LARGA: tres pasos `printf` y una lista RESP-01..25.
/// TABLA: un párrafo, una tabla de 5 columnas (filas ZK-a..ZK-d) y párrafos
/// PAR-01..08. LENTA: 30 renglones LENTA-NN que llegan de a uno cada 0.1 s.
/// Si no, CORTA-<turno>.
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port = int(sys.argv[1])
    \\LONG = "Lista de verificación:\n\n" + "".join("- RESP-%02d punto de verificación del inventario\n" % i for i in range(1, 26))
    \\TABLE = ("TABLA-ini resumen del inventario revisado con el umbral y la urgencia por item.\n\n"
    \\         "| item | qty | min | urgencia | nota |\n|---|---|---|---|---|\n"
    \\         + "".join("| ZK-%s tornillo largo | %d | 5 | 3 | pedir esta semana sin falta para el lunes |\n" % (c, i) for i, c in enumerate("abcd"))
    \\         + "".join("\nPAR-%02d revisé el umbral de stock bajo y la urgencia faltante y todo cuadra con el reporte.\n" % i for i in range(1, 9)))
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
    \\        last = msgs[users[-1]].get("content")
    \\        text = last if isinstance(last, str) else json.dumps(last)
    \\        done = sum(1 for m in msgs[users[-1]:] if m.get("role") == "tool")
    \\        self.send_response(200)
    \\        self.send_header("Content-Type", "text/event-stream")
    \\        self.send_header("Transfer-Encoding", "chunked")
    \\        self.end_headers()
    \\        try:
    \\            if "LARGA" in text and done < 3:
    \\                args = json.dumps({"command": "printf 'salida-%%s\\n' %d-%d" % (turn, done + 1)})
    \\                self.delta({"tool_calls": [{"index": 0, "id": "c%d%d" % (turn, done), "type": "function", "function": {"name": "bash", "arguments": args}}]})
    \\                self.delta({}, "tool_calls")
    \\            elif "LARGA" in text:
    \\                self.delta({"content": LONG}); self.delta({}, "stop")
    \\            elif "TABLA" in text:
    \\                self.delta({"content": TABLE}); self.delta({}, "stop")
    \\            elif "LENTA" in text:
    \\                for i in range(1, 31):
    \\                    self.delta({"content": "LENTA-%02d renglón de la respuesta que llega despacio\n" % i}); time.sleep(0.1)
    \\                self.delta({}, "stop")
    \\            else:
    \\                self.delta({"content": "CORTA-%d listo." % turn}); self.delta({}, "stop")
    \\            self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake", "choices": [],
    \\                     "usage": {"prompt_tokens": 11, "completion_tokens": 7}})
    \\            self.chunk(b"data: [DONE]\n\n")
    \\            self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
    \\        except (BrokenPipeError, ConnectionResetError):
    \\            pass
    \\http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
;

const CONFIG =
    \\agent:
    \\  system_template: "You are a helpful assistant."
    \\  step_limit: 0
    \\model:
    \\  cost_tracking: ignore_errors
    \\
;

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

fn sleepMs(io: std.Io, ms: i64) void {
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

fn findTmux(alloc: std.mem.Allocator, io: std.Io) ?[]const u8 {
    for ([_][]const u8{ "/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux", "/bin/tmux" }) |p| {
        std.Io.Dir.cwd().access(io, p, .{}) catch continue;
        return alloc.dupe(u8, p) catch null;
    }
    return null;
}

/// 'texto' para sh (comillas simples escapadas).
fn shQuote(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(alloc, '\'');
    for (text) |b| {
        if (b == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, b);
    }
    try out.append(alloc, '\'');
    return out.items;
}

/// Servidor tmux privado (socket en el directorio del test).
const Tmux = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    bin: []const u8,
    dir: []const u8,
    sock: []const u8,
    env: helpers.EnvMap,
    seq: usize = 0,

    fn run(self: *Tmux, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.alloc, &.{ self.bin, "-u", "-S", self.sock, "-f", "/dev/null" });
        try argv.appendSlice(self.alloc, args);
        self.seq += 1;
        const out_path = try std.fmt.allocPrint(self.alloc, "{s}/tmux_out_{d}.txt", .{ self.dir, self.seq });
        const out_f = try std.Io.Dir.cwd().createFile(self.io, out_path, .{});
        var child = try std.process.spawn(self.io, .{
            .argv = argv.items,
            .environ_map = &self.env,
            .cwd = .{ .path = self.dir },
            .stdin = .ignore,
            .stdout = .{ .file = out_f },
            .stderr = .ignore,
        });
        _ = try child.wait(self.io);
        out_f.close(self.io);
        return std.Io.Dir.cwd().readFileAlloc(self.io, out_path, self.alloc, .limited(1 << 24));
    }

    fn send(self: *Tmux, text: []const u8) !void {
        _ = try self.run(&.{ "send-keys", "-t", "h", "-l", "--", text });
    }

    fn key(self: *Tmux, name: []const u8) !void {
        _ = try self.run(&.{ "send-keys", "-t", "h", name });
    }

    fn screen(self: *Tmux) ![]const u8 {
        return self.run(&.{ "capture-pane", "-p", "-t", "h" });
    }

    fn kill(self: *Tmux) void {
        _ = self.run(&.{"kill-server"}) catch {};
    }
};

/// Historial de tmux y pantalla visible, en filas.
const Capture = struct {
    history: []const []const u8,
    screen: []const []const u8,
};

fn splitLines(alloc: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try out.append(alloc, std.mem.trimEnd(u8, line, " "));
    if (out.items.len > 0 and out.items[out.items.len - 1].len == 0) _ = out.pop();
    return out.items;
}

fn capture(t: *Tmux) !Capture {
    const hs_text = try t.run(&.{ "display-message", "-p", "-t", "h", "#{history_size} #{pane_height}" });
    var it = std.mem.tokenizeAny(u8, hs_text, " \n");
    const hs = try std.fmt.parseInt(usize, it.next() orelse "0", 10);
    const all = try splitLines(t.alloc, try t.run(&.{ "capture-pane", "-p", "-S", "-", "-E", "-", "-t", "h" }));
    const cut = @min(hs, all.len);
    return .{ .history = all[0..cut], .screen = all[cut..] };
}

fn isSeparator(line: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "──────────────────────────────");
}

fn isBandRow(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    return isSeparator(line) or std.mem.eql(u8, t, "┃") or std.mem.startsWith(u8, t, "ask ·") or
        std.mem.startsWith(u8, t, "full access ·") or
        std.mem.indexOf(u8, t, "openai/fake ·") != null or std.mem.indexOf(u8, t, "esc to interrupt") != null or
        std.mem.indexOf(u8, t, "Terminal too small") != null;
}

fn dumpCapture(cap: Capture) void {
    std.debug.print("--- historial ({d} filas):\n", .{cap.history.len});
    for (cap.history, 0..) |line, i| std.debug.print("h{d:>4}|{s}\n", .{ i, line });
    std.debug.print("--- pantalla:\n", .{});
    for (cap.screen, 0..) |line, i| std.debug.print("s{d:>4}|{s}\n", .{ i + 1, line });
}

/// Espera a que la pantalla contenga `needle` (si no es "") y no cambie por
/// `quiet_ms`, sin la fila de actividad.
fn waitStable(t: *Tmux, needle: []const u8, quiet_ms: i64) !void {
    const started = nowMs(t.io);
    var prev: []const u8 = "";
    var since = nowMs(t.io);
    while (nowMs(t.io) - started < 40_000) {
        const s = try t.screen();
        if (std.mem.indexOf(u8, s, "panic") != null) {
            std.debug.print("\n--- panic en pantalla:\n{s}\n", .{s});
            return error.Panic;
        }
        const ready = (needle.len == 0 or std.mem.indexOf(u8, s, needle) != null) and
            std.mem.indexOf(u8, s, "esc to interrupt") == null;
        if (!ready or !std.mem.eql(u8, s, prev)) {
            prev = s;
            since = nowMs(t.io);
        } else if (nowMs(t.io) - since >= quiet_ms) return;
        sleepMs(t.io, 100);
    }
    std.debug.print("\n--- la pantalla no se asentó (esperando «{s}»):\n{s}\n", .{ needle, prev });
    return error.ScreenNotStable;
}

fn sizeArgs(alloc: std.mem.Allocator, cols: u16, rows: u16) ![]const []const u8 {
    const out = try alloc.alloc([]const u8, 7);
    out[0] = "resize-window";
    out[1] = "-t";
    out[2] = "h";
    out[3] = "-x";
    out[4] = try std.fmt.allocPrint(alloc, "{d}", .{cols});
    out[5] = "-y";
    out[6] = try std.fmt.allocPrint(alloc, "{d}", .{rows});
    return out;
}

/// La conversación hasta el footer: cada marca al menos una vez y en orden
/// (su primera aparición), a lo más `max_repeats` filas repetidas en total,
/// nada de la banda en el historial y nunca dos filas en blanco seguidas.
fn expectNeverLost(alloc: std.mem.Allocator, cap: Capture, marks: []const []const u8, max_repeats: usize, what: []const u8) !void {
    for (cap.history) |line| {
        if (isBandRow(line)) {
            std.debug.print("\n--- {s}: fila de la banda en el historial de tmux: «{s}»\n", .{ what, line });
            dumpCapture(cap);
            return error.BandInHistory;
        }
    }
    var sep: usize = cap.screen.len;
    while (sep > 0 and !isSeparator(cap.screen[sep - 1])) sep -= 1;
    if (sep == 0) {
        std.debug.print("\n--- {s}: no hay footer en pantalla\n", .{what});
        dumpCapture(cap);
        return error.NoFooter;
    }
    var convo: std.ArrayList([]const u8) = .empty;
    try convo.appendSlice(alloc, cap.history);
    try convo.appendSlice(alloc, cap.screen[0 .. sep - 1]);
    var last: usize = 0;
    var first: ?usize = null;
    var repeats: usize = 0;
    for (marks) |m| {
        var n: usize = 0;
        var at: ?usize = null;
        for (convo.items, 0..) |line, k| {
            if (std.mem.indexOf(u8, line, m) != null) {
                n += 1;
                if (at == null) at = k;
            }
        }
        if (n == 0 or at.? < last) {
            std.debug.print("\n--- {s}: «{s}» aparece {d} veces (primera en {?d}, la anterior en {d})\n", .{ what, m, n, at, last });
            dumpCapture(cap);
            return error.RowLost;
        }
        repeats += n - 1;
        if (first == null) first = at;
        last = at.?;
    }
    if (repeats > max_repeats) {
        std.debug.print("\n--- {s}: {d} filas repetidas (tope {d})\n", .{ what, repeats, max_repeats });
        dumpCapture(cap);
        return error.TooManyRepeats;
    }
    var end = convo.items.len;
    while (end > first.? and convo.items[end - 1].len == 0) end -= 1;
    var run: usize = 0;
    for (convo.items[first.?..end], first.?..) |line, k| {
        run = if (line.len == 0) run + 1 else 0;
        if (run >= 2) {
            std.debug.print("\n--- {s}: dos filas en blanco seguidas (fila {d})\n", .{ what, k });
            dumpCapture(cap);
            return error.GapInHistory;
        }
    }
    if (repeats > 0) std.debug.print("{s}: {d} filas repetidas, ninguna perdida\n", .{ what, repeats });
}

fn resizeTo(t: *Tmux, alloc: std.mem.Allocator, cols: u16, rows: u16) !void {
    _ = try t.run(try sizeArgs(alloc, cols, rows));
}

test "e2e R5: visor de ctrl+o durante un resize, tabla en un cambio de ancho y arrastre mientras llega la respuesta: repetir, nunca perder" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const tmux_bin = findTmux(alloc, io) orelse return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
    try helpers.makeDir(alloc, dir);
    const sock = try std.fmt.allocPrint(alloc, "{s}/t.sock", .{dir});
    // sun_path: 104 bytes en macOS, 108 en Linux.
    if (sock.len >= 100) return error.SkipZigTest;
    try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_repite.py", .{dir});
    try helpers.writeFile(alloc, script, SERVER_SCRIPT);
    var server = try std.process.spawn(io, .{
        .argv = &.{ "python3", script, PORT },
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
        } else |_| sleepMs(io, 50);
    }
    if (!ready) return error.ServerNotReady;

    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var pane: std.ArrayList(u8) = .empty;
    try pane.print(alloc, "#!/bin/sh\ncd {s} || exit 1\nenv -i", .{try shQuote(alloc, dir)});
    try pane.appendSlice(alloc, " TMUX=\"$TMUX\" TMUX_PANE=\"$TMUX_PANE\"");
    const env_pairs = [_][2][]const u8{
        .{ "HOME", dir },
        .{ "PATH", "/usr/bin:/bin:/usr/sbin:/sbin" },
        .{ "TMPDIR", "/tmp" },
        .{ "TERM", "xterm-256color" },
        .{ "LANG", "en_US.UTF-8" },
        .{ "MSWEA_CONFIG_DIR", dir },
        .{ "MSWEA_GLOBAL_CONFIG_DIR", dir },
        .{ "MSWEA_SILENT_STARTUP", "1" },
        .{ "MSWEA_CONFIGURED", "true" },
        .{ "MSWEA_SEARCH_TOOL", "bash" },
        .{ "MSWEA_GREPY_ENGINES", "classic" },
        .{ "MSWEA_AIDER", "0" },
        .{ "DO_NOT_TRACK", "1" },
        .{ "OPENAI_API_KEY", "fake-key" },
        .{ "OPENAI_API_BASE", base },
    };
    for (env_pairs) |kv| try pane.print(alloc, " {s}={s}", .{ kv[0], try shQuote(alloc, kv[1]) });
    try pane.print(alloc, " {s} --model openai/fake\nrc=$?\nprintf '__SALIO__ rc=%s\\n' \"$rc\"\nexec sleep 100000\n", .{try shQuote(alloc, bin)});
    const pane_path = try std.fmt.allocPrint(alloc, "{s}/pane.sh", .{dir});
    try helpers.writeFile(alloc, pane_path, pane.items);

    var t = Tmux{
        .alloc = alloc,
        .io = io,
        .bin = tmux_bin,
        .dir = dir,
        .sock = sock,
        .env = try helpers.makeEnv(alloc, &.{
            .{ "PATH", "/usr/bin:/bin:/usr/sbin:/sbin" },
            .{ "HOME", dir },
            .{ "TERM", "xterm-256color" },
            .{ "LANG", "en_US.UTF-8" },
        }),
    };
    var cbuf: [8]u8 = undefined;
    var rbuf: [8]u8 = undefined;
    _ = try t.run(&.{
        "start-server",                                                            ";",
        "set-option",                                                              "-g",
        "history-limit",                                                           "20000",
        ";",                                                                       "set-option",
        "-g",                                                                      "window-size",
        "manual",                                                                  ";",
        "new-session",                                                             "-d",
        "-s",                                                                      "h",
        "-x",                                                                      try std.fmt.bufPrint(&cbuf, "{d}", .{COLS}),
        "-y",                                                                      try std.fmt.bufPrint(&rbuf, "{d}", .{ROWS}),
        try std.fmt.allocPrint(alloc, "sh {s}", .{try shQuote(alloc, pane_path)}),
    });
    defer t.kill();

    try waitStable(&t, "Run /help", 500);
    var marks: std.ArrayList([]const u8) = .empty;
    try t.send("LARGA-uno haz la lista");
    sleepMs(io, 300);
    try t.key("Enter");
    try waitStable(&t, "RESP-25", 800);
    try marks.appendSlice(alloc, &.{ "LARGA-uno", "salida-1-1", "salida-1-2", "salida-1-3" });
    for (1..26) |i| try marks.append(alloc, try std.fmt.allocPrint(alloc, "RESP-{d:0>2} ", .{i}));
    try expectNeverLost(alloc, try capture(&t), marks.items, 0, "tras el primer turno");

    // El visor abierto durante el resize.
    try t.key("C-o");
    try waitStable(&t, "ctrl+o close", 500);
    try resizeTo(&t, alloc, COLS, 22);
    try waitStable(&t, "", 700);
    try t.key("C-o");
    try waitStable(&t, "", 900);
    try expectNeverLost(alloc, try capture(&t), marks.items, 4, "visor: encoger, cerrar");
    try resizeTo(&t, alloc, COLS, ROWS);
    try waitStable(&t, "", 900);
    try expectNeverLost(alloc, try capture(&t), marks.items, 4, "visor: volver");

    // La tabla en la costura de un cambio de ancho.
    try t.send("TABLA-dos muestra la tabla");
    sleepMs(io, 300);
    try t.key("Enter");
    try waitStable(&t, "PAR-08", 800);
    try marks.appendSlice(alloc, &.{ "TABLA-dos", "TABLA-ini", "ZK-a", "ZK-b", "ZK-c", "ZK-d" });
    for (1..9) |i| try marks.append(alloc, try std.fmt.allocPrint(alloc, "PAR-{d:0>2} ", .{i}));
    try expectNeverLost(alloc, try capture(&t), marks.items, 4, "tras la tabla");
    try resizeTo(&t, alloc, 46, ROWS);
    try waitStable(&t, "", 900);
    try resizeTo(&t, alloc, COLS, ROWS);
    try waitStable(&t, "", 900);
    try expectNeverLost(alloc, try capture(&t), marks.items, 4 + 14, "tabla: 46 columnas y de vuelta");

    // Un arrastre mientras llega la respuesta final.
    try t.send("LENTA-tres responde despacio");
    sleepMs(io, 300);
    try t.key("Enter");
    const started = nowMs(io);
    while (nowMs(io) - started < 20_000) {
        const s = try t.screen();
        if (std.mem.indexOf(u8, s, "LENTA-05") != null) break;
        sleepMs(io, 50);
    }
    const drag = [_][2]u16{ .{ 96, 28 }, .{ 92, 27 }, .{ 88, 26 }, .{ 92, 27 }, .{ 96, 28 }, .{ 98, 29 }, .{ 99, 30 }, .{ COLS, ROWS } };
    for (drag) |s| {
        try resizeTo(&t, alloc, s[0], s[1]);
        sleepMs(io, 40);
    }
    try waitStable(&t, "LENTA-30", 1200);
    try marks.append(alloc, "LENTA-tres");
    for (1..31) |i| try marks.append(alloc, try std.fmt.allocPrint(alloc, "LENTA-{d:0>2} ", .{i}));
    try expectNeverLost(alloc, try capture(&t), marks.items, 4 + 14 + 4, "arrastre mientras llega la respuesta");
}
