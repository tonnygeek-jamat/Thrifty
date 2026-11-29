//! CONTRATO e2e:tui-resize-turno — ronda 5: el BINARIO mide también los
//! resizes a MITAD de turno (mientras el modelo razona en streaming y
//! mientras corre un comando), así que un terminal que dice ser uno y mueve
//! la grilla como otro no pierde filas.
//!
//! - R2: en la ronda 4 la sonda del resize vencía antes de que el turno
//!   leyera su respuesta (el turno lee la entrada cada 90-120 ms, la sonda
//!   esperaba 100 ms) y el reconcile usaba el modelo del terminal NOMBRADO.
//!   Con TERM_PROGRAM e XTVERSION de iTerm2 o de Ghostty sobre una grilla
//!   que se comporta como tmux (un multiplexor que no contesta XTVERSION
//!   dentro de iTerm2), los resizes a mitad de turno borraban filas de la
//!   conversación. Ahora el reconcile espera la medida y, sin medida, usa
//!   el modelo conservador sea cual sea el terminal.
//! - R3: /quit apretado ~20 ms después de agrandar la ventana borraba del
//!   historial las últimas filas de la conversación (la salida borraba desde
//!   el borde viejo del documento, antes de que el terminal bajara filas) y
//!   al achicar dejaba filas de la banda en el historial. Ahora la salida
//!   asienta y mide el resize pendiente antes de borrar la banda.
//!
//! `zig-out/bin/mini-tui` en un PTY contra un modelo falso; lo que escribe va
//! a `test_vt`, que contesta las sondas (posición del cursor, XTVERSION,
//! DA1) y se le devuelve por el PTY.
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

const PORT = "21752";
const ROWS: u16 = 24;
const COLS: u16 = 90;
const WARM = 30;
const STEPS = 5;

/// Modelo falso (SSE). LARGA: una lista de 30 filas ANS-NN. PASOS: 5 pasos,
/// cada uno razona ~1 s (marca RZ-<k>) y pide `printf 'OUT-<k>-A'`; el
/// paso 2 duerme 1.5 s en el comando; al final FIN-PASOS. Si no, CORTA.
const SERVER_SCRIPT =
    \\import http.server, json, sys, time
    \\port = int(sys.argv[1])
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
    \\        self.chunk(b": keep-alive\n\n")
    \\        try:
    \\            if "LARGA" in text:
    \\                self.delta({"content": "Lista:\n\n" + "\n".join("- ANS-%02d punto de la lista numero %d" % (i, i) for i in range(1, 31))})
    \\                self.delta({}, "stop")
    \\            elif "PASOS" in text and done < 5:
    \\                k = done + 1
    \\                for i in range(12):
    \\                    self.delta({"reasoning_content": "RZ-%d pienso el paso con calma %02d " % (k, i)}); time.sleep(0.08)
    \\                cmd = ("sleep 1.5; " if k == 2 else "") + "printf 'OUT-%s-%s\\n' " + str(k) + " A"
    \\                args = json.dumps({"command": cmd})
    \\                self.delta({"tool_calls": [{"index": 0, "id": "p%d" % k, "type": "function", "function": {"name": "bash", "arguments": args}}]})
    \\                self.delta({}, "tool_calls")
    \\            elif "PASOS" in text:
    \\                self.delta({"content": "FIN-PASOS listo."}); self.delta({}, "stop")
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

fn send(master: std.posix.fd_t, bytes: []const u8) void {
    _ = c.write(master, bytes.ptr, bytes.len);
}

fn isBandRow(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    return std.mem.startsWith(u8, t, "──────────────────────────────") or std.mem.eql(u8, t, "┃") or
        std.mem.startsWith(u8, t, "ask ·") or std.mem.startsWith(u8, t, "full access ·") or std.mem.indexOf(u8, t, "esc to interrupt") != null;
}

/// Cómo mueve la grilla el VT (el terminal de verdad).
const Grid = enum { tmux, iterm2 };

const Case = struct {
    grid: Grid,
    /// TERM_PROGRAM del binario (null = sin la variable).
    term_program: ?[]const u8,
    /// Lo que el VT contesta a XTVERSION.
    xtversion: []const u8,
    /// Cada fila una sola vez; si no, al menos una (nunca se pierde).
    exact: bool,
    name: []const u8,
    /// El VT contesta la posición del cursor (la sonda del resize). Sin eso
    /// el binario repinta sin medida: el modelo nombrado más el conservador.
    answer_cpr: bool = true,
};

const Session = struct {
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    io: std.Io,
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
    child: std.process.Child,
    server: std.process.Child,
    captured: std.ArrayList(u8) = .empty,
    vt: vt_mod.Vt,
    exited: bool = false,
    answer_cpr: bool = true,

    fn start(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, tmp: *std.testing.TmpDir, case: Case) !*Session {
        const io = threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        try helpers.makeDir(alloc, dir);
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_turno.py", .{dir});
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
        switch (case.grid) {
            .tmux => {
                vt.scroll_on_clear = true;
                vt.reflow_narrow = true;
            },
            .iterm2 => vt.resize_model = .iterm2,
        }
        vt.xtversion = case.xtversion;
        vt.answer_da = true;
        for (1..31) |i| try vt.feed(try std.fmt.allocPrint(alloc, "pre-{d:0>2}\r\n", .{i}));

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
            .answer_cpr = case.answer_cpr,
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
        if (got == 0) return;
        try self.captured.appendSlice(self.alloc, buf[0..got]);
        try self.vt.feed(buf[0..got]);
        if (self.vt.replies.items.len > 0) {
            if (self.answer_cpr) {
                send(self.master, self.vt.replies.items);
            } else {
                // Todo menos las posiciones del cursor (ESC [ fila ; col R).
                var keep: std.ArrayList(u8) = .empty;
                const r = self.vt.replies.items;
                var i: usize = 0;
                while (i < r.len) {
                    if (r[i] == 0x1b and i + 1 < r.len and r[i + 1] == '[') {
                        var j = i + 2;
                        while (j < r.len and (std.ascii.isDigit(r[j]) or r[j] == ';')) j += 1;
                        if (j < r.len and r[j] == 'R') {
                            i = j + 1;
                            continue;
                        }
                    }
                    try keep.append(self.alloc, r[i]);
                    i += 1;
                }
                if (keep.items.len > 0) send(self.master, keep.items);
            }
            self.vt.replies.clearRetainingCapacity();
        }
    }

    fn settle(self: *Session, ms: i64) !void {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < ms) try self.pump(5);
    }

    fn waitFor(self: *Session, from: usize, marker: []const u8) !void {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < 60_000) {
            if (std.mem.indexOfPos(u8, self.captured.items, @min(from, self.captured.items.len), marker) != null) return;
            if (std.mem.indexOf(u8, self.captured.items, "panic:") != null) break;
            try self.pump(20);
        }
        const tail = self.captured.items[self.captured.items.len -| 4000..];
        std.debug.print("\n--- nunca apareció «{s}»; final del pintado:\n{s}\n", .{ marker, tail });
        return error.MarkerNotShown;
    }

    fn waitIdle(self: *Session) !void {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < 30_000) {
            try self.settle(200);
            if ((try self.vt.lastSeparatorRow(self.alloc)) != null and (try self.vt.findRow(self.alloc, "esc to interrupt")) == null) return;
        }
        return error.TurnDidNotEnd;
    }

    fn setSize(self: *Session, rows: u16, cols: u16) !void {
        try self.vt.resize(rows, cols);
        var ws: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(self.master, tiocswinsz, &ws);
        if (self.child.id) |pid| std.posix.kill(pid, .WINCH) catch {};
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

/// Historial + pantalla hasta `last_row`: cada marca al menos una vez (una
/// sola con `exact`) y en orden; las del shell, una vez; nada de la banda
/// en el historial.
fn expectMarks(alloc: std.mem.Allocator, vt: *vt_mod.Vt, last_row: u16, marks: []const []const u8, exact: bool, what: []const u8) !void {
    const all = try vt.history(alloc, last_row);
    var last: usize = 0;
    var dups: usize = 0;
    for (marks) |m| {
        const n = countWith(all, m);
        const at = firstWith(all, m) orelse 0;
        const shell_row = std.mem.startsWith(u8, m, "pre-");
        if (n == 0 or at < last or (n > 1 and (exact or shell_row))) {
            std.debug.print("\n--- {s}: «{s}» aparece {d} veces (primera en la fila {d}):\n", .{ what, m, n, at });
            vt_mod.dump(all, 0, all.len);
            return error.HistoryNotIntact;
        }
        dups += n - 1;
        last = at;
    }
    for (vt.scrollback.items) |line| {
        if (isBandRow(line)) {
            std.debug.print("\n--- {s}: fila de la banda en el historial: «{s}»\n", .{ what, line });
            vt_mod.dump(all, 0, all.len);
            return error.BandInHistory;
        }
    }
    if (dups > 0) std.debug.print("{s}: {d} filas repetidas (ninguna perdida)\n", .{ what, dups });
}

fn expectLive(alloc: std.mem.Allocator, vt: *vt_mod.Vt, marks: []const []const u8, exact: bool, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)) orelse {
        std.debug.print("\n--- {s}: sin footer en pantalla\n", .{what});
        var r: u16 = 1;
        while (r <= vt.rows) : (r += 1) std.debug.print("{d:>4}|{s}\n", .{ r, try vt.rowText(alloc, r) });
        return error.NoFooter;
    };
    try expectMarks(alloc, vt, sep - 1, marks, exact, what);
}

fn warmMarks(alloc: std.mem.Allocator, marks: *std.ArrayList([]const u8)) !void {
    for (1..31) |i| try marks.append(alloc, try std.fmt.allocPrint(alloc, "pre-{d:0>2}", .{i}));
    try marks.append(alloc, "Run /help for commands");
    try marks.append(alloc, "LARGA-uno");
    for (1..WARM + 1) |i| try marks.append(alloc, try std.fmt.allocPrint(alloc, "ANS-{d:0>2}", .{i}));
}

/// Una sesión con la lista larga a la vista y un turno de 5 pasos con tres
/// resizes en el medio: mientras razona el paso 1 (encoge y angosta),
/// mientras duerme el comando del paso 2 (crece y ensancha) y mientras
/// razona el paso 4 (vuelve).
fn runMidTurn(case: Case) !void {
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
    try warmMarks(alloc, &marks);

    var at = s.captured.items.len;
    send(s.master, "LARGA-uno haz la lista\r");
    try s.waitFor(at, "ANS-30");
    try s.waitIdle();
    try expectLive(alloc, &s.vt, marks.items, true, try std.fmt.allocPrint(alloc, "{s}: tras la lista", .{case.name}));

    at = s.captured.items.len;
    send(s.master, "PASOS-dos corre los pasos\r");
    // Paso 1, razonando: encoge y angosta.
    try s.waitFor(at, "RZ-1");
    try s.settle(300);
    try s.setSize(ROWS - 6, COLS - 14);
    // Paso 2: el comando duerme 1.5 s; crece y ensancha mientras corre.
    try s.waitFor(at, "RZ-2");
    try s.settle(1300);
    try s.setSize(ROWS + 6, COLS + 14);
    // Paso 4, razonando: vuelve.
    try s.waitFor(at, "RZ-4");
    try s.settle(300);
    try s.setSize(ROWS, COLS);
    try s.waitFor(at, "FIN-PASOS");
    try s.waitIdle();
    try marks.append(alloc, "PASOS-dos");
    for (1..STEPS + 1) |k| try marks.append(alloc, try std.fmt.allocPrint(alloc, "OUT-{d}-A", .{k}));
    try marks.append(alloc, "FIN-PASOS");
    try expectLive(alloc, &s.vt, marks.items, case.exact, try std.fmt.allocPrint(alloc, "{s}: tras los resizes a mitad de turno", .{case.name}));

    const quit_at = s.captured.items.len;
    send(s.master, "/quit");
    try s.waitFor(quit_at, "/quit");
    try s.settle(300);
    send(s.master, "\r");
    try std.testing.expectEqual(@as(c_int, 0), try s.waitExit());
}

// En una grilla que se mueve como tmux, encoger deja el caret en la última
// fila: la misma donde un frame del turno caído sobre la grilla nueva lo
// habría dejado. Esa medida no se usa (ver tui-resize-aviso-tarde) y el
// reconcile repite alguna fila; ninguna se pierde.
test "e2e R2: TERM_PROGRAM e XTVERSION de iTerm2 sobre una grilla que se mueve como tmux: los resizes a mitad de turno no pierden filas" {
    if (!supports_pty) return error.SkipZigTest;
    try runMidTurn(.{ .grid = .tmux, .term_program = "iTerm.app", .xtversion = "iTerm2 3.6.0", .exact = false, .name = "iTerm2 sobre tmux" });
}

test "e2e R2: TERM_PROGRAM e XTVERSION de Ghostty sobre una grilla que se mueve como tmux: los resizes a mitad de turno no pierden filas" {
    if (!supports_pty) return error.SkipZigTest;
    try runMidTurn(.{ .grid = .tmux, .term_program = "ghostty", .xtversion = "ghostty 1.2.0", .exact = false, .name = "Ghostty sobre tmux" });
}

test "e2e R2: iTerm2 nombrado sobre una grilla de tmux que NO contesta la sonda: sin medida, el modelo de iTerm2 más el conservador no pierde filas" {
    if (!supports_pty) return error.SkipZigTest;
    try runMidTurn(.{ .grid = .tmux, .term_program = "iTerm.app", .xtversion = "iTerm2 3.6.0", .exact = false, .name = "iTerm2 sobre tmux sin sonda", .answer_cpr = false });
}

test "e2e R2: iTerm2 de verdad (lo que usa el dueño): los resizes a mitad de turno no pierden ni repiten filas" {
    if (!supports_pty) return error.SkipZigTest;
    try runMidTurn(.{ .grid = .iterm2, .term_program = "iTerm.app", .xtversion = "iTerm2 3.6.0", .exact = true, .name = "iTerm2" });
}

/// R3: /quit apretado justo después de un resize (antes de que se asiente).
fn runQuitRace(case: Case, size: [2]u16, enter_after_ms: i64) !void {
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
    try warmMarks(alloc, &marks);
    const at = s.captured.items.len;
    send(s.master, "LARGA-uno haz la lista\r");
    try s.waitFor(at, "ANS-30");
    try s.waitIdle();

    const quit_at = s.captured.items.len;
    send(s.master, "/quit");
    try s.waitFor(quit_at, "/quit");
    try s.settle(300);
    try s.setSize(size[0], size[1]);
    try s.settle(enter_after_ms);
    send(s.master, "\r");
    try std.testing.expectEqual(@as(c_int, 0), try s.waitExit());
    const what = try std.fmt.allocPrint(alloc, "{s}: /quit {d} ms tras pasar a {d}x{d}", .{ case.name, enter_after_ms, size[1], size[0] });
    const session = (try s.vt.findRow(alloc, "guardada · para seguir")) orelse {
        std.debug.print("\n--- {s}: sin el aviso de la sesión\n", .{what});
        return error.NoSessionLine;
    };
    try expectMarks(alloc, &s.vt, session - 1, marks.items, true, what);
    try std.testing.expect((try s.vt.findRow(alloc, "──────────────────────────────")) == null);
}

test "e2e R3: /quit 20 ms después de agrandar o achicar la ventana no borra filas de la conversación ni deja la banda en el historial" {
    if (!supports_pty) return error.SkipZigTest;
    const tmux_case: Case = .{ .grid = .tmux, .term_program = null, .xtversion = "tmux 3.7c", .exact = true, .name = "tmux" };
    try runQuitRace(tmux_case, .{ ROWS + 8, COLS + 20 }, 20);
    try runQuitRace(tmux_case, .{ ROWS - 7, COLS }, 20);
    const iterm_case: Case = .{ .grid = .iterm2, .term_program = "iTerm.app", .xtversion = "iTerm2 3.6.0", .exact = true, .name = "iTerm2" };
    try runQuitRace(iterm_case, .{ ROWS + 8, COLS + 20 }, 20);
    try runQuitRace(iterm_case, .{ ROWS - 7, COLS }, 20);
}
