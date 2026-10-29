//! CONTRATO integration:fix-terminal-salida — auditoría, lote terminal-salida.
//!
//! Las mismas piezas que usa el binario, juntas y con efectos reales:
//! ThriftyApp con su wire capturado (frame_sink), bash local, PTY real con
//! TerminalState en raw, procesos de procrun y el motor VT de fx (Grid) para
//! leer lo que el terminal mostraría. Cada test nombra su cluster.
const std = @import("std");
const builtin = @import("builtin");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const app_mod = tui.app;
const testing = std.testing;

const exit_guard = tui.exit_guard;

const supports_pty = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const c = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
    extern "c" fn tcgetattr(fd: c_int, termios_p: *std.posix.termios) c_int;
    extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
};

const o_rdwr: c_int = 0x2;

const tiocswinsz: c_int = switch (builtin.target.os.tag) {
    .macos => @bitCast(@as(u32, 0x80087467)),
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => 0,
};

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

/// PTY real (master + esclavo sin terminal controladora) de rows x cols.
const Pty = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,

    fn open(rows: u16, cols: u16) !Pty {
        const master = c.posix_openpt(o_rdwr);
        if (master < 0) return error.OpenptFailed;
        if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.GrantptFailed;
        const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        var ws: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        _ = std.c.ioctl(master, tiocswinsz, &ws);
        return .{ .master = master, .slave = slave };
    }

    fn close(self: Pty, threaded: *std.Io.Threaded) void {
        closeFd(threaded, self.slave);
        closeFd(threaded, self.master);
    }

    /// Lo que ya está en el master (sin bloquear más de 50 ms por lectura).
    fn drainNow(self: Pty, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        while (true) {
            var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, 50) catch return;
            if (n == 0) return;
            var buf: [8192]u8 = undefined;
            const got = std.posix.read(self.master, &buf) catch return;
            if (got == 0) return;
            try out.appendSlice(alloc, buf[0..got]);
        }
    }

    fn termios(self: Pty) !std.posix.termios {
        var t: std.posix.termios = undefined;
        if (c.tcgetattr(self.slave, &t) != 0) return error.TcgetattrFailed;
        return t;
    }
};

/// Lector del master en un hilo: sin alguien que lea, el tcsetattr(FLUSH)
/// del esclavo espera a que la salida pendiente se drene y no vuelve.
const MasterReader = struct {
    master: std.posix.fd_t,
    buf: [1 << 18]u8 = undefined,
    len: usize = 0,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *MasterReader) !void {
        self.thread = try std.Thread.spawn(.{}, MasterReader.run, .{self});
    }

    fn run(self: *MasterReader) void {
        while (true) {
            const stopping = self.stop.load(.acquire);
            var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, 20) catch return;
            if (n > 0 and self.len < self.buf.len) {
                const got = std.posix.read(self.master, self.buf[self.len..]) catch return;
                self.len += got;
                continue;
            }
            if (stopping) return;
        }
    }

    /// Para el hilo (tras drenar lo pendiente) y devuelve todo lo leído.
    fn finish(self: *MasterReader) []const u8 {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        return self.buf[0..self.len];
    }
};

fn writeFd(fd: std.posix.fd_t, bytes: []const u8) void {
    _ = c.write(fd, bytes.ptr, bytes.len);
}

/// Wire acumulado de un ThriftyApp (lo que el binario escribe al terminal).
const WireSink = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *WireSink = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(self.alloc, bytes) catch {};
    }

    fn frameSink(self: *WireSink) app_mod.FrameSink {
        return .{ .ctx = self, .write = WireSink.write };
    }
};

fn toolcallReply(alloc: std.mem.Allocator, cmd: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    try function.put(alloc, "arguments", .{ .string = try std.fmt.allocPrint(alloc, "{{\"command\":\"{s}\"}}", .{cmd}) });
    var call: std.json.ObjectMap = .empty;
    try call.put(alloc, "id", .{ .string = "call_1" });
    try call.put(alloc, "type", .{ .string = "function" });
    try call.put(alloc, "function", .{ .object = function });
    var calls = std.json.Array.init(alloc);
    try calls.append(.{ .object = call });
    var act: std.json.ObjectMap = .empty;
    try act.put(alloc, "command", .{ .string = cmd });
    try act.put(alloc, "tool_call_id", .{ .string = "call_1" });
    var actions = std.json.Array.init(alloc);
    try actions.append(.{ .object = act });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "tool_calls", .{ .array = calls });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

fn finalReply(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = text });
    return .{ .object = m };
}

fn commitOnce(app: *app_mod.ThriftyApp) !void {
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
}

fn submit(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

fn gridOf(alloc: std.mem.Allocator, wire: []const u8, cols: u16, rows: u16) !tui.vt.Grid {
    var grid = try tui.vt.Grid.init(alloc, cols, rows);
    try grid.feed(wire);
    return grid;
}

/// Texto de una fila sin los blancos del final (memoria del allocator del Grid).
fn rowText(grid: tui.vt.Grid, row: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try grid.rowTextTrimmed(row, &out);
    return out.items;
}

// ---------- autowrap-apagado-al-salir ----------

test "autowrap-apagado-al-salir: turno real, salida inline y el terminal queda con autowrap" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var sink = WireSink{ .alloc = alloc };
    try sink.bytes.appendSlice(alloc, tui.terminal.interactive_mode_enable_sequence);
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 12,
        .cols = 40,
        .start_row = 1,
        .reply_values = &.{
            try toolcallReply(alloc, "echo hola"),
            try finalReply(alloc, "listo"),
        },
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{}) },
        .frame_sink = sink.frameSink(),
    });
    defer app.deinit();
    try commitOnce(app);
    try submit(app, "revisa");
    try commitOnce(app);
    // El cuerpo del turno abre y cierra el autowrap (?7h … ?7l).
    try testing.expect(std.mem.indexOf(u8, sink.bytes.items, "\x1b[?7h") != null);

    // El epílogo del binario: borrar la franja y restaurar.
    app.prepareInlineExit();
    try sink.bytes.appendSlice(alloc, exit_guard.inline_exit_full_restore);
    const wire = sink.bytes.items;
    const last_on = std.mem.lastIndexOf(u8, wire, "\x1b[?7h").?;
    const last_off = std.mem.lastIndexOf(u8, wire, "\x1b[?7l").?;
    try testing.expect(last_on > last_off);

    var grid = try gridOf(alloc, wire, 40, 12);
    defer grid.deinit();
    try testing.expect(grid.autowrap);
    try testing.expect(grid.cursor_visible);
    // La franja propia quedó borrada: el shell retoma en filas limpias.
    var row = app.inlineOwnedTopForTesting();
    while (row <= 12) : (row += 1) {
        try testing.expectEqualStrings("", try rowText(grid, row));
    }
}

// ---------- arranque-error-sin-restaurar ----------

/// El patrón del binario: raw mode con su defer, modos armados y un
/// errdefer con la restauración; luego algo del arranque falla.
fn armedStartupFails(state: *tui.shell_runtime.TerminalState, out_fd: std.posix.fd_t) !void {
    try state.enableRawMode();
    defer state.disableRawMode();
    writeFd(out_fd, tui.terminal.interactive_mode_enable_sequence);
    errdefer writeFd(out_fd, exit_guard.startup_abort_restore);
    return error.Injected;
}

test "arranque-error-sin-restaurar: un fallo con el terminal armado lo devuelve entero" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const pty = try Pty.open(10, 40);
    defer pty.close(&threaded);

    var state: tui.shell_runtime.TerminalState = .{ .stdin_fd = pty.slave };
    try state.captureOriginalTermios();
    const original = state.original_termios;
    const reader = try alloc.create(MasterReader);
    reader.* = .{ .master = pty.master };
    try reader.start();
    try testing.expectError(error.Injected, armedStartupFails(&state, pty.slave));
    const wire_bytes = reader.finish();
    var wire: std.ArrayList(u8) = .empty;
    try wire.appendSlice(alloc, wire_bytes);
    // Lo último que vio el terminal es la restauración (el esclavo traduce
    // el \n final a \r\n): ningún modo del arranque queda vivo.
    try testing.expect(std.mem.indexOf(u8, wire.items, exit_guard.inline_exit_full_restore) != null);
    try testing.expect(std.mem.lastIndexOf(u8, wire.items, "\x1b[?7h").? >
        std.mem.lastIndexOf(u8, wire.items, "\x1b[?7l").?);
    var grid = try gridOf(alloc, wire.items, 40, 10);
    defer grid.deinit();
    try testing.expect(grid.autowrap);
    try testing.expect(grid.cursor_visible);
    // Y el termios vuelve al original (el defer corre después del errdefer).
    const after = try pty.termios();
    try testing.expectEqual(original.lflag.ICANON, after.lflag.ICANON);
    try testing.expectEqual(original.lflag.ECHO, after.lflag.ECHO);
    try testing.expectEqual(original.lflag.ISIG, after.lflag.ISIG);
    try testing.expectEqual(original.iflag.ICRNL, after.iflag.ICRNL);
}

// ---------- sonda-cpr-fallback ----------

/// `out` de la sonda sobre un fd (el CliIo del binario escribe a fd 1).
const FdOut = struct {
    fd: std.posix.fd_t,
    pub fn write(self: FdOut, bytes: []const u8) void {
        writeFd(self.fd, bytes);
    }
};

/// Primer frame del welcome con el robot sembrado en `start_row`, leído por
/// el Grid tras el borrado de arranque del binario.
fn welcomeGrid(alloc: std.mem.Allocator, start_row: u16, sink: *WireSink) !struct { grid: tui.vt.Grid, top: u16 } {
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 20,
        .cols = 80,
        .start_row = start_row,
        .welcome_art = true,
        .model_label = "openai/fake",
        .model_name = "openai/fake",
        .cwd = "/tmp/proyecto",
        .frame_sink = sink.frameSink(),
    });
    defer app.deinit();
    try commitOnce(app);
    var wire: std.ArrayList(u8) = .empty;
    try wire.appendSlice(alloc, "\x1b[H\x1b[2J");
    try wire.appendSlice(alloc, sink.bytes.items);
    return .{ .grid = try gridOf(alloc, wire.items, 80, 20), .top = app.inlineOwnedTopForTesting() };
}

fn gridHas(grid: tui.vt.Grid, needle: []const u8) !bool {
    var row: u16 = 1;
    while (row <= grid.rows) : (row += 1) {
        if (std.mem.indexOf(u8, try rowText(grid, row), needle) != null) return true;
    }
    return false;
}

test "sonda-cpr-fallback: un terminal mudo arranca en la fila 1 con el header entero" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const pty = try Pty.open(20, 80);
    defer pty.close(&threaded);

    // La sonda sobre un PTY que nadie contesta: respaldo.
    var state: tui.shell_runtime.TerminalState = .{ .stdin_fd = pty.slave };
    try state.captureOriginalTermios();
    try state.enableRawMode();
    const seed = tui.startup_probe.probeLiveRow(FdOut{ .fd = pty.slave }, pty.slave, tui.startup_probe.fallback_row_after_clear);
    var query: std.ArrayList(u8) = .empty;
    try pty.drainNow(alloc, &query);
    state.disableRawMode();
    try testing.expect(!seed.answered);
    try testing.expect(std.mem.indexOf(u8, query.items, "\x1b[6n") != null);

    var sink = WireSink{ .alloc = alloc };
    const seeded = try welcomeGrid(alloc, seed.row, &sink);
    var grid = seeded.grid;
    defer grid.deinit();
    try testing.expect(try gridHas(grid, "hrifty"));
    try testing.expect(try gridHas(grid, "openai/fake"));
    try testing.expect(try gridHas(grid, "Run /help"));
    // Sin asiento al fondo: la franja sigue bajo el header.
    try testing.expect(std.mem.indexOf(u8, sink.bytes.items, "\x1b[20;1H\n") == null);
    try testing.expect(seeded.top < 10);

    // Control: el respaldo viejo (última fila) perdía el título.
    var old_sink = WireSink{ .alloc = alloc };
    const old = try welcomeGrid(alloc, 20, &old_sink);
    var old_grid = old.grid;
    defer old_grid.deinit();
    try testing.expect(!try gridHas(old_grid, "hrifty"));
}

// ---------- arranque-borra-scrollback ----------

const MemOut = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    pub fn write(self: *MemOut, data: []const u8) void {
        self.bytes.appendSlice(self.alloc, data) catch {};
    }
};

test "arranque-borra-scrollback: lo del shell sube al scrollback y el welcome queda arriba" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Lo que el shell dejó en pantalla; el cursor queda en la fila 4.
    var grid = try gridOf(alloc, "uno\r\ndos\r\ntres\r\n", 40, 10);
    defer grid.deinit();
    try testing.expectEqual(@as(u16, 4), grid.cursor_row);

    var push = MemOut{ .alloc = alloc };
    tui.startup_probe.writeLaunchScrollbackPush(&push, 10, grid.cursor_row);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, push.bytes.items, "\n"));
    try testing.expect(std.mem.indexOf(u8, push.bytes.items, "\x1b[2J") == null);
    try testing.expect(std.mem.indexOf(u8, push.bytes.items, "\x1b[3J") == null);
    try grid.feed(push.bytes.items);

    // Primer frame del app sembrado en la fila 1, como el binario.
    var sink = WireSink{ .alloc = alloc };
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 10,
        .cols = 40,
        .start_row = tui.startup_probe.fallback_row_after_clear,
        .welcome_art = true,
        .model_label = "openai/fake",
        .model_name = "openai/fake",
        .cwd = "/tmp/proyecto",
        .frame_sink = sink.frameSink(),
    });
    defer app.deinit();
    try commitOnce(app);
    try grid.feed(sink.bytes.items);

    // El header del welcome arriba; lo del shell ya no está en pantalla
    // (subió al scrollback, que el Grid no modela).
    var header_row: ?u16 = null;
    var row: u16 = 1;
    while (row <= 10) : (row += 1) {
        const text = try rowText(grid, row);
        if (header_row == null and std.mem.indexOf(u8, text, "hrifty") != null) header_row = row;
        for ([_][]const u8{ "uno", "dos", "tres" }) |gone| {
            try testing.expect(std.mem.indexOf(u8, text, gone) == null);
        }
    }
    try testing.expect(header_row != null and header_row.? <= 4);
    try testing.expect((try rowText(grid, 1)).len > 0);
}

// ---------- senales-sin-limpieza ----------

/// frame_sink que escribe al esclavo del PTY, como el FrameWriter del binario.
const SlaveSink = struct {
    fd: std.posix.fd_t,
    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *SlaveSink = @ptrCast(@alignCast(ctx));
        if (exit_guard.frozen()) return;
        writeFd(self.fd, bytes);
    }
};

/// Un comando real de procrun corriendo en su propio hilo.
const SessionRun = struct {
    cmd: []const u8,
    took_ms: i64 = 0,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *SessionRun) void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const envp = [_]?[*:0]const u8{ "PATH=/usr/bin:/bin", null };
        const t0 = app_mod.ThriftyApp.nowMillisForTesting();
        _ = miniswe.procrun.runSessionAbortable(arena.allocator(), &.{ "/bin/sh", "-c", self.cmd }, "", &envp, 60, true, null) catch {};
        self.took_ms = app_mod.ThriftyApp.nowMillisForTesting() - t0;
        self.done.store(true, .release);
    }
};

fn fileExists(path: []const u8) bool {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    std.Io.Dir.cwd().access(threaded.io(), path, .{}) catch return false;
    return true;
}

fn sleepMs(ms: u64) void {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    std.Io.sleep(threaded.io(), std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// Sesión armada sobre un PTY como la deja el binario: raw, modos, guardia
/// y una franja pintada; con un comando de procrun en curso.
const ArmedSession = struct {
    pty: Pty,
    state: tui.shell_runtime.TerminalState,
    reader: *MasterReader,
    sink: *SlaveSink,
    app: *app_mod.ThriftyApp,
    job: *SessionRun,
    thread: std.Thread,
    out_path: []const u8,

    fn open(alloc: std.mem.Allocator, rows: u16, cols: u16, cmd: []const u8) !ArmedSession {
        exit_guard.resetForTesting();
        const pty = try Pty.open(rows, cols);
        var state: tui.shell_runtime.TerminalState = .{ .stdin_fd = pty.slave };
        try state.captureOriginalTermios();
        exit_guard.armTermios(pty.slave, state.original_termios);
        try state.enableRawMode();
        exit_guard.noteRawMode(true);
        const reader = try alloc.create(MasterReader);
        reader.* = .{ .master = pty.master };
        try reader.start();
        writeFd(pty.slave, tui.terminal.interactive_mode_enable_sequence);
        exit_guard.armModes(pty.slave);

        const sink = try alloc.create(SlaveSink);
        sink.* = .{ .fd = pty.slave };
        const app = try app_mod.ThriftyApp.init(alloc, .{
            .rows = rows,
            .cols = cols,
            .start_row = 1,
            .welcome_art = true,
            .model_label = "openai/fake",
            .cwd = "/tmp/proyecto",
            .frame_sink = .{ .ctx = sink, .write = SlaveSink.write },
        });
        try commitOnce(app);

        const job = try alloc.create(SessionRun);
        job.* = .{ .cmd = cmd };
        const thread = try std.Thread.spawn(.{}, SessionRun.run, .{job});
        var spins: usize = 0;
        while (miniswe.procrun.liveGroupCount() == 0 and spins < 400) : (spins += 1) sleepMs(5);
        if (miniswe.procrun.liveGroupCount() != 1) return error.CommandNotRunning;
        const out_path = try alloc.dupe(u8, miniswe.procrun.firstLiveGroupPathForTesting().?);
        return .{
            .pty = pty,
            .state = state,
            .reader = reader,
            .sink = sink,
            .app = app,
            .job = job,
            .thread = thread,
            .out_path = out_path,
        };
    }

    /// Junta el hilo del comando, para el lector y cierra todo.
    fn close(self: *ArmedSession, threaded: *std.Io.Threaded) []const u8 {
        self.thread.join();
        const wire = self.reader.finish();
        self.state.raw_enabled = false;
        self.app.deinit();
        exit_guard.resetForTesting();
        self.pty.close(threaded);
        return wire;
    }
};

test "senales-sin-limpieza: la restauración anormal borra la franja, repone el tty y mata el comando" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.process.currentPathAlloc(threaded.io(), alloc);
    const marker = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}/marker", .{ repo, tmp.sub_path[0..] });

    var session = try ArmedSession.open(alloc, 20, 60, try std.fmt.allocPrint(alloc, "sleep 3; echo vivo > '{s}'", .{marker}));
    const top = session.app.inlineOwnedTopForTesting();
    try testing.expect(top > 1);
    const original = session.state.original_termios;

    // Lo que hace el handler de TERM/HUP/INT antes de re-levantar la señal.
    exit_guard.restoreAbnormal();
    const after = try session.pty.termios();
    const wire = session.close(&threaded);

    try testing.expect(session.job.took_ms < 2000);
    try testing.expectEqual(@as(usize, 0), miniswe.procrun.liveGroupCount());
    try testing.expect(!fileExists(session.out_path));
    var head: [24]u8 = undefined;
    const erase = try std.fmt.bufPrint(&head, "\x1b[{d};1H\x1b[0J", .{top});
    const at = std.mem.lastIndexOf(u8, wire, erase) orelse return error.BandNotErased;
    try testing.expect(std.mem.indexOf(u8, wire[at..], exit_guard.inline_exit_full_restore) != null);

    var grid = try gridOf(alloc, wire, 60, 20);
    defer grid.deinit();
    try testing.expect(grid.autowrap);
    try testing.expect(grid.cursor_visible);
    var row = top;
    while (row <= 20) : (row += 1) try testing.expectEqualStrings("", try rowText(grid, row));
    try testing.expect(try gridHas(grid, "hrifty"));

    try testing.expect(after.lflag.ICANON);
    try testing.expect(after.lflag.ECHO);
    try testing.expect(after.lflag.ISIG);
    try testing.expectEqual(original.iflag.ICRNL, after.iflag.ICRNL);

    sleepMs(3500);
    try testing.expect(!fileExists(marker));
}
