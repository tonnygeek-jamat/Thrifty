//! CONTRATO e2e:tui-historial-tmux — el BINARIO dentro de un tmux de verdad
//! (servidor privado, `-f /dev/null`, opciones por defecto: scroll-on-clear
//! encendido) no deja basura ni huecos en el historial y al salir el aviso
//! de la sesión cae pegado a la conversación.
//!
//! `zig-out/bin/mini-tui` corre en un panel de 100x30 contra un modelo falso
//! (un turno con tres pasos y una respuesta de 25 renglones, y otro corto).
//! Lo que tmux guarda se lee con `capture-pane`:
//! - tras ctrl+l, abrir y cerrar ctrl+o, encoger, crecer y cambiar el ancho:
//!   en el historial no hay filas de la banda (separador, composer, barra de
//!   estado, actividad), cada marca de la conversación está una sola vez y
//!   en orden, y nunca hay dos filas en blanco seguidas;
//! - /quit deja «sesión … guardada» justo bajo la conversación (a lo sumo la
//!   fila en blanco que el documento ya traía) y el shell retoma debajo, sin
//!   pisar nada.
//! Sin tmux instalado el contrato se salta.
const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");

const supports_pty = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const PORT = "21593";
const ROWS: u16 = 30;
const COLS: u16 = 100;
const ANSWER_LINES = 25;

/// Modelo falso: si el último prompt dice LARGA, tres pasos `printf` y una
/// respuesta de 25 renglones RESP-NN; si no, CORTA-<turno>. SSE si el
/// request pide stream, JSON si no.
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port = int(sys.argv[1])
    \\LONG = "Lista de verificación:\n\n" + "".join("- RESP-%02d punto de verificación del inventario\n" % i for i in range(1, 26))
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    protocol_version = "HTTP/1.1"
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def chunk(self, data):
    \\        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n"); self.wfile.flush()
    \\    def ev(self, obj):
    \\        self.chunk(("data: " + json.dumps(obj) + "\n\n").encode())
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        msgs = body["messages"]
    \\        users = [i for i, m in enumerate(msgs) if m.get("role") == "user"]
    \\        turn = len(users)
    \\        last = msgs[users[-1]].get("content")
    \\        text = last if isinstance(last, str) else json.dumps(last)
    \\        done = sum(1 for m in msgs[users[-1]:] if m.get("role") == "tool")
    \\        call = None
    \\        if "LARGA" in text and done < 3:
    \\            call = {"id": "c%d%d" % (turn, done + 1), "type": "function",
    \\                    "function": {"name": "bash", "arguments": json.dumps({"command": "printf 'salida-%%s\\n' %d-%d" % (turn, done + 1)})}}
    \\            content, finish = None, "tool_calls"
    \\        elif "LARGA" in text:
    \\            content, finish = LONG, "stop"
    \\        else:
    \\            content, finish = "CORTA-%d listo." % turn, "stop"
    \\        usage = {"prompt_tokens": 11, "completion_tokens": 7}
    \\        if body.get("stream"):
    \\            self.send_response(200)
    \\            self.send_header("Content-Type", "text/event-stream")
    \\            self.send_header("Transfer-Encoding", "chunked")
    \\            self.end_headers()
    \\            delta = {"tool_calls": [dict(call, index=0)]} if call else {"content": content}
    \\            self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake",
    \\                     "choices": [{"index": 0, "delta": delta, "finish_reason": None}]})
    \\            self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake",
    \\                     "choices": [{"index": 0, "delta": {}, "finish_reason": finish}]})
    \\            self.ev({"id": "s", "object": "chat.completion.chunk", "created": 0, "model": "fake", "choices": [], "usage": usage})
    \\            self.chunk(b"data: [DONE]\n\n")
    \\            self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
    \\            return
    \\        msg = {"role": "assistant", "content": content}
    \\        if call: msg["tool_calls"] = [call]
    \\        data = json.dumps({"id": "x", "object": "chat.completion", "created": 0, "model": "fake",
    \\                           "choices": [{"index": 0, "message": msg, "finish_reason": finish}], "usage": usage}).encode()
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
        std.mem.indexOf(u8, t, "openai/fake ·") != null or std.mem.indexOf(u8, t, "esc to interrupt") != null;
}

fn markers(alloc: std.mem.Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(alloc, &.{ "LARGA-uno", "salida-1-1", "salida-1-2", "salida-1-3" });
    for (1..ANSWER_LINES + 1) |i| try out.append(alloc, try std.fmt.allocPrint(alloc, "RESP-{d:0>2} ", .{i}));
    try out.appendSlice(alloc, &.{ "corta-dos", "CORTA-2" });
    return out.items;
}

fn dumpCapture(cap: Capture) void {
    std.debug.print("--- historial ({d} filas):\n", .{cap.history.len});
    for (cap.history, 0..) |line, i| std.debug.print("h{d:>4}|{s}\n", .{ i, line });
    std.debug.print("--- pantalla:\n", .{});
    for (cap.screen, 0..) |line, i| std.debug.print("s{d:>4}|{s}\n", .{ i + 1, line });
}

/// El historial de tmux y la conversación en pantalla están limpios.
fn expectClean(alloc: std.mem.Allocator, cap: Capture, what: []const u8) !void {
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
    for (try markers(alloc)) |m| {
        var n: usize = 0;
        var at: usize = 0;
        for (convo.items, 0..) |line, k| {
            if (std.mem.indexOf(u8, line, m) != null) {
                n += 1;
                at = k;
            }
        }
        if (n != 1 or at < last) {
            std.debug.print("\n--- {s}: «{s}» aparece {d} veces (fila {d}, la anterior en {d})\n", .{ what, m, n, at, last });
            dumpCapture(cap);
            return error.MarkerCount;
        }
        if (first == null) first = at;
        last = at;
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

fn resizeTo(t: *Tmux, cols: u16, rows: u16) !void {
    var cbuf: [8]u8 = undefined;
    var rbuf: [8]u8 = undefined;
    _ = try t.run(&.{ "resize-window", "-t", "h", "-x", try std.fmt.bufPrint(&cbuf, "{d}", .{cols}), "-y", try std.fmt.bufPrint(&rbuf, "{d}", .{rows}) });
    try waitStable(t, "", 700);
}

test "e2e: dentro de tmux, ctrl+l, ctrl+o, resizes y /quit dejan el historial limpio" {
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
    const script = try std.fmt.allocPrint(alloc, "{s}/srv_tmux.py", .{dir});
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

    // El panel: el binario con un entorno mínimo (TMUX lo pone tmux) y una
    // marca cuando sale, para ver dónde retoma el shell.
    const bin = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo});
    var pane: std.ArrayList(u8) = .empty;
    try pane.print(alloc, "#!/bin/sh\ncd {s} || exit 1\nenv -i TMUX=\"$TMUX\" TMUX_PANE=\"$TMUX_PANE\"", .{try shQuote(alloc, dir)});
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
    // Opción por defecto de tmux: la que empujaba la pantalla al historial.
    const soc = try t.run(&.{ "show-options", "-gwv", "scroll-on-clear" });
    try std.testing.expectEqualStrings("on", std.mem.trim(u8, soc, " \n"));

    try waitStable(&t, "Run /help", 500);
    // Turno 1: tres pasos y la respuesta larga (la banda queda asentada).
    try t.send("LARGA-uno haz la lista");
    sleepMs(io, 300);
    try t.key("Enter");
    try waitStable(&t, "RESP-25", 800);
    // Turno 2: corto.
    try t.send("corta-dos");
    sleepMs(io, 300);
    try t.key("Enter");
    try waitStable(&t, "CORTA-2", 800);
    try expectClean(alloc, try capture(&t), "tras los turnos");

    try t.key("C-l");
    try waitStable(&t, "", 600);
    try expectClean(alloc, try capture(&t), "tras ctrl+l");

    try t.key("C-o");
    try waitStable(&t, "", 500);
    try t.key("C-o");
    try waitStable(&t, "", 600);
    try expectClean(alloc, try capture(&t), "tras abrir y cerrar ctrl+o");

    try resizeTo(&t, COLS, ROWS - 8);
    try expectClean(alloc, try capture(&t), "tras encoger");
    try resizeTo(&t, COLS, ROWS);
    try expectClean(alloc, try capture(&t), "tras crecer");
    // Cambio de ancho con la respuesta viva: se re-envuelve sin perder lo
    // de antes.
    try resizeTo(&t, COLS - 20, ROWS);
    try expectClean(alloc, try capture(&t), "tras angostar");
    try resizeTo(&t, COLS, ROWS);
    try expectClean(alloc, try capture(&t), "tras ensanchar");

    // /quit: el aviso pegado a la conversación y el shell debajo.
    try t.send("/quit");
    sleepMs(io, 400);
    try t.key("Enter");
    const started = nowMs(io);
    while (nowMs(io) - started < 20_000) {
        if (std.mem.indexOf(u8, try t.screen(), "__SALIO__") != null) break;
        sleepMs(io, 100);
    } else return error.DidNotExit;
    sleepMs(io, 300);
    const cap = try capture(&t);
    var session: ?usize = null;
    for (cap.screen, 0..) |line, i| {
        if (std.mem.indexOf(u8, line, "guardada · para seguir") != null) session = i;
    }
    const s = session orelse {
        dumpCapture(cap);
        return error.NoSessionLine;
    };
    try std.testing.expect(s + 1 < cap.screen.len);
    try std.testing.expect(std.mem.startsWith(u8, cap.screen[s + 1], "__SALIO__ rc=0"));
    // Sobre el aviso: la conversación, con a lo sumo una fila en blanco.
    var above = s;
    while (above > 0 and cap.screen[above - 1].len == 0) above -= 1;
    if (s - above > 1 or above == 0) {
        std.debug.print("\n--- {d} filas en blanco entre la conversación y el aviso\n", .{s - above});
        dumpCapture(cap);
        return error.SessionLineNotAtEdge;
    }
    // Nada de la conversación quedó bajo el aviso ni la banda en pantalla.
    for (cap.screen[s + 2 ..]) |line| try std.testing.expectEqualStrings("", line);
    var whole: std.ArrayList([]const u8) = .empty;
    try whole.appendSlice(alloc, cap.history);
    try whole.appendSlice(alloc, cap.screen[0..s]);
    for (whole.items) |line| {
        if (isBandRow(line)) {
            std.debug.print("\n--- fila de la banda tras salir: «{s}»\n", .{line});
            dumpCapture(cap);
            return error.BandAfterExit;
        }
    }
    for (try markers(alloc)) |m| {
        var n: usize = 0;
        for (whole.items) |line| {
            if (std.mem.indexOf(u8, line, m) != null) n += 1;
        }
        if (n != 1) {
            std.debug.print("\n--- tras salir «{s}» aparece {d} veces\n", .{ m, n });
            dumpCapture(cap);
            return error.MarkerCountAfterExit;
        }
    }
}
