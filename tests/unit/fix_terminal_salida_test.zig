//! CONTRATO unit:fix-terminal-salida — auditoría, lote terminal-salida.
//!
//! Lo que el terminal recibe al cerrar la sesión (salida normal, error de
//! arranque, señal o crash) y al arrancarla (sonda CPR y empuje al
//! scrollback), probado sobre las piezas de la librería: secuencias de
//! exit_guard, el registro de grupos vivos de procrun, la sonda de
//! startup_probe y el epílogo de session_exit. Cada test nombra su cluster.
const std = @import("std");
const builtin = @import("builtin");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const testing = std.testing;

const exit_guard = tui.exit_guard;
const startup_probe = tui.startup_probe;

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

fn closeFd(threaded: *std.Io.Threaded, fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(threaded.io());
}

/// PTY real con el esclavo en raw (como lo deja el binario antes de sondear).
const RawPty = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
    state: tui.shell_runtime.TerminalState,

    fn open() !RawPty {
        const master = c.posix_openpt(o_rdwr);
        if (master < 0) return error.OpenptFailed;
        if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.GrantptFailed;
        const slave_name = c.ptsname(master) orelse return error.PtsnameFailed;
        const slave = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0);
        var self = RawPty{ .master = master, .slave = slave, .state = .{ .stdin_fd = slave } };
        try self.state.captureOriginalTermios();
        try self.state.enableRawMode();
        return self;
    }

    /// Lee lo que el esclavo escribió (el FLUSH de disableRawMode espera a
    /// que la salida se drene) y cierra todo.
    fn close(self: *RawPty, threaded: *std.Io.Threaded, out: ?*std.ArrayList(u8), alloc: std.mem.Allocator) !void {
        while (true) {
            var fds = [_]std.posix.pollfd{.{ .fd = self.master, .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&fds, 50) catch break;
            if (n == 0) break;
            var buf: [4096]u8 = undefined;
            const got = std.posix.read(self.master, &buf) catch break;
            if (got == 0) break;
            if (out) |o| try o.appendSlice(alloc, buf[0..got]);
        }
        self.state.disableRawMode();
        closeFd(threaded, self.slave);
        closeFd(threaded, self.master);
    }

    fn type_(self: *RawPty, bytes: []const u8) void {
        _ = c.write(self.master, bytes.ptr, bytes.len);
    }
};

/// `out` de la sonda: escribe al esclavo, como el CliIo del binario a fd 1.
const FdOut = struct {
    fd: std.posix.fd_t,
    pub fn write(self: FdOut, bytes: []const u8) void {
        _ = c.write(self.fd, bytes.ptr, bytes.len);
    }
};

/// Grid del motor VT de fx alimentado con `wire` (cols x rows).
fn gridOf(alloc: std.mem.Allocator, wire: []const u8, cols: u16, rows: u16) !tui.vt.Grid {
    var grid = try tui.vt.Grid.init(alloc, cols, rows);
    try grid.feed(wire);
    return grid;
}

// ---------- autowrap-apagado-al-salir ----------

test "autowrap-apagado-al-salir: la restauración completa agrega SGR 0, ?7h y ?25h" {
    try testing.expectEqualStrings(
        tui.terminal.inline_exit_restore_sequence ++ "\x1b[0m\x1b[?7h\x1b[?25h",
        exit_guard.inline_exit_full_restore,
    );
    try testing.expect(std.mem.endsWith(u8, exit_guard.inline_exit_full_restore, "\x1b[?25h"));
    try testing.expect(std.mem.indexOf(u8, exit_guard.inline_exit_full_restore, "?7l") == null);
    try testing.expect(std.mem.indexOf(u8, exit_guard.inline_exit_full_restore, "?25l") == null);
    try testing.expect(std.mem.indexOf(u8, exit_guard.inline_exit_full_restore, "?1049") == null);
}

test "autowrap-apagado-al-salir: tras la sesión el terminal vuelve con autowrap y cursor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Arranque (?7l), un cuerpo que abre y cierra el autowrap como el
    // frame inline, el cursor oculto del último frame y la salida.
    const wire = tui.terminal.interactive_mode_enable_sequence ++
        "x\x1b[?7h..\x1b[?7l\x1b[?25l" ++ exit_guard.inline_exit_full_restore;
    var grid = try gridOf(alloc, wire, 40, 10);
    defer grid.deinit();
    try testing.expect(grid.autowrap);
    try testing.expect(grid.cursor_visible);
    // Control: con la secuencia verbatim de fx sola, el autowrap seguía apagado.
    var old = try gridOf(alloc, tui.terminal.interactive_mode_enable_sequence ++
        "x\x1b[?7h..\x1b[?7l\x1b[?25l" ++ tui.terminal.inline_exit_restore_sequence, 40, 10);
    defer old.deinit();
    try testing.expect(!old.autowrap);
}

// ---------- arranque-error-sin-restaurar ----------

test "arranque-error-sin-restaurar: la restauración de un arranque fallido revierte todos los modos" {
    const seq = exit_guard.startup_abort_restore;
    for ([_][]const u8{ "\x1b[?2004l", "\x1b[<u", "\x1b[>4;0m", "\x1b[?7h", "\x1b[?25h" }) |needle| {
        try testing.expect(std.mem.indexOf(u8, seq, needle) != null);
    }
    // El «Error: …» que sigue cae al principio de su propia fila.
    try testing.expect(std.mem.endsWith(u8, seq, "\r\n"));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var grid = try gridOf(arena.allocator(), tui.terminal.interactive_mode_enable_sequence ++ seq, 40, 10);
    defer grid.deinit();
    try testing.expect(grid.autowrap);
    try testing.expect(grid.cursor_visible);
}

// ---------- sonda-cpr-fallback ----------

test "sonda-cpr-fallback: sin respuesta la sonda vuelve en la fila 1 dentro del presupuesto" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var pty = try RawPty.open();

    const t0 = tui.app.ThriftyApp.nowMillisForTesting();
    const seed = startup_probe.probeLiveRow(FdOut{ .fd = pty.slave }, pty.slave, startup_probe.fallback_row_after_clear);
    const took = tui.app.ThriftyApp.nowMillisForTesting() - t0;
    var wire: std.ArrayList(u8) = .empty;
    try pty.close(&threaded, &wire, alloc);

    try testing.expectEqual(@as(u16, 1), startup_probe.fallback_row_after_clear);
    try testing.expectEqual(@as(u16, 1), seed.row);
    try testing.expect(!seed.answered);
    try testing.expect(took < 400);
    // La consulta DSR 6n sí salió hacia el terminal.
    try testing.expect(std.mem.indexOf(u8, wire.items, "\x1b[6n") != null);
}

test "sonda-cpr-fallback: con respuesta la fila es la del terminal y se marca contestada" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var pty = try RawPty.open();
    // Las dos posiciones de la sonda (columna 1 y 2) de un terminal real.
    pty.type_("\x1b[7;1R\x1b[7;2R");
    const seed = startup_probe.probeLiveRow(FdOut{ .fd = pty.slave }, pty.slave, startup_probe.fallback_row_after_clear);
    try pty.close(&threaded, null, arena.allocator());
    try testing.expectEqual(@as(u16, 7), seed.row);
    try testing.expect(seed.answered);
    try testing.expectEqual(@as(usize, 0), seed.forwarded_len);
}

test "sonda-cpr-fallback: las teclas que llegan antes de la respuesta se devuelven" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var pty = try RawPty.open();
    pty.type_("ab\x1b[7;1R\x1b[7;2R");
    const seed = startup_probe.probeLiveRow(FdOut{ .fd = pty.slave }, pty.slave, startup_probe.fallback_row_after_clear);
    try pty.close(&threaded, null, arena.allocator());
    try testing.expectEqual(@as(u16, 7), seed.row);
    try testing.expect(seed.answered);
    try testing.expectEqualStrings("ab", seed.forwarded[0..seed.forwarded_len]);
}

// ---------- arranque-borra-scrollback ----------

/// Sink en memoria con la interfaz `write` que esperan las piezas del arranque.
const MemOut = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    pub fn write(self: *MemOut, data: []const u8) void {
        self.bytes.appendSlice(self.alloc, data) catch {};
    }
};

test "arranque-borra-scrollback: cuántas filas se empujan según la sonda" {
    try testing.expectEqual(@as(u16, 4), startup_probe.launchPushCount(24, 5));
    try testing.expectEqual(@as(u16, 0), startup_probe.launchPushCount(24, 1));
    try testing.expectEqual(@as(u16, 23), startup_probe.launchPushCount(24, 30));
    // Sin respuesta: la pantalla entera, sin perder nada.
    try testing.expectEqual(@as(u16, 24), startup_probe.launchPushCount(24, null));
}

test "arranque-borra-scrollback: el arranque empuja al scrollback en vez de borrarlo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var five = MemOut{ .alloc = alloc };
    startup_probe.writeLaunchScrollbackPush(&five, 10, 5);
    try testing.expectEqualStrings("\x1b[10;1H\n\n\n\n\x1b[H\x1b[J", five.bytes.items);

    var top = MemOut{ .alloc = alloc };
    startup_probe.writeLaunchScrollbackPush(&top, 10, 1);
    try testing.expectEqualStrings("\x1b[H\x1b[J", top.bytes.items);

    var mute = MemOut{ .alloc = alloc };
    startup_probe.writeLaunchScrollbackPush(&mute, 200, null);
    try testing.expectEqual(@as(usize, 200), std.mem.count(u8, mute.bytes.items, "\n"));
    try testing.expect(std.mem.startsWith(u8, mute.bytes.items, "\x1b[200;1H"));
    try testing.expect(std.mem.endsWith(u8, mute.bytes.items, "\x1b[H\x1b[J"));

    for ([_][]const u8{ five.bytes.items, top.bytes.items, mute.bytes.items }) |wire| {
        try testing.expect(std.mem.indexOf(u8, wire, "\x1b[2J") == null);
        try testing.expect(std.mem.indexOf(u8, wire, "\x1b[3J") == null);
    }
}

// ---------- senales-sin-limpieza ----------

test "senales-sin-limpieza: la restauración anormal borra la franja y revierte los modos" {
    var buf: [256]u8 = undefined;
    const seq = exit_guard.buildAbnormalRestore(&buf, .{ .modes = true, .alt_screen = false, .band_top = 7 });
    try testing.expect(std.mem.startsWith(u8, seq, "\x1b[?2026l"));
    try testing.expect(std.mem.indexOf(u8, seq, "\x1b[7;1H\x1b[0J") != null);
    try testing.expect(std.mem.indexOf(u8, seq, "\x1b[<u") != null);
    try testing.expect(std.mem.indexOf(u8, seq, "\x1b[?2004l") != null);
    try testing.expect(std.mem.endsWith(u8, seq, "\x1b[?7h\x1b[?25h"));
    // El buffer primario nunca entró a la pantalla alterna: sin ?1049l.
    try testing.expect(std.mem.indexOf(u8, seq, "?1049l") == null);

    var alt_buf: [256]u8 = undefined;
    const alt = exit_guard.buildAbnormalRestore(&alt_buf, .{ .modes = true, .alt_screen = true, .band_top = 7 });
    const leave = std.mem.indexOf(u8, alt, "\x1b[?1049l") orelse return error.NoAltLeave;
    try testing.expect(leave < std.mem.indexOf(u8, alt, "\x1b[7;1H").?);

    var none_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("", exit_guard.buildAbnormalRestore(&none_buf, .{ .modes = false, .band_top = 7 }));
}

const SessionRun = struct {
    cmd: []const u8,
    result: ?miniswe.procrun.RunError!miniswe.procrun.SessionResult = null,
    took_ms: i64 = 0,

    fn run(self: *SessionRun) void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const envp = [_]?[*:0]const u8{ "PATH=/usr/bin:/bin", null };
        const t0 = tui.app.ThriftyApp.nowMillisForTesting();
        self.result = miniswe.procrun.runSessionAbortable(arena.allocator(), &.{ "/bin/sh", "-c", self.cmd }, "", &envp, 30, true, null);
        self.took_ms = tui.app.ThriftyApp.nowMillisForTesting() - t0;
    }
};

fn sleepMs(ms: u64) void {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    std.Io.sleep(threaded.io(), std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

test "senales-sin-limpieza: terminateLiveGroups mata el grupo en curso y su temporal" {
    if (!supports_pty) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const repo = try std.process.currentPathAlloc(threaded.io(), alloc);
    const marker = try std.fmt.allocPrint(alloc, "{s}/.zig-cache/tmp/{s}/m", .{ repo, tmp.sub_path[0..] });

    var job = SessionRun{ .cmd = try std.fmt.allocPrint(alloc, "sleep 1; echo vivo > '{s}'", .{marker}) };
    const thread = try std.Thread.spawn(.{}, SessionRun.run, .{&job});
    var spins: usize = 0;
    while (miniswe.procrun.liveGroupCount() == 0 and spins < 200) : (spins += 1) sleepMs(5);
    try testing.expectEqual(@as(usize, 1), miniswe.procrun.liveGroupCount());
    const out_path = try alloc.dupe(u8, miniswe.procrun.firstLiveGroupPathForTesting().?);

    miniswe.procrun.terminateLiveGroups();
    thread.join();
    try testing.expect(job.took_ms < 2000);
    try testing.expectEqual(@as(usize, 0), miniswe.procrun.liveGroupCount());
    try testing.expect(!fileExists(out_path));
    sleepMs(1500);
    // El `echo vivo` nunca llegó a correr: el grupo entero murió.
    try testing.expect(!fileExists(marker));
}

fn fileExists(path: []const u8) bool {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    std.Io.Dir.cwd().access(threaded.io(), path, .{}) catch return false;
    return true;
}

test "senales-sin-limpieza: installSignalHandlers instala el handler en TERM, HUP, INT y QUIT" {
    if (!supports_pty) return error.SkipZigTest;
    var previous: [exit_guard.fatal_signals.len]std.posix.Sigaction = undefined;
    for (exit_guard.fatal_signals, 0..) |sig, i| std.posix.sigaction(sig, null, &previous[i]);
    defer for (exit_guard.fatal_signals, 0..) |sig, i| std.posix.sigaction(sig, &previous[i], null);

    exit_guard.installSignalHandlers();
    for (exit_guard.fatal_signals) |sig| {
        var now: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &now);
        try testing.expectEqual(@intFromPtr(&exit_guard.onFatalSignal), @intFromPtr(now.handler.handler));
    }
}
