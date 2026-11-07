//! CONTRATO unit:tui-salida-borde — al salir, el shell retoma pegado a la
//! conversación y no encima de ella.
//!
//! El bug viejo: la restauración de modos (normalExitRestoreSequence, fx
//! normal_exit_restore) lleva `?6l` (DECOM), que en tmux, xterm y Ghostty
//! manda el cursor a home. Se escribía DESPUÉS de borrar la franja, así que
//! el aviso «sesión … guardada» caía en la fila 2 y el prompt del shell
//! pisaba el transcript visible; y aun sin el homing, dos saltos de más
//! dejaban tres filas en blanco antes del aviso.
//!
//! Ahora el binario restaura PRIMERO y después `prepareInlineExit` borra la
//! franja desde el borde vivo y deja el cursor en la columna 1 de ese borde:
//! el aviso cae justo bajo el documento (como mucho, la fila en blanco que
//! el documento ya traía). La guardia de señales hace lo mismo en su único
//! write. El VT de prueba lleva el cursor a home con ?6l, como tmux.
const std = @import("std");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
const exit_guard = tui.exit_guard;
const vt_mod = @import("test_vt");
const testing = std.testing;

const Wire = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn write(ctx: *anyopaque, data: []const u8) void {
        const self: *Wire = @ptrCast(@alignCast(ctx));
        self.bytes.appendSlice(self.alloc, data) catch {};
    }

    fn sink(self: *Wire) app_mod.FrameSink {
        return .{ .ctx = self, .write = write };
    }
};

fn commitOnce(app: *app_mod.ThriftyApp) !void {
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
}

fn writeDoc(app: *app_mod.ThriftyApp, alloc: std.mem.Allocator, text: []const u8) !void {
    try app.shell.writeTranscriptClassified(alloc, &app.metrics, text, true, .unknown_raw);
}

const ROWS: u16 = 16;
const COLS: u16 = 70;
const SESSION_LINE = "\x1b[2msesión abc123 guardada · para seguir: thrifty -r abc123\x1b[0m\n";

/// App de ROWS x COLS con `lines` filas «fila-NN» (con 30 la banda queda
/// asentada al fondo; con 3, siguiendo al documento).
fn appWith(alloc: std.mem.Allocator, wire: *Wire, lines: usize) !*app_mod.ThriftyApp {
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = ROWS,
        .cols = COLS,
        .start_row = 1,
        .frame_sink = wire.sink(),
    });
    errdefer app.deinit();
    try commitOnce(app);
    var doc: std.ArrayList(u8) = .empty;
    for (1..lines + 1) |i| try doc.print(alloc, "fila-{d:0>2}\n", .{i});
    try writeDoc(app, alloc, doc.items);
    try commitOnce(app);
    return app;
}

fn rowOf(alloc: std.mem.Allocator, vt: *vt_mod.Vt, needle: []const u8) !u16 {
    return (try vt.findRow(alloc, needle)) orelse {
        std.debug.print("\n--- «{s}» no está en pantalla:\n", .{needle});
        var r: u16 = 1;
        while (r <= vt.rows) : (r += 1) std.debug.print("{d:>4}|{s}\n", .{ r, try vt.rowText(alloc, r) });
        return error.RowNotFound;
    };
}

/// Cada «fila-NN» (1..lines) una sola vez entre scrollback y pantalla.
fn expectRowsOnce(alloc: std.mem.Allocator, vt: *vt_mod.Vt, lines: usize) !void {
    const all = try vt.history(alloc, vt.rows);
    for (1..lines + 1) |i| {
        const name = try std.fmt.allocPrint(alloc, "fila-{d:0>2}", .{i});
        var n: usize = 0;
        for (all) |line| {
            if (std.mem.eql(u8, line, name)) n += 1;
        }
        if (n != 1) {
            std.debug.print("\n--- «{s}» aparece {d} veces:\n", .{ name, n });
            vt_mod.dump(all, 0, all.len);
            return error.RowsNotIntact;
        }
    }
}

/// El epílogo del binario (mini_tui): restauración, franja borrada, aviso.
fn normalExit(alloc: std.mem.Allocator, lines: usize, tmux: bool) !void {
    exit_guard.resetForTesting();
    defer exit_guard.resetForTesting();
    var wire: Wire = .{ .alloc = alloc };
    const app = try appWith(alloc, &wire, lines);
    defer app.deinit();
    var vt = try vt_mod.Vt.init(alloc, ROWS, COLS, true);
    try vt.feed(wire.bytes.items);
    const last_doc = try rowOf(alloc, &vt, try std.fmt.allocPrint(alloc, "fila-{d:0>2}", .{lines}));

    try vt.feed(exit_guard.normalExitRestoreSequence(tmux));
    const before = wire.bytes.items.len;
    app.prepareInlineExit();
    try vt.feed(wire.bytes.items[before..]);
    // El cursor quedó en la columna 1 del borde vivo, justo bajo el documento.
    try testing.expectEqual(last_doc + 1, vt.row);
    try testing.expectEqual(@as(u16, 1), vt.col);
    try testing.expectEqual(last_doc + 1, app.inlineExitRow());
    try vt.feed(SESSION_LINE);

    const session = try rowOf(alloc, &vt, "sesión abc123 guardada");
    try testing.expectEqual(last_doc + 1, session);
    // Nada de la franja quedó a la vista y la conversación sigue entera.
    var r = session + 1;
    while (r <= ROWS) : (r += 1) try testing.expectEqualStrings("", try vt.rowText(alloc, r));
    try testing.expect((try vt.findRow(alloc, "────")) == null);
    try expectRowsOnce(alloc, &vt, lines);
    try testing.expect(vt.autowrap);
    try testing.expect(vt.cursor_visible);
    // El prompt del shell retoma en la fila siguiente al aviso.
    try testing.expectEqual(session + 1, vt.row);
    try testing.expectEqual(@as(u16, 1), vt.col);
}

test "salida normal con la banda asentada: el aviso cae justo bajo el documento" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try normalExit(arena.allocator(), 30, false);
}

test "salida normal dentro de tmux: el ?6l de la restauración no sube el aviso a home" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try normalExit(arena.allocator(), 30, true);
}

test "salida normal con un documento corto: el aviso sigue al documento" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try normalExit(arena.allocator(), 3, false);
}

test "la guardia de señales deja el cursor en el borde del documento" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]bool{ false, true }) |tmux| {
        exit_guard.resetForTesting();
        defer exit_guard.resetForTesting();
        var wire: Wire = .{ .alloc = alloc };
        const app = try appWith(alloc, &wire, 30);
        defer app.deinit();
        var vt = try vt_mod.Vt.init(alloc, ROWS, COLS, true);
        try vt.feed(wire.bytes.items);
        const last_doc = try rowOf(alloc, &vt, "fila-30");
        const top = exit_guard.snapshot().band_top;
        try testing.expectEqual(last_doc + 1, top);

        var buf: [256]u8 = undefined;
        try vt.feed(exit_guard.buildAbnormalRestore(&buf, .{ .modes = true, .band_top = top, .tmux = tmux }));
        try testing.expectEqual(top, vt.row);
        try testing.expectEqual(@as(u16, 1), vt.col);
        // Lo que escribe el shell al morir el proceso cae ahí.
        try vt.feed("prompt$ ");
        try testing.expectEqual(top, try rowOf(alloc, &vt, "prompt$"));
        try expectRowsOnce(alloc, &vt, 30);
        var r = top + 1;
        while (r <= ROWS) : (r += 1) try testing.expectEqualStrings("", try vt.rowText(alloc, r));
        try testing.expect(vt.autowrap);
        try testing.expect(vt.cursor_visible);
    }
}

test "la guardia de señales cabe en su buffer en el peor caso" {
    for ([_]bool{ false, true }) |tmux| {
        var buf: [256]u8 = undefined;
        const seq = exit_guard.buildAbnormalRestore(&buf, .{ .modes = true, .alt_screen = true, .band_top = 65535, .tmux = tmux });
        try testing.expect(seq.len > 0);
        try testing.expect(std.mem.indexOf(u8, seq, "\x1b[65535;1H\x1b[0J") != null);
        try testing.expect(std.mem.indexOf(u8, seq, exit_guard.normalExitRestoreSequence(tmux)) != null);
        try testing.expect(std.mem.endsWith(u8, seq, "\x1b[65535;1H\x1b[?7h\x1b[?25h"));
    }
    // Sin franja conocida (antes del primer frame) sigue el salto de línea
    // de siempre y la restauración completa al final.
    var buf: [256]u8 = undefined;
    const bare = exit_guard.buildAbnormalRestore(&buf, .{ .modes = true });
    try testing.expect(std.mem.endsWith(u8, bare, "\r\n" ++ exit_guard.inline_exit_full_restore));
}
