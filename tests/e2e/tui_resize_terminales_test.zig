//! CONTRATO e2e:tui-resize-terminales — el BINARIO deduce el terminal de
//! TERM_PROGRAM (fuera de tmux) y sus resizes no pierden ni repiten filas.
//!
//! `zig-out/bin/mini-tui` en un PTY de 24x90 contra un modelo falso, con
//! TERM_PROGRAM=iTerm.app, TERM_PROGRAM=ghostty o sin TERM_PROGRAM (terminal
//! desconocido) y sin TMUX. Todo lo que escribe se reproduce en `test_vt` con
//! el modelo de resize de ese terminal (iTerm2, Ghostty; tmux para el
//! desconocido), y cada resize se aplica al PTY y al VT a la vez:
//! - 40 filas del shell antes de la sesión: crecer con la conversación corta
//!   las deja en el historial, una vez y en orden;
//! - un turno con dos pasos y una respuesta de párrafos que cambian de alto
//!   con el ancho, y resizes de alto, de ancho y de ambos: la conversación
//!   entera, sin la banda en el historial y con el footer al fondo (en el
//!   terminal desconocido ninguna fila se pierde, alguna puede repetirse);
//! - /quit deja el aviso de la sesión pegado a la conversación.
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

const PORT = "21691";
const ROWS: u16 = 24;
const COLS: u16 = 90;
const PARAGRAPHS = 8;

/// Modelo falso: con LARGA en el prompt, dos pasos `printf` y una respuesta
/// de párrafos de 75 columnas (a 90 un renglón, a 70 dos) que abren con
/// ANS-k-ini y cierran con Zk en las últimas columnas (el corte mecánico de
/// la fila dura nunca parte la marca); si no, CORTA-<turno>. SSE si se pide
/// stream.
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port = int(sys.argv[1])
    \\LONG = "Revisé el inventario:\n\n" + "\n\n".join("ANS-%d-ini el umbral de stock bajo y la urgencia faltante ya cuadran bien Z%d" % (i, i) for i in range(1, 9))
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
    \\        if "LARGA" in text and done < 2:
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

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

fn send(master: std.posix.fd_t, bytes: []const u8) void {
    _ = c.write(master, bytes.ptr, bytes.len);
}

fn isBandRow(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    return std.mem.startsWith(u8, t, "──────────────────────────────") or std.mem.eql(u8, t, "┃") or
        std.mem.startsWith(u8, t, "ask ·") or std.mem.startsWith(u8, t, "full access ·") or std.mem.indexOf(u8, t, "esc to interrupt") != null;
}

const Term = enum { tmux, iterm2, ghostty };

const Case = struct {
    term: Term,
    /// TERM_PROGRAM del binario (null = sin la variable).
    term_program: ?[]const u8,
    exact: bool,
    name: []const u8,
};

/// El binario en un PTY y el VT que hace de terminal.
const Session = struct {
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    io: std.Io,
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
    child: std.process.Child,
    server: std.process.Child,
    captured: std.ArrayList(u8) = .empty,
    fed: usize = 0,
    vt: vt_mod.Vt,
    exited: bool = false,

    fn start(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, tmp: *std.testing.TmpDir, case: Case) !*Session {
        const io = threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        try helpers.makeDir(alloc, dir);
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_resize.py", .{dir});
        try helpers.writeFile(alloc, script, SERVER_SCRIPT);
        var server = try std.process.spawn(io, .{
            .argv = &.{ "python3", script, PORT },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer server.kill(io);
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
        if (master < 0) return error.OpenptFailed;
        errdefer closeFd(threaded, master);
        if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.GrantptFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, c.ptsname(master) orelse return error.PtsnameFailed, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        errdefer closeFd(threaded, slave);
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
        try env.put("TERM", "xterm-256color");
        _ = env.swapRemove("TMUX");
        _ = env.swapRemove("TMUX_PANE");
        _ = env.swapRemove("LC_TERMINAL");
        _ = env.swapRemove("LC_TERMINAL_VERSION");
        _ = env.swapRemove("TERM_PROGRAM");
        if (case.term_program) |tp| try env.put("TERM_PROGRAM", tp);

        var vt = try vt_mod.Vt.init(alloc, ROWS, COLS, true);
        switch (case.term) {
            .tmux => {
                vt.scroll_on_clear = true;
                vt.reflow_narrow = true;
            },
            .iterm2 => vt.resize_model = .iterm2,
            .ghostty => vt.resize_model = .ghostty,
        }
        // El shell antes de la sesión.
        for (1..41) |i| try vt.feed(try std.fmt.allocPrint(alloc, "pre-{d:0>2}\r\n", .{i}));

        const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
        const child = try std.process.spawn(io, .{
            .argv = &.{ try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo}), "--model", "openai/fake" },
            .environ_map = &env,
            .cwd = .{ .path = dir },
            .stdin = .{ .file = slave_file },
            .stdout = .{ .file = slave_file },
            .stderr = .{ .file = slave_file },
        });
        const self = try alloc.create(Session);
        self.* = .{
            .alloc = alloc,
            .threaded = threaded,
            .io = io,
            .master = master,
            .slave = slave,
            .child = child,
            .server = server,
            .vt = vt,
        };
        return self;
    }

    fn deinit(self: *Session) void {
        if (!self.exited) helpers.killChildDraining(self.alloc, self.io, &self.child, self.master, null);
        self.server.kill(self.io);
        closeFd(self.threaded, self.slave);
        closeFd(self.threaded, self.master);
    }

    fn pump(self: *Session, wait_ms: i32) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, wait_ms) catch return;
        if (n == 0) return;
        var buf: [65536]u8 = undefined;
        const got = std.posix.read(self.master, &buf) catch 0;
        if (got > 0) try self.captured.appendSlice(self.alloc, buf[0..got]);
    }

    /// Lee hasta `ms` y pasa lo leído al VT.
    fn settle(self: *Session, ms: i64) !void {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < ms) try self.pump(20);
        try self.vt.feed(self.captured.items[self.fed..]);
        self.fed = self.captured.items.len;
    }

    fn waitFor(self: *Session, from: usize, marker: []const u8) !void {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < 60_000) {
            if (std.mem.indexOfPos(u8, self.captured.items, @min(from, self.captured.items.len), marker) != null) return;
            if (std.mem.indexOf(u8, self.captured.items, "panic:") != null) break;
            try self.pump(50);
        }
        const tail = self.captured.items[self.captured.items.len -| 4000..];
        std.debug.print("\n--- nunca apareció «{s}»; final del pintado:\n{s}\n", .{ marker, tail });
        return error.MarkerNotShown;
    }

    /// El turno terminó EN PANTALLA: footer pintado y sin la fila de
    /// actividad (VT aparte, del mismo tamaño, solo para mirar).
    fn waitIdle(self: *Session) !void {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < 30_000) {
            try self.settle(200);
            if ((try self.vt.lastSeparatorRow(self.alloc)) != null and (try self.vt.findRow(self.alloc, "esc to interrupt")) == null) return;
        }
        return error.TurnDidNotEnd;
    }

    /// El terminal cambia de tamaño (VT y PTY a la vez) y el binario repinta.
    fn resize(self: *Session, rows: u16, cols: u16) !void {
        try self.settle(100);
        try self.vt.resize(rows, cols);
        var ws: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(self.master, tiocswinsz, &ws);
        try self.settle(700);
    }

    fn waitExit(self: *Session) !c_int {
        const pid = self.child.id.?;
        const started = nowMs(self.io);
        var status: c_int = 0;
        while (nowMs(self.io) - started < 15_000) {
            try self.pump(20);
            if (std.c.waitpid(pid, &status, 1) == pid) {
                self.exited = true;
                self.child.id = null;
                try self.settle(200);
                return status;
            }
        }
        return error.DidNotExit;
    }
};

fn countWith(lines: []const []const u8, needle: []const u8) usize {
    var n: usize = 0;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) n += 1;
    }
    return n;
}

fn firstWith(lines: []const []const u8, needle: []const u8) ?usize {
    for (lines, 0..) |line, i| {
        if (std.mem.indexOf(u8, line, needle) != null) return i;
    }
    return null;
}

/// Lo escrito hasta `last_row` (historial + pantalla): las filas del shell
/// una vez y en orden, las de la conversación una vez (`exact`) o al menos
/// una, y nada de la banda en el historial. `cuts` (cambios de ancho hechos):
/// una línea que el borde de arriba cortó se repinta entera, así que con
/// `exact` una marca puede repetirse justo en el borde del historial (cada
/// aparición a dos filas de la anterior), una vez por cambio de ancho.
fn expectMarks(alloc: std.mem.Allocator, vt: *vt_mod.Vt, last_row: u16, marks: []const []const u8, exact: bool, cuts: usize, what: []const u8) !void {
    const all = try vt.history(alloc, last_row);
    var last: usize = 0;
    var repeats: usize = 0;
    for (marks) |m| {
        const shell_row = std.mem.startsWith(u8, m, "pre-");
        const n = countWith(all, m);
        const at = firstWith(all, m) orelse 0;
        var ok = n > 0 and at >= last;
        if (n > 1 and shell_row) ok = false;
        if (n > 1 and exact and !shell_row) {
            var prev = at;
            var k: usize = 1;
            while (k < n) : (k += 1) {
                const next = (firstWith(all[prev + 1 ..], m) orelse 0) + prev + 1;
                if (next - prev > 2) ok = false;
                prev = next;
            }
            repeats += n - 1;
        }
        if (!ok) {
            std.debug.print("\n--- {s}: «{s}» aparece {d} veces (primera en la fila {d}):\n", .{ what, m, n, at });
            vt_mod.dump(all, 0, all.len);
            return error.HistoryNotIntact;
        }
        last = at;
    }
    if (repeats > cuts) {
        std.debug.print("\n--- {s}: {d} filas repetidas (como mucho {d}):\n", .{ what, repeats, cuts });
        vt_mod.dump(all, 0, all.len);
        return error.TooManyRepeats;
    }
    for (vt.scrollback.items) |line| {
        if (isBandRow(line)) {
            std.debug.print("\n--- {s}: fila de la banda en el historial: «{s}»\n", .{ what, line });
            vt_mod.dump(all, 0, all.len);
            return error.BandInHistory;
        }
    }
}

/// `place`: .none, .bottom (separador en rows-3, barra de estado al fondo) o
/// .placed (al fondo, o la banda pegada al documento con todo en blanco
/// debajo: cuando el hueco libre sería mayor que el documento a la vista la
/// banda sigue al documento, para que un encogido no suba filas en blanco
/// al historial).
const Place = enum { none, bottom, placed };

fn expectLive(alloc: std.mem.Allocator, vt: *vt_mod.Vt, marks: []const []const u8, exact: bool, cuts: usize, place: Place, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)) orelse {
        std.debug.print("\n--- {s}: sin footer en pantalla\n", .{what});
        return error.NoFooter;
    };
    try expectMarks(alloc, vt, sep - 1, marks, exact, cuts, what);
    if (place == .none) return;
    var ok = sep == vt.rows - 3 and (try vt.rowText(alloc, vt.rows)).len > 0;
    if (!ok and place == .placed) {
        ok = sep + 3 <= vt.rows and (try vt.rowText(alloc, sep + 3)).len > 0 and
            (sep < 3 or (try vt.rowText(alloc, sep - 1)).len > 0 or (try vt.rowText(alloc, sep - 2)).len > 0);
        var r: u16 = sep + 4;
        while (ok and r <= vt.rows) : (r += 1) {
            if ((try vt.rowText(alloc, r)).len > 0) ok = false;
        }
    }
    if (!ok) {
        std.debug.print("\n--- {s}: el footer no está en su sitio:\n", .{what});
        var r: u16 = 1;
        while (r <= vt.rows) : (r += 1) std.debug.print("{d:>4}|{s}\n", .{ r, try vt.rowText(alloc, r) });
        return error.FooterNotAtBottom;
    }
}

fn runCase(case: Case) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const s = try Session.start(alloc, &threaded, &tmp, case);
    defer s.deinit();
    try s.waitFor(0, "Run /help for commands");
    try s.waitIdle();

    var marks: std.ArrayList([]const u8) = .empty;
    for (1..41) |i| try marks.append(alloc, try std.fmt.allocPrint(alloc, "pre-{d:0>2}", .{i}));
    try marks.append(alloc, "Run /help for commands");
    try expectLive(alloc, &s.vt, marks.items, true, 0, .none, try std.fmt.allocPrint(alloc, "{s}: al arrancar", .{case.name}));
    // La conversación corta: crecer y volver no borra al shell (crece menos
    // que el header: en un terminal que NO baja filas el empuje conservador
    // del desconocido subiría también filas de la banda).
    try s.resize(ROWS + 4, COLS);
    try expectLive(alloc, &s.vt, marks.items, case.exact, 0, .none, try std.fmt.allocPrint(alloc, "{s}: crecer con la sesión corta", .{case.name}));
    try s.resize(ROWS, COLS);
    try expectLive(alloc, &s.vt, marks.items, case.exact, 0, .none, try std.fmt.allocPrint(alloc, "{s}: volver con la sesión corta", .{case.name}));

    const at = s.captured.items.len;
    send(s.master, "LARGA-uno haz la lista\r");
    try s.waitFor(at, "Z8");
    try s.waitIdle();
    try marks.appendSlice(alloc, &.{ "LARGA-uno", "salida-1-1", "salida-1-2" });
    for (1..PARAGRAPHS + 1) |i| {
        try marks.append(alloc, try std.fmt.allocPrint(alloc, "ANS-{d}-ini", .{i}));
        // Ghostty con ?7l no re-envuelve: al angostar corta TODAS sus filas,
        // historial incluido, y lo que pasa de la columna nueva se pierde en
        // el terminal mismo; ahí cuentan las marcas del principio.
        if (case.term != .ghostty) try marks.append(alloc, try std.fmt.allocPrint(alloc, "Z{d}", .{i}));
    }
    try expectLive(alloc, &s.vt, marks.items, case.exact, 0, .bottom, try std.fmt.allocPrint(alloc, "{s}: tras el turno", .{case.name}));

    const steps = [_][2]u16{
        .{ ROWS - 6, COLS }, // encoger
        .{ ROWS + 4, COLS }, // crecer
        .{ ROWS, COLS }, // volver
        .{ ROWS, COLS - 20 }, // angostar: los párrafos pasan a dos renglones
        .{ ROWS, COLS }, // ensanchar
        .{ ROWS - 4, COLS - 12 }, // encoger y angostar
        .{ ROWS, COLS }, // crecer y ensanchar
    };
    var cuts: usize = 0;
    var cols_now: u16 = COLS;
    for (steps) |st| {
        try s.resize(st[0], st[1]);
        if (st[1] != cols_now) cuts += 1;
        cols_now = st[1];
        try expectLive(alloc, &s.vt, marks.items, case.exact, cuts, .placed, try std.fmt.allocPrint(alloc, "{s}: tras {d}x{d}", .{ case.name, st[1], st[0] }));
    }

    const quit_at = s.captured.items.len;
    send(s.master, "/quit");
    try s.waitFor(quit_at, "/quit");
    try s.settle(300);
    send(s.master, "\r");
    try std.testing.expectEqual(@as(c_int, 0), try s.waitExit());
    // El aviso de la sesión pegado a la conversación, y todo en el historial.
    const session = (try s.vt.findRow(alloc, "guardada · para seguir")) orelse return error.NoSessionLine;
    var above = session;
    while (above > 1 and (try s.vt.rowText(alloc, above - 1)).len == 0) above -= 1;
    try std.testing.expect(session - above <= 1 and above > 1);
    try expectMarks(alloc, &s.vt, session - 1, marks.items, case.exact, cuts, try std.fmt.allocPrint(alloc, "{s}: tras salir", .{case.name}));
    try std.testing.expect((try s.vt.findRow(alloc, "──────────────────────────────")) == null);
}

// Ronda 5 (R2): este VT no contesta la sonda del resize (el pump no le
// devuelve nada al binario), así que cada resize se repinta SIN medida. Sin
// medida el binario ya no confía en el modelo del terminal nombrado solo: le
// suma el par conservador (el nombre puede no ser el de quien mueve la
// grilla, y un modelo exacto equivocado borraba filas). En iTerm2 y Ghostty
// de verdad eso puede repetir alguna fila, nunca perderla: lo exacto es el
// camino medido (tui-resize-medido, tui-resize-turno). Antes: `.exact = true`.
test "e2e: TERM_PROGRAM=iTerm.app sin respuesta a la sonda, el binario usa el modelo de iTerm2 más el conservador y los resizes no pierden filas" {
    if (!supports_pty) return error.SkipZigTest;
    try runCase(.{ .term = .iterm2, .term_program = "iTerm.app", .exact = false, .name = "iTerm2" });
}

test "e2e: TERM_PROGRAM=ghostty sin respuesta a la sonda, el binario usa el modelo de Ghostty más el conservador y los resizes no pierden filas" {
    if (!supports_pty) return error.SkipZigTest;
    try runCase(.{ .term = .ghostty, .term_program = "ghostty", .exact = false, .name = "Ghostty" });
}

test "e2e: sin TERM_PROGRAM ni TMUX, el modelo conservador no pierde filas (el terminal es tmux)" {
    if (!supports_pty) return error.SkipZigTest;
    try runCase(.{ .term = .tmux, .term_program = null, .exact = false, .name = "desconocido" });
}
