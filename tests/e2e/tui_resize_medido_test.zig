//! CONTRATO e2e:tui-resize-medido — ronda 4: el BINARIO mide el cursor tras
//! cada resize (sonda CPR) y sabe quién es el terminal por XTVERSION.
//!
//! `zig-out/bin/mini-tui` en un PTY de 24x90 contra un modelo falso, sin TMUX
//! ni TERM_PROGRAM salvo donde se dice. Lo que escribe se reproduce en
//! `test_vt`, que contesta como un terminal de verdad (posición del cursor a
//! cada DSR 6, XTVERSION y DA1) y se le devuelve por el PTY:
//! - F2: el VT es tmux y contesta «tmux 3.7c» aunque el entorno no diga
//!   nada (el arnés con `env -i` dentro de tmux): el binario usa el modelo
//!   de tmux y los cambios de ancho no repiten filas;
//! - F1: tres resizes seguidos sin leer la salida en el medio (lo que el
//!   binario escriba llega al terminal DESPUÉS del último) no pierden filas;
//! - F5: a 4 filas se ve «Terminal too small» y al volver no falta nada;
//! - F4: un resize con «Approve command?» en pantalla se repinta en el
//!   momento (antes nada se repintaba hasta contestar y se perdían las dos
//!   filas del aviso);
//! - /quit deja el aviso de la sesión pegado a la conversación.
//! En iTerm2 y Ghostty (TERM_PROGRAM y XTVERSION) lo mismo, cada uno con su
//! VT; un terminal que no contesta XTVERSION (desconocido) no pierde filas.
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

const PORT = "21692";
const ROWS: u16 = 24;
const COLS: u16 = 90;
const PARAGRAPHS = 8;

/// Modelo falso: con LARGA, dos pasos `printf` y párrafos de 75 columnas
/// (ANS-k-ini … Zk); con APROBAR, un `rm -rf ./junk_a` (pide aprobación) y
/// después APROBAR-fin; si no, CORTA-<turno>. SSE si se pide stream.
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
    \\        elif "APROBAR" in text and done < 1:
    \\            call = {"id": "a%d" % turn, "type": "function",
    \\                    "function": {"name": "bash", "arguments": json.dumps({"command": "rm -rf ./junk_a"})}}
    \\            content, finish = None, "tool_calls"
    \\        elif "APROBAR" in text:
    \\            content, finish = "APROBAR-fin listo.", "stop"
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
        (std.mem.startsWith(u8, t, "ask ·") or std.mem.startsWith(u8, t, "full access ·")) or std.mem.indexOf(u8, t, "esc to interrupt") != null or
        std.mem.indexOf(u8, t, "Terminal too small") != null;
}

const Term = enum { tmux, iterm2, ghostty };

const Case = struct {
    term: Term,
    /// TERM_PROGRAM del binario (null = sin la variable).
    term_program: ?[]const u8,
    /// Lo que el VT contesta a XTVERSION (null = no contesta).
    xtversion: ?[]const u8,
    exact: bool,
    name: []const u8,
};

/// El binario en un PTY y el VT que hace de terminal (contesta las sondas).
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

    fn start(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, tmp: *std.testing.TmpDir, case: Case) !*Session {
        const io = threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        try helpers.makeDir(alloc, dir);
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_medido.py", .{dir});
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
        vt.xtversion = case.xtversion;
        vt.answer_da = true;
        // El shell antes de la sesión.
        for (1..41) |i| try vt.feed(try std.fmt.allocPrint(alloc, "pre-{d:0>2}\r\n", .{i}));

        const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
        const child = try std.process.spawn(io, .{
            .argv = &.{ try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo}), "--no-yolo", "--model", "openai/fake" },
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

    /// Lee del PTY, lo pasa al VT en el acto y le devuelve al binario lo
    /// que el VT contestó (como un terminal).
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
            send(self.master, self.vt.replies.items);
            self.vt.replies.clearRetainingCapacity();
        }
    }

    fn settle(self: *Session, ms: i64) !void {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < ms) try self.pump(20);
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
    /// actividad.
    fn waitIdle(self: *Session) !void {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < 30_000) {
            try self.settle(200);
            if ((try self.vt.lastSeparatorRow(self.alloc)) != null and (try self.vt.findRow(self.alloc, "esc to interrupt")) == null) return;
        }
        return error.TurnDidNotEnd;
    }

    /// El terminal cambia de tamaño: su grilla (el VT), el PTY y el SIGWINCH
    /// que el kernel manda al grupo de primer plano de la tty (aquí el hijo
    /// no tiene la tty como terminal de control, así que se manda a mano).
    fn setSize(self: *Session, rows: u16, cols: u16) !void {
        try self.vt.resize(rows, cols);
        var ws: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(self.master, tiocswinsz, &ws);
        if (self.child.id) |pid| std.posix.kill(pid, .WINCH) catch {};
    }

    /// Un resize (VT y PTY a la vez) y el binario repinta.
    fn resize(self: *Session, rows: u16, cols: u16) !void {
        try self.settle(100);
        try self.setSize(rows, cols);
        try self.settle(900);
    }

    /// Una ráfaga: los tamaños seguidos, 10 ms entre uno y otro, SIN leer la
    /// salida en el medio (lo que el binario escriba entre medio el VT lo
    /// aplica después del último, como un terminal que va atrasado).
    fn burst(self: *Session, sizes: []const [2]u16) !void {
        try self.settle(100);
        for (sizes) |s| {
            try self.setSize(s[0], s[1]);
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
        }
        try self.settle(1200);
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
/// una, y nada de la banda en el historial. `cuts`: con `exact`, una línea
/// que el borde de arriba cortó se repinta entera (cada repetición a dos
/// filas de la anterior), una vez por cambio de ancho.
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

fn expectLive(alloc: std.mem.Allocator, vt: *vt_mod.Vt, marks: []const []const u8, exact: bool, cuts: usize, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)) orelse {
        std.debug.print("\n--- {s}: sin footer en pantalla\n", .{what});
        var r: u16 = 1;
        while (r <= vt.rows) : (r += 1) std.debug.print("{d:>4}|{s}\n", .{ r, try vt.rowText(alloc, r) });
        return error.NoFooter;
    };
    try expectMarks(alloc, vt, sep - 1, marks, exact, cuts, what);
    // El footer al fondo, o pegado al documento con todo en blanco debajo.
    var ok = sep == vt.rows - 3 and (try vt.rowText(alloc, vt.rows)).len > 0;
    if (!ok) {
        ok = sep + 3 <= vt.rows and (try vt.rowText(alloc, sep + 3)).len > 0;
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
    try expectLive(alloc, &s.vt, marks.items, true, 0, try std.fmt.allocPrint(alloc, "{s}: al arrancar", .{case.name}));

    const at = s.captured.items.len;
    send(s.master, "LARGA-uno haz la lista\r");
    try s.waitFor(at, "Z8");
    try s.waitIdle();
    try marks.appendSlice(alloc, &.{ "LARGA-uno", "salida-1-1", "salida-1-2" });
    for (1..PARAGRAPHS + 1) |i| {
        try marks.append(alloc, try std.fmt.allocPrint(alloc, "ANS-{d}-ini", .{i}));
        // Ghostty con ?7l no re-envuelve: al angostar corta sus filas
        // (historial incluido); ahí cuentan las marcas del principio.
        if (case.term != .ghostty) try marks.append(alloc, try std.fmt.allocPrint(alloc, "Z{d}", .{i}));
    }
    try expectLive(alloc, &s.vt, marks.items, case.exact, 0, try std.fmt.allocPrint(alloc, "{s}: tras el turno", .{case.name}));

    // Lo del VT de tmux: parte las filas al angostar pero no las vuelve a
    // unir ni re-envuelve el historial al ensanchar (tmux sí), así que un
    // crecer DESPUÉS de un cambio de ancho le baja trozos de otro ancho; por
    // eso los cambios de ancho van al final.
    var cuts: usize = 0;
    // F5: 4 filas y de vuelta.
    try s.resize(4, COLS);
    try std.testing.expect((try s.vt.findRow(alloc, "Terminal too small")) != null);
    try s.resize(ROWS, COLS);
    try expectLive(alloc, &s.vt, marks.items, case.exact, cuts, try std.fmt.allocPrint(alloc, "{s}: 4 filas y de vuelta", .{case.name}));

    // F4: resize con el aviso de aprobación en pantalla.
    const ap = s.captured.items.len;
    send(s.master, "APROBAR-dos borra eso\r");
    try s.waitFor(ap, "[Enter/y] Yes");
    try s.settle(400);
    try marks.appendSlice(alloc, &.{ "APROBAR-dos", "Approve command?", "[Enter/y] Yes" });
    try s.resize(ROWS - 6, COLS);
    try expectLive(alloc, &s.vt, marks.items, case.exact, cuts, try std.fmt.allocPrint(alloc, "{s}: encoger con el aviso de aprobación", .{case.name}));
    try s.resize(ROWS, COLS);
    try expectLive(alloc, &s.vt, marks.items, case.exact, cuts, try std.fmt.allocPrint(alloc, "{s}: volver con el aviso de aprobación", .{case.name}));
    const rj = s.captured.items.len;
    send(s.master, "n");
    try s.waitFor(rj, "APROBAR-fin");
    try s.waitIdle();
    try marks.appendSlice(alloc, &.{ "Rejected by user", "APROBAR-fin" });
    try expectLive(alloc, &s.vt, marks.items, case.exact, cuts, try std.fmt.allocPrint(alloc, "{s}: tras rechazar", .{case.name}));

    // F1: ráfagas sin leer la salida en el medio.
    try s.burst(&.{ .{ 18, COLS }, .{ 30, COLS }, .{ ROWS, COLS } });
    try expectLive(alloc, &s.vt, marks.items, case.exact, cuts, try std.fmt.allocPrint(alloc, "{s}: ráfaga 18-30-24", .{case.name}));
    try s.burst(&.{ .{ 20, 100 }, .{ ROWS, COLS } });
    cuts += 1;
    try expectLive(alloc, &s.vt, marks.items, case.exact, cuts, try std.fmt.allocPrint(alloc, "{s}: ráfaga que vuelve al tamaño de antes", .{case.name}));

    // F2: cambios de ancho (y de alto) medidos.
    const steps = [_][2]u16{
        .{ ROWS, COLS - 20 }, // angostar: los párrafos pasan a dos renglones
        .{ ROWS, COLS }, // ensanchar
        .{ ROWS - 4, COLS - 12 }, // encoger y angostar
        .{ ROWS, COLS }, // crecer y ensanchar
    };
    for (steps) |st| {
        try s.resize(st[0], st[1]);
        cuts += 1;
        try expectLive(alloc, &s.vt, marks.items, case.exact, cuts, try std.fmt.allocPrint(alloc, "{s}: tras {d}x{d}", .{ case.name, st[1], st[0] }));
    }

    const quit_at = s.captured.items.len;
    send(s.master, "/quit");
    try s.waitFor(quit_at, "/quit");
    try s.settle(300);
    send(s.master, "\r");
    try std.testing.expectEqual(@as(c_int, 0), try s.waitExit());
    const session = (try s.vt.findRow(alloc, "guardada · para seguir")) orelse return error.NoSessionLine;
    var above = session;
    while (above > 1 and (try s.vt.rowText(alloc, above - 1)).len == 0) above -= 1;
    try std.testing.expect(session - above <= 1 and above > 1);
    try expectMarks(alloc, &s.vt, session - 1, marks.items, case.exact, cuts, try std.fmt.allocPrint(alloc, "{s}: tras salir", .{case.name}));
    try std.testing.expect((try s.vt.findRow(alloc, "──────────────────────────────")) == null);
}

test "e2e: sin TMUX ni TERM_PROGRAM, el terminal contesta XTVERSION «tmux 3.7c» y el binario mide cada resize: ni ráfagas, ni 4 filas, ni el aviso de aprobación pierden o repiten filas" {
    if (!supports_pty) return error.SkipZigTest;
    try runCase(.{ .term = .tmux, .term_program = null, .xtversion = "tmux 3.7c", .exact = true, .name = "tmux por XTVERSION" });
}

test "e2e: iTerm2 (TERM_PROGRAM y XTVERSION) medido: lo mismo" {
    if (!supports_pty) return error.SkipZigTest;
    try runCase(.{ .term = .iterm2, .term_program = "iTerm.app", .xtversion = "iTerm2 3.5.11", .exact = true, .name = "iTerm2" });
}

test "e2e: Ghostty (TERM_PROGRAM y XTVERSION) medido: lo mismo" {
    if (!supports_pty) return error.SkipZigTest;
    try runCase(.{ .term = .ghostty, .term_program = "ghostty", .xtversion = "ghostty 1.1.3", .exact = true, .name = "Ghostty" });
}

test "e2e: un terminal que no contesta XTVERSION (desconocido), medido, no pierde filas" {
    if (!supports_pty) return error.SkipZigTest;
    try runCase(.{ .term = .tmux, .term_program = null, .xtversion = null, .exact = false, .name = "desconocido" });
}
