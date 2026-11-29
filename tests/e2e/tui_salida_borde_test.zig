//! CONTRATO e2e:tui-salida-borde — el BINARIO sale dejando el aviso de la
//! sesión pegado a la conversación, no encima.
//!
//! `zig-out/bin/mini-tui` en un PTY de 30x100 contra un modelo falso. Todo
//! lo que escribe se reproduce en `test_vt` (VT con scrollback que, como
//! tmux, xterm y Ghostty, lleva el cursor a home con `?6l`):
//! - /quit tras un turno largo (la banda asentada al fondo) y Ctrl+C con el
//!   composer vacío recién arrancado: «sesión … guardada» cae justo bajo la
//!   última fila de la conversación (a lo sumo la fila en blanco que el
//!   documento ya traía), el cursor queda en la columna 1 de la fila
//!   siguiente y ninguna fila de la conversación se pisa ni se repite;
//! - nada de la banda (separador, composer, barra de estado) queda a la
//!   vista ni en el scrollback.
//! Antes el `?6l` de la restauración, escrita después de borrar la franja,
//! subía el aviso a la fila 2 sobre el transcript visible.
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

const PORT = "21591";
const ROWS: u16 = 30;
const COLS: u16 = 100;
const ANSWER_LINES = 25;

/// Modelo falso: con LARGA en el prompt, tres pasos `printf` y una respuesta
/// de 25 renglones RESP-NN; si no, CORTA-<turno>. SSE si se pide stream.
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

fn pumpFor(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8), ms: i64) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < ms) try pump(alloc, master, captured, 20);
}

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

/// Espera a que el turno termine EN PANTALLA (footer pintado, sin la fila de
/// actividad).
fn waitIdle(alloc: std.mem.Allocator, io: std.Io, master: std.posix.fd_t, captured: *std.ArrayList(u8)) !void {
    const started = nowMs(io);
    while (nowMs(io) - started < 30_000) {
        try pumpFor(alloc, io, master, captured, 150);
        var vt = try vt_mod.Vt.init(alloc, ROWS, COLS, true);
        defer vt.deinit();
        try vt.feed(captured.items);
        if ((try vt.lastSeparatorRow(alloc)) != null and (try vt.findRow(alloc, "esc to interrupt")) == null) return;
    }
    return error.TurnDidNotEnd;
}

fn send(master: std.posix.fd_t, bytes: []const u8) void {
    _ = c.write(master, bytes.ptr, bytes.len);
}

fn isBandRow(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    return std.mem.startsWith(u8, t, "──────────────────────────────") or std.mem.eql(u8, t, "┃") or
        std.mem.startsWith(u8, t, "ask ·") or std.mem.startsWith(u8, t, "full access ·") or std.mem.indexOf(u8, t, "esc to interrupt") != null;
}

const Session = struct {
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    io: std.Io,
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
    child: std.process.Child,
    server: std.process.Child,
    captured: std.ArrayList(u8) = .empty,
    exited: bool = false,

    fn start(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, tmp: *std.testing.TmpDir) !*Session {
        const io = threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        try helpers.makeDir(alloc, dir);
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), CONFIG);
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_salida.py", .{dir});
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
        if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.GrantptFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, c.ptsname(master) orelse return error.PtsnameFailed, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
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
        };
        return self;
    }

    fn deinit(self: *Session) void {
        if (!self.exited) helpers.killChildDraining(self.alloc, self.io, &self.child, self.master, null);
        self.server.kill(self.io);
        closeFd(self.threaded, self.slave);
        closeFd(self.threaded, self.master);
    }

    fn waitExit(self: *Session) !c_int {
        const pid = self.child.id.?;
        const started = nowMs(self.io);
        var status: c_int = 0;
        while (nowMs(self.io) - started < 15_000) {
            try pump(self.alloc, self.master, &self.captured, 20);
            if (std.c.waitpid(pid, &status, 1) == pid) {
                self.exited = true;
                self.child.id = null;
                try pumpFor(self.alloc, self.io, self.master, &self.captured, 200);
                return status;
            }
        }
        return error.DidNotExit;
    }
};

/// Tras la salida: el aviso justo bajo la conversación, el cursor debajo y
/// la conversación entera, sin la banda.
fn expectSessionLineAtEdge(alloc: std.mem.Allocator, wire: []const u8, marks: []const []const u8) !void {
    var vt = try vt_mod.Vt.init(alloc, ROWS, COLS, true);
    try vt.feed(wire);
    const session = (try vt.findRow(alloc, "guardada · para seguir")) orelse return error.NoSessionLine;
    var above = session;
    while (above > 1 and (try vt.rowText(alloc, above - 1)).len == 0) above -= 1;
    const doc_rows = try vt.history(alloc, session - 1);
    if (session - above > 1 or above == 1) {
        std.debug.print("\n--- el aviso no cae pegado a la conversación (fila {d}, conversación hasta la {d}):\n", .{ session, above - 1 });
        vt_mod.dump(doc_rows, doc_rows.len -| 12, doc_rows.len);
        return error.SessionLineNotAtEdge;
    }
    try std.testing.expectEqual(session + 1, vt.row);
    try std.testing.expectEqual(@as(u16, 1), vt.col);
    var r = session + 1;
    while (r <= ROWS) : (r += 1) try std.testing.expectEqualStrings("", try vt.rowText(alloc, r));
    for (doc_rows) |line| {
        if (isBandRow(line)) {
            std.debug.print("\n--- fila de la banda tras salir: «{s}»\n", .{line});
            vt_mod.dump(doc_rows, 0, doc_rows.len);
            return error.BandAfterExit;
        }
    }
    for (marks) |m| {
        var n: usize = 0;
        for (doc_rows) |line| {
            if (std.mem.indexOf(u8, line, m) != null) n += 1;
        }
        if (n != 1) {
            std.debug.print("\n--- tras salir «{s}» aparece {d} veces:\n", .{ m, n });
            vt_mod.dump(doc_rows, 0, doc_rows.len);
            return error.MarkerCountAfterExit;
        }
    }
    try std.testing.expect(vt.autowrap);
    try std.testing.expect(vt.cursor_visible);
}

test "e2e: /quit tras un turno largo deja el aviso pegado a la conversación" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const s = try Session.start(alloc, &threaded, &tmp);
    defer s.deinit();
    try waitForAfter(alloc, io, s.master, &s.captured, 0, "Run /help for commands");
    var at = s.captured.items.len;
    send(s.master, "LARGA-uno haz la lista\r");
    try waitForAfter(alloc, io, s.master, &s.captured, at, "RESP-25");
    try waitIdle(alloc, io, s.master, &s.captured);
    at = s.captured.items.len;
    send(s.master, "/quit");
    try waitForAfter(alloc, io, s.master, &s.captured, at, "/quit");
    try pumpFor(alloc, io, s.master, &s.captured, 300);
    send(s.master, "\r");
    try std.testing.expectEqual(@as(c_int, 0), try s.waitExit());

    var marks: std.ArrayList([]const u8) = .empty;
    try marks.appendSlice(alloc, &.{ "LARGA-uno", "salida-1-1", "salida-1-2", "salida-1-3" });
    for (1..ANSWER_LINES + 1) |i| try marks.append(alloc, try std.fmt.allocPrint(alloc, "RESP-{d:0>2} ", .{i}));
    try expectSessionLineAtEdge(alloc, s.captured.items, marks.items);
}

test "e2e: Ctrl+C con el composer vacío al arrancar deja el aviso bajo el header" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const s = try Session.start(alloc, &threaded, &tmp);
    defer s.deinit();
    try waitForAfter(alloc, io, s.master, &s.captured, 0, "Run /help for commands");
    var at = s.captured.items.len;
    send(s.master, "corta-uno\r");
    try waitForAfter(alloc, io, s.master, &s.captured, at, "CORTA-1");
    try waitIdle(alloc, io, s.master, &s.captured);
    at = s.captured.items.len;
    send(s.master, "\x03");
    try std.testing.expectEqual(@as(c_int, 0), try s.waitExit());
    try expectSessionLineAtEdge(alloc, s.captured.items, &.{ "Run /help for commands", "corta-uno", "CORTA-1" });
}
