//! CONTRATO e2e:fix-terminal-salida — auditoría, lote terminal-salida.
//!
//! `zig-out/bin/mini-tui` en una PTY (y, cuando hace falta un turno, contra
//! un servidor falso en 20000-20039): cómo arranca y cómo devuelve el
//! terminal al salir, al fallar, al recibir una señal o al caerse. Lo que el
//! usuario vería se lee alimentando el wire capturado al motor VT de fx
//! (Grid) y el estado del tty con tcgetattr sobre el esclavo. Cada test
//! nombra su cluster.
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
    extern "c" fn tcgetattr(fd: c_int, termios_p: *std.posix.termios) c_int;
};

const o_rdwr: c_int = 0x2;

const tiocswinsz: c_int = switch (builtin.target.os.tag) {
    .macos => @bitCast(@as(u32, 0x80087467)),
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => 0,
};

/// Servidor guionado por el último mensaje del usuario: «ECO» pide un paso
/// corto, «MARCADOR» uno que tarda 3 s y deja `marker` en el cwd; el resto
/// (y lo que sigue a un resultado de herramienta) cierra el turno.
const SERVER_SCRIPT =
    \\import http.server, json, sys
    \\port = int(sys.argv[1])
    \\def call(cmd, desc):
    \\    return {"role": "assistant", "content": None, "tool_calls": [
    \\        {"id": "c1", "type": "function",
    \\         "function": {"name": "bash", "arguments": json.dumps({"command": cmd, "description": desc})}}]}
    \\class H(http.server.BaseHTTPRequestHandler):
    \\    def log_message(self, *a): pass
    \\    def do_GET(self):
    \\        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    \\    def do_POST(self):
    \\        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
    \\        last = body["messages"][-1]
    \\        text = last.get("content") if isinstance(last.get("content"), str) else json.dumps(last.get("content"))
    \\        finish = "tool_calls"
    \\        if last.get("role") == "user" and "MARCADOR" in text:
    \\            msg = call("sleep 3; echo vivo > marker", "Esperando-marcador")
    \\        elif last.get("role") == "user" and "ECO" in text:
    \\            msg = call("echo sal''ida-tool", "Eco de prueba")
    \\        else:
    \\            msg, finish = {"role": "assistant", "content": "listo-final"}, "stop"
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

fn sleepMs(io: std.Io, ms: i64) void {
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(ms), .awake) catch {};
}

const Opts = struct {
    rows: u16 = 40,
    cols: u16 = 110,
    /// Puerto del servidor falso; null = sin servidor (no hay turnos).
    port: ?u16 = null,
    /// Respuesta a la sonda CPR del arranque; null = el terminal no contesta.
    probe_reply: ?[]const u8 = null,
    silent: bool = true,
    search_tool: []const u8 = "bash",
    /// PATH del hijo (default: el sintético de helpers.processEnv).
    path: ?[]const u8 = null,
    args: []const []const u8 = &.{ "--model", "openai/fake" },
    config: []const u8 = CONFIG,
    extra_env: []const [2][]const u8 = &.{},
};

/// El binario en una PTY: wire capturado, sonda opcional y espera de salida.
const Tui = struct {
    alloc: std.mem.Allocator,
    threaded: *std.Io.Threaded,
    io: std.Io,
    dir: []const u8,
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
    child: std.process.Child,
    server: ?std.process.Child,
    rows: u16,
    cols: u16,
    captured: std.ArrayList(u8) = .empty,
    probe_reply: ?[]const u8,
    probe_answered: bool = false,
    exited: bool = false,
    status: c_int = 0,

    fn start(alloc: std.mem.Allocator, threaded: *std.Io.Threaded, tmp: *std.testing.TmpDir, opts: Opts) !*Tui {
        const io = threaded.io();
        const repo = try std.process.currentPathAlloc(io, alloc);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}", .{ repo, tmp.sub_path[0..] });
        try helpers.writeFile(alloc, try std.fmt.allocPrint(alloc, "{s}/mini.yaml", .{dir}), opts.config);

        var server: ?std.process.Child = null;
        var base: []const u8 = "http://127.0.0.1:9";
        if (opts.port) |port| {
            const script = try std.fmt.allocPrint(alloc, "{s}/srv_terminal.py", .{dir});
            try helpers.writeFile(alloc, script, SERVER_SCRIPT);
            server = try std.process.spawn(io, .{
                .argv = &.{ "python3", script, try std.fmt.allocPrint(alloc, "{d}", .{port}) },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            });
            errdefer server.?.kill(io);
            base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
            var ready = false;
            var tries: usize = 0;
            while (tries < 200 and !ready) : (tries += 1) {
                if (miniswe.httpclient.get(alloc, try std.fmt.allocPrint(alloc, "{s}/ok", .{base}), .{})) |r| {
                    ready = r.status == 200;
                } else |_| sleepMs(io, 50);
            }
            if (!ready) return error.ServerNotReady;
        }
        errdefer if (server) |*s| s.kill(io);

        const master = c.posix_openpt(o_rdwr);
        try std.testing.expect(master >= 0);
        errdefer closeFd(threaded, master);
        try std.testing.expectEqual(@as(c_int, 0), c.grantpt(master));
        try std.testing.expectEqual(@as(c_int, 0), c.unlockpt(master));
        const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        errdefer closeFd(threaded, slave);
        var ws: std.posix.winsize = .{ .row = opts.rows, .col = opts.cols, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(master, tiocswinsz, &ws);

        var env = try helpers.processEnv(alloc);
        if (opts.path) |p| try env.put("PATH", p);
        try env.put("HOME", dir);
        try env.put("MSWEA_CONFIG_DIR", dir);
        try env.put("MSWEA_GLOBAL_CONFIG_DIR", dir);
        if (opts.silent) try env.put("MSWEA_SILENT_STARTUP", "1");
        try env.put("MSWEA_CONFIGURED", "true");
        try env.put("MSWEA_SEARCH_TOOL", opts.search_tool);
        try env.put("OPENAI_API_KEY", "fake-key");
        try env.put("OPENAI_API_BASE", base);
        for (opts.extra_env) |kv| try env.put(kv[0], kv[1]);

        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/mini-tui", .{repo}));
        try argv.appendSlice(alloc, opts.args);
        const slave_file = std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } };
        const child = try std.process.spawn(io, .{
            .argv = argv.items,
            .environ_map = &env,
            .cwd = .{ .path = dir },
            .stdin = .{ .file = slave_file },
            .stdout = .{ .file = slave_file },
            .stderr = .{ .file = slave_file },
        });

        const self = try alloc.create(Tui);
        self.* = .{
            .alloc = alloc,
            .threaded = threaded,
            .io = io,
            .dir = dir,
            .master = master,
            .slave = slave,
            .child = child,
            .server = server,
            .rows = opts.rows,
            .cols = opts.cols,
            .probe_reply = opts.probe_reply,
        };
        return self;
    }

    fn deinit(self: *Tui) void {
        if (!self.exited) {
            if (self.child.id) |id| std.posix.kill(id, .KILL) catch {};
            self.child.kill(self.io);
        }
        if (self.server) |*s| s.kill(self.io);
        closeFd(self.threaded, self.slave);
        closeFd(self.threaded, self.master);
    }

    fn pid(self: *Tui) std.posix.pid_t {
        return self.child.id.?;
    }

    /// Lee lo que haya en el master (hasta `wait_ms`) y contesta la sonda
    /// CPR si el test lo pidió.
    fn pump(self: *Tui, wait_ms: i32) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&fds, wait_ms) catch return;
        if (n > 0) {
            var buf: [65536]u8 = undefined;
            const got = std.posix.read(self.master, &buf) catch 0;
            if (got > 0) try self.captured.appendSlice(self.alloc, buf[0..got]);
        }
        if (self.probe_reply) |reply| {
            if (!self.probe_answered and std.mem.indexOf(u8, self.captured.items, "\x1b[6n") != null) {
                self.probe_answered = true;
                _ = c.write(self.master, reply.ptr, reply.len);
            }
        }
    }

    fn pumpFor(self: *Tui, ms: i64) !void {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < ms) try self.pump(20);
    }

    fn waitFor(self: *Tui, marker: []const u8) !void {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < 30_000) {
            if (std.mem.indexOf(u8, self.captured.items, marker) != null) return;
            if (std.mem.indexOf(u8, self.captured.items, "panic:") != null) break;
            try self.pump(50);
        }
        const tail = self.captured.items[self.captured.items.len -| 4000..];
        std.debug.print("\n--- nunca apareció «{s}»; final del wire:\n{s}\n", .{ marker, tail });
        return error.MarkerNotShown;
    }

    fn send(self: *Tui, bytes: []const u8) void {
        _ = c.write(self.master, bytes.ptr, bytes.len);
    }

    /// Espera a que el hijo termine (status crudo de waitpid) y drena el wire.
    fn waitExit(self: *Tui, timeout_ms: i64) !c_int {
        const started = nowMs(self.io);
        while (nowMs(self.io) - started < timeout_ms) {
            try self.pump(20);
            if (std.c.waitpid(self.pid(), &self.status, 1) == self.pid()) {
                self.exited = true;
                break;
            }
        }
        if (!self.exited) {
            const tail = self.captured.items[self.captured.items.len -| 4000..];
            std.debug.print("\n--- el binario no salió; final del wire:\n{s}\n", .{tail});
            return error.DidNotExit;
        }
        var spins: usize = 0;
        while (spins < 10) : (spins += 1) try self.pump(20);
        return self.status;
    }

    fn termios(self: *Tui) !std.posix.termios {
        var t: std.posix.termios = undefined;
        if (c.tcgetattr(self.slave, &t) != 0) return error.TcgetattrFailed;
        return t;
    }

    fn grid(self: *Tui) !miniswe.tui.vt.Grid {
        var g = try miniswe.tui.vt.Grid.init(self.alloc, self.cols, self.rows);
        try g.feed(self.captured.items);
        return g;
    }

    fn markerPath(self: *Tui) ![]const u8 {
        return std.fmt.allocPrint(self.alloc, "{s}/marker", .{self.dir});
    }
};

fn exitCode(status: c_int) c_int {
    return (status >> 8) & 0xff;
}

fn termSignal(status: c_int) c_int {
    return status & 0x7f;
}

/// El tty quedó en modo cocido: lo que el raw de la TUI apaga, encendido.
fn expectCookedTty(t: std.posix.termios) !void {
    try std.testing.expect(t.lflag.ICANON);
    try std.testing.expect(t.lflag.ECHO);
    try std.testing.expect(t.lflag.ISIG);
    try std.testing.expect(t.iflag.ICRNL);
}

/// Lo que la salida tiene que revertir, en `wire`: teclado kitty,
/// bracketed paste, modifyOtherKeys y el autowrap después del último ?7l.
fn expectRestoredModes(wire: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, wire, "\x1b[<u") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\x1b[?2004l") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\x1b[>4;0m") != null);
    const on = std.mem.lastIndexOf(u8, wire, "\x1b[?7h") orelse return error.NoAutowrapRestore;
    if (std.mem.lastIndexOf(u8, wire, "\x1b[?7l")) |off| try std.testing.expect(on > off);
}

/// Primera fila del Grid que contiene `needle`.
fn gridRowContaining(g: miniswe.tui.vt.Grid, needle: []const u8) !?u16 {
    var row: u16 = 1;
    while (row <= g.rows) : (row += 1) {
        var out: std.ArrayList(u8) = .empty;
        try g.rowText(row, &out);
        if (std.mem.indexOf(u8, out.items, needle) != null) return row;
    }
    return null;
}

// ---------- autowrap-apagado-al-salir ----------

test "autowrap-apagado-al-salir: /quit tras un turno devuelve el autowrap y el cursor" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const t = try Tui.start(alloc, &threaded, &tmp, .{ .port = 20000 });
    defer t.deinit();
    try t.waitFor("Run /help for commands");
    t.send("ECO revisa\r");
    try t.waitFor("listo-final");
    t.send("/quit");
    try t.pumpFor(300);
    t.send("\r");
    const status = try t.waitExit(15_000);
    try std.testing.expectEqual(@as(c_int, 0), status);
    try expectRestoredModes(t.captured.items);
    try std.testing.expect(std.mem.indexOf(u8, t.captured.items, "guardada · para seguir") != null);
    var g = try t.grid();
    defer g.deinit();
    try std.testing.expect(g.autowrap);
    try std.testing.expect(g.cursor_visible);
}

test "autowrap-apagado-al-salir: Ctrl+C en reposo también devuelve el autowrap" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const t = try Tui.start(alloc, &threaded, &tmp, .{});
    defer t.deinit();
    try t.waitFor("Run /help for commands");
    t.send("\x03");
    const status = try t.waitExit(15_000);
    try std.testing.expectEqual(@as(c_int, 0), status);
    try expectRestoredModes(t.captured.items);
    var g = try t.grid();
    defer g.deinit();
    try std.testing.expect(g.autowrap);
    try std.testing.expect(g.cursor_visible);
}

// ---------- arranque-error-sin-restaurar ----------

/// El binario falla al arrancar: exit 1, «Error» a la vista y ningún modo
/// del terminal armado (ni borrado de scrollback) antes del error.
fn expectCleanStartupError(opts: Opts) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const t = try Tui.start(alloc, &threaded, &tmp, opts);
    defer t.deinit();
    const status = try t.waitExit(15_000);
    try std.testing.expectEqual(@as(c_int, 0), termSignal(status));
    try std.testing.expectEqual(@as(c_int, 1), exitCode(status));
    const wire = t.captured.items;
    try std.testing.expect(std.mem.indexOf(u8, wire, "Error") != null);
    for ([_][]const u8{ "\x1b[>1u", "\x1b[?2004h", "\x1b[?7l", "\x1b[3J" }) |armed| {
        if (std.mem.indexOf(u8, wire, armed) != null) {
            std.debug.print("\n--- el arranque fallido armó «{s}»; wire:\n{s}\n", .{ armed[1..], wire });
            return error.TerminalArmedBeforeError;
        }
    }
    const tty = try t.termios();
    try std.testing.expect(tty.lflag.ICANON);
    try std.testing.expect(tty.lflag.ECHO);
}

test "arranque-error-sin-restaurar: un mini.yaml roto sale sin armar el terminal" {
    if (!supports_pty) return error.SkipZigTest;
    try expectCleanStartupError(.{ .config = "agent: [\n" });
}

test "arranque-error-sin-restaurar: sin modelo resoluble sale sin armar el terminal" {
    if (!supports_pty) return error.SkipZigTest;
    // Sin -m, sin model_name en el yaml y sin MSWEA_MODEL_NAME en el entorno.
    try expectCleanStartupError(.{ .args = &.{} });
}

test "arranque-error-sin-restaurar: una plantilla rota sale sin armar el terminal" {
    if (!supports_pty) return error.SkipZigTest;
    try expectCleanStartupError(.{ .config =
        \\agent:
        \\  system_template: "You are a helpful assistant."
        \\  tui_system_template: "hola {{ cwd "
        \\model:
        \\  cost_tracking: ignore_errors
    });
}

// ---------- sonda-cpr-fallback ----------

test "sonda-cpr-fallback: con un terminal que no contesta la sonda el header queda entero" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // El harness nunca contesta el DSR 6n (SSH lento, consola sin CPR).
    const t = try Tui.start(alloc, &threaded, &tmp, .{ .rows = 24, .cols = 100 });
    defer t.deinit();
    try t.waitFor("Run /help for commands");
    try t.pumpFor(200);
    var g = try t.grid();
    defer g.deinit();
    // Título («𝒕hrifty vX») y la fila del modelo siguen en pantalla.
    try std.testing.expect(try gridRowContaining(g, "hrifty") != null);
    try std.testing.expect(try gridRowContaining(g, "openai/fake") != null);
    t.send("\x03");
    _ = try t.waitExit(15_000);
}

// ---------- arranque-borra-scrollback ----------

/// Bytes entre el CUP a la última fila y el `\x1b[H\x1b[J` del empuje de
/// arranque (el esclavo traduce cada `\n` a `\r\n`).
fn launchPush(wire: []const u8, rows: u16, buf: []u8) ![]const u8 {
    const cup = try std.fmt.bufPrint(buf, "\x1b[{d};1H", .{rows});
    const at = std.mem.indexOf(u8, wire, cup) orelse return error.NoLaunchPush;
    const end = std.mem.indexOfPos(u8, wire, at, "\x1b[H\x1b[J") orelse return error.NoLaunchPush;
    return wire[at + cup.len .. end];
}

fn startupScrollbackScenario(opts: Opts, expected_push: usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const t = try Tui.start(alloc, &threaded, &tmp, opts);
    defer t.deinit();
    try t.waitFor("Run /help for commands");
    try t.pumpFor(200);
    const wire = t.captured.items;
    const ready = std.mem.indexOf(u8, wire, "Run /help").?;
    // Nada del arranque borra pantalla ni scrollback.
    try std.testing.expect(std.mem.indexOf(u8, wire[0..ready], "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, wire[0..ready], "\x1b[3J") == null);
    var buf: [24]u8 = undefined;
    const push = try launchPush(wire, opts.rows, &buf);
    try std.testing.expectEqual(expected_push, std.mem.count(u8, push, "\n"));
    try std.testing.expectEqual(push.len, std.mem.count(u8, push, "\r\n") * 2);
    // El welcome sigue arriba.
    var g = try t.grid();
    defer g.deinit();
    const title = (try gridRowContaining(g, "hrifty")) orelse return error.NoTitle;
    try std.testing.expect(title <= 4);
    t.send("\x03");
    _ = try t.waitExit(15_000);
}

test "arranque-borra-scrollback: con sonda contestada se empujan las filas del shell" {
    if (!supports_pty) return error.SkipZigTest;
    // El shell dejó el cursor en la fila 7: 6 filas suben al scrollback.
    try startupScrollbackScenario(.{ .probe_reply = "\x1b[7;1R\x1b[7;2R" }, 6);
}

test "arranque-borra-scrollback: sin respuesta se empuja la pantalla entera" {
    if (!supports_pty) return error.SkipZigTest;
    try startupScrollbackScenario(.{}, 40);
}

test "arranque-borra-scrollback: el banner del arranque queda en el scrollback" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const t = try Tui.start(alloc, &threaded, &tmp, .{ .silent = false });
    defer t.deinit();
    try t.waitFor("Run /help for commands");
    const wire = t.captured.items;
    const banner = std.mem.indexOf(u8, wire, "This is mini-swe-agent version") orelse return error.NoBanner;
    var buf: [24]u8 = undefined;
    const push = try launchPush(wire, 40, &buf);
    try std.testing.expect(banner < @intFromPtr(push.ptr) - @intFromPtr(wire.ptr));
    try std.testing.expect(std.mem.indexOf(u8, wire, "\x1b[3J") == null);
    t.send("\x03");
    _ = try t.waitExit(15_000);
}
