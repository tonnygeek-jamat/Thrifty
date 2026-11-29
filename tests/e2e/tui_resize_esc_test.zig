//! CONTRATO e2e:tui-resize-esc — ronda 5 (R1): el BINARIO, con el modelo
//! razonando en streaming, recibe un resize y el usuario aprieta Esc 0, 50 o
//! 100 ms después: el turno se cancela («■ Cancelled») y el comando que el
//! modelo iba a pedir nunca corre. Lo mismo en «Approve command?»: Esc tras
//! un resize rechaza el comando.
//!
//! En la ronda 4 el Esc que llegaba con la sonda del resize en vuelo (los
//! primeros ~120 ms tras el resize) se retenía como principio de la
//! respuesta del terminal y se perdía con ella: el agente seguía con su
//! comando siguiente (15 de 15 veces en el arnés). Ctrl+C sí cancelaba.
//!
//! `zig-out/bin/mini-tui` en un PTY contra un modelo falso; lo que escribe va
//! a `test_vt`, que contesta las sondas como un terminal (posición del
//! cursor, XTVERSION, DA1) y se le devuelve por el PTY. Dos terminales: tmux
//! (contesta «tmux 3.7c») e iTerm2 (TERM_PROGRAM y «iTerm2 3.6.0»).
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

const PORT = "21751";
const ROWS: u16 = 24;
const COLS: u16 = 90;

/// Modelo falso (SSE): con ESC-<k>, ~5 s de razonamiento en trozos (marca
/// RZ-<k>) y después un `printf 'NUNCA-%s'` que no debe correr; con
/// APROBAR-<k>, un `rm -rf ./junk_<k>` (pide aprobación) y después
/// APROBAR-<k>-fin; si no, CORTA-<turno>.
const SERVER_SCRIPT =
    \\import http.server, json, re, sys, time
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
    \\        m = re.search(r"(ESC|APROBAR)-\d+", text)
    \\        tag = m.group(0) if m else "x"
    \\        self.send_response(200)
    \\        self.send_header("Content-Type", "text/event-stream")
    \\        self.send_header("Transfer-Encoding", "chunked")
    \\        self.end_headers()
    \\        self.chunk(b": keep-alive\n\n")
    \\        try:
    \\            if tag.startswith("ESC-") and done == 0:
    \\                for i in range(60):
    \\                    self.delta({"reasoning_content": "RZ-%s pienso el paso %02d con calma " % (tag, i)}); time.sleep(0.08)
    \\                args = json.dumps({"command": "printf 'NUNCA-%%s\\n' %s" % tag})
    \\                self.delta({"tool_calls": [{"index": 0, "id": "n%d" % turn, "type": "function", "function": {"name": "bash", "arguments": args}}]})
    \\                self.delta({}, "tool_calls")
    \\            elif tag.startswith("APROBAR-") and done == 0:
    \\                args = json.dumps({"command": "rm -rf ./junk_%d" % turn})
    \\                self.delta({"tool_calls": [{"index": 0, "id": "a%d" % turn, "type": "function", "function": {"name": "bash", "arguments": args}}]})
    \\                self.delta({}, "tool_calls")
    \\            elif tag.startswith("APROBAR-"):
    \\                self.delta({"content": "%s-fin listo." % tag}); self.delta({}, "stop")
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

const Term = enum { tmux, iterm2 };

const Case = struct {
    term: Term,
    term_program: ?[]const u8,
    xtversion: []const u8,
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
        const script = try std.fmt.allocPrint(alloc, "{s}/srv_esc.py", .{dir});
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
        }
        vt.xtversion = case.xtversion;
        vt.answer_da = true;
        for (1..31) |i| try vt.feed(try std.fmt.allocPrint(alloc, "pre-{d:0>2}\r\n", .{i}));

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

    /// El terminal cambia de tamaño: su grilla (el VT), el PTY y el SIGWINCH.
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

/// Los tamaños por los que pasa la sesión (cada resize, al siguiente).
const sizes = [_][2]u16{ .{ ROWS - 5, COLS - 12 }, .{ ROWS, COLS }, .{ ROWS + 4, COLS + 10 }, .{ ROWS, COLS } };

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

    var size_i: usize = 0;
    const delays = [_]i64{ 0, 50, 100 };
    for (delays) |delay| {
        const tag = try std.fmt.allocPrint(alloc, "ESC-{d}", .{delay});
        const at = s.captured.items.len;
        send(s.master, try std.fmt.allocPrint(alloc, "{s} piensa con calma\r", .{tag}));
        // El modelo ya está razonando (la vista previa en pantalla).
        try s.waitFor(at, try std.fmt.allocPrint(alloc, "RZ-{s}", .{tag}));
        try s.settle(400);
        const sz = sizes[size_i % sizes.len];
        size_i += 1;
        try s.setSize(sz[0], sz[1]);
        try s.settle(delay);
        const esc_at = s.captured.items.len;
        send(s.master, "\x1b");
        s.waitFor(esc_at, "Cancelled") catch |err| {
            std.debug.print("\n--- {s}: Esc {d} ms tras el resize a {d}x{d} no canceló el turno\n", .{ case.name, delay, sz[1], sz[0] });
            return err;
        };
        try s.waitIdle();
        // Lo que el modelo iba a pedir después no corrió.
        try s.settle(800);
        if (std.mem.indexOfPos(u8, s.captured.items, at, "NUNCA-") != null) {
            std.debug.print("\n--- {s}: tras el Esc ({d} ms) corrió el comando siguiente\n", .{ case.name, delay });
            return error.CommandRanAfterEsc;
        }
    }

    // «Approve command?»: resize y Esc al instante o a 50 ms rechaza.
    const approval_delays = [_]i64{ 0, 50 };
    for (approval_delays) |delay| {
        const tag = try std.fmt.allocPrint(alloc, "APROBAR-{d}", .{delay});
        const at = s.captured.items.len;
        send(s.master, try std.fmt.allocPrint(alloc, "{s} borra eso\r", .{tag}));
        try s.waitFor(at, "[Enter/y] Yes");
        try s.settle(300);
        const sz = sizes[size_i % sizes.len];
        size_i += 1;
        try s.setSize(sz[0], sz[1]);
        try s.settle(delay);
        const esc_at = s.captured.items.len;
        send(s.master, "\x1b");
        s.waitFor(esc_at, "Rejected by user") catch |err| {
            std.debug.print("\n--- {s}: Esc {d} ms tras el resize no rechazó el comando\n", .{ case.name, delay });
            return err;
        };
        try s.waitFor(esc_at, try std.fmt.allocPrint(alloc, "{s}-fin", .{tag}));
        try s.waitIdle();
    }

    const quit_at = s.captured.items.len;
    send(s.master, "/quit");
    try s.waitFor(quit_at, "/quit");
    try s.settle(300);
    send(s.master, "\r");
    try std.testing.expectEqual(@as(c_int, 0), try s.waitExit());
}

test "e2e: tmux (XTVERSION), Esc 0, 50 y 100 ms tras un resize a mitad del razonamiento cancela el turno; en la aprobación, rechaza" {
    if (!supports_pty) return error.SkipZigTest;
    try runCase(.{ .term = .tmux, .term_program = null, .xtversion = "tmux 3.7c", .name = "tmux" });
}

test "e2e: iTerm2 (TERM_PROGRAM y XTVERSION), lo mismo" {
    if (!supports_pty) return error.SkipZigTest;
    try runCase(.{ .term = .iterm2, .term_program = "iTerm.app", .xtversion = "iTerm2 3.6.0", .name = "iTerm2" });
}
