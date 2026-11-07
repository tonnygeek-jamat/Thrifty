//! CONTRATO unit:tui-banda-borde-vivo — la banda asentada que encoge ya no
//! deja filas en blanco en la conversación.
//!
//! El bug: con la banda anclada al fondo, cada vez que encogía (la vista
//! previa del razonamiento al llegar la respuesta, la fila de actividad al
//! cerrar el turno, el menú slash al cerrarse) la banda bajaba su tope con
//! DL y la siguiente línea del documento se escribía en el tope NUEVO: las
//! filas de en medio quedaban en blanco para siempre y el siguiente asiento
//! las empujaba al scrollback (hasta 8 filas tras cada prompt).
//!
//! Ahora el documento tiene su propio borde vivo: las filas que la banda
//! suelta quedan LIBRES, el documento las llena antes de scrollear y el
//! footer sigue anclado al fondo (los contratos de tui-retoques siguen en
//! pie). La fila de actividad y la cola parcial siguen al documento; la
//! salida, la guardia de señales y el reconcile cuentan desde ese borde.
//!
//! Los frames se reproducen en `test_vt`, un VT con scrollback: lo que el
//! terminal mostraría, no los bytes sueltos.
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

fn typeText(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
}

fn writeDoc(app: *app_mod.ThriftyApp, alloc: std.mem.Allocator, text: []const u8) !void {
    try app.shell.writeTranscriptClassified(alloc, &app.metrics, text, true, .unknown_raw);
}

/// El wire en un VT de rows x cols con el cursor donde lo dejó el shell
/// (`start_row`; 0 = la última fila, el arranque por defecto de la app).
fn replay(alloc: std.mem.Allocator, wire: []const u8, rows: u16, cols: u16, start_row: u16) !vt_mod.Vt {
    var vt = try vt_mod.Vt.init(alloc, rows, cols, true);
    var head: [24]u8 = undefined;
    try vt.feed(try std.fmt.bufPrint(&head, "\x1b[{d};1H", .{if (start_row > 0) start_row else rows}));
    try vt.feed(wire);
    return vt;
}

fn rowIndex(lines: []const []const u8, text: []const u8) ?usize {
    for (lines, 0..) |line, i| {
        if (std.mem.eql(u8, line, text)) return i;
    }
    return null;
}

fn countRows(lines: []const []const u8, text: []const u8) usize {
    var n: usize = 0;
    for (lines) |line| {
        if (std.mem.eql(u8, line, text)) n += 1;
    }
    return n;
}

/// 12x80 con el cursor del shell en la fila 11 (la banda se asienta en el
/// primer frame, como el contrato de tui-retoques), `doc` escrito y un
/// ciclo Thinking on→off: la banda creció 2 filas (aire + label) y encogió.
fn shrunkApp(alloc: std.mem.Allocator, wire: *Wire, show_thinking: bool, doc: []const u8) !*app_mod.ThriftyApp {
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 12,
        .cols = 80,
        .start_row = 11,
        .show_thinking = show_thinking,
        .frame_sink = wire.sink(),
    });
    errdefer app.deinit();
    try commitOnce(app);
    try writeDoc(app, alloc, doc);
    try commitOnce(app);
    app.thinking = true;
    try commitOnce(app);
    app.thinking = false;
    try commitOnce(app);
    return app;
}

const LONG_REASONING =
    "Leo el archivo de configuración y veo que el path llega vacío desde la CLI. " ++
    "Eso hace que getConfigPath caiga al yaml de fábrica, que no es lo que el usuario pidió. " ++
    "Tengo que revisar si la variable de entorno se lee antes que el cwd y buscar a cada llamador " ++
    "de getConfigPath para ver quién pasa la cadena vacía. ULTIMA-FRASE.";

// ---------- el VT de prueba ----------

test "VT de prueba: LF en la última fila empuja al scrollback y DL sube lo de abajo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try vt_mod.Vt.init(alloc, 3, 10, true);
    try vt.feed("a\nb\nc\nd\n");
    try testing.expectEqual(@as(usize, 2), vt.scrollback.items.len);
    try testing.expectEqualStrings("a", vt.scrollback.items[0]);
    try testing.expectEqualStrings("b", vt.scrollback.items[1]);
    try testing.expectEqualStrings("c", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("d", try vt.rowText(alloc, 2));
    try testing.expectEqual(@as(u16, 3), vt.row);
    // DL en la fila 1: "d" sube y abajo entra una fila en blanco.
    try vt.feed("\x1b[1;1H\x1b[M");
    try testing.expectEqualStrings("d", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("", try vt.rowText(alloc, 2));
    // ED 0 desde home borra sin empujar nada al scrollback.
    try vt.feed("\x1b[H\x1b[J");
    try testing.expectEqual(@as(usize, 2), vt.scrollback.items.len);
    try testing.expectEqualStrings("", try vt.rowText(alloc, 1));
}

test "VT de prueba: autowrap diferido, ?7l, anchos dobles y escapes ignorados" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try vt_mod.Vt.init(alloc, 3, 4, false);
    try vt.feed("abcd");
    try testing.expectEqual(@as(u16, 1), vt.row);
    try vt.feed("e");
    try testing.expectEqualStrings("abcd", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("e", try vt.rowText(alloc, 2));
    try vt.feed("\r\n\x1b[?7lwxyz!\x1b[?7h");
    try testing.expectEqualStrings("wxy!", try vt.rowText(alloc, 3));
    try vt.feed("\x1b[1;1H\x1b[2K\x1b[38;2;1;2;3m界\x1b[0m\x1b]8;;http://x\x07ok\x1b]8;;\x1b\\");
    try testing.expectEqualStrings("界ok", try vt.rowText(alloc, 1));
    // ?6l (DECOM) lleva el cursor a home, como tmux.
    try vt.feed("\x1b[3;3H\x1b[?6l");
    try testing.expectEqual(@as(u16, 1), vt.row);
    try testing.expectEqual(@as(u16, 1), vt.col);
    const rows = try vt_mod.documentRows(alloc, "\x1b[1mabcdef\x1b[0m\n\nxy\ncola", 4);
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqualStrings("abcd", rows[0]);
    try testing.expectEqualStrings("ef", rows[1]);
    try testing.expectEqualStrings("", rows[2]);
    try testing.expectEqualStrings("xy", rows[3]);
}

// ---------- la banda asentada que encoge ----------

test "una banda asentada que encoge deja filas libres: la línea siguiente cae pegada al documento" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 12, .cols = 80, .start_row = 11, .frame_sink = wire.sink() });
    defer app.deinit();
    try commitOnce(app);
    try writeDoc(app, alloc, "linea-uno\n");
    try commitOnce(app);
    app.thinking = true;
    try commitOnce(app);
    const top_with_thinking = app.inlineOwnedTopForTesting();
    app.thinking = false;
    try commitOnce(app);
    // tui-retoques sigue en pie: hay DL y la banda queda anclada al fondo.
    try testing.expect(std.mem.indexOf(u8, app.lastDeltaBytesForTesting(), "\x1b[M") != null);
    try testing.expect(app.inlineOwnedTopForTesting() > top_with_thinking);

    try writeDoc(app, alloc, "linea-dos\n");
    try commitOnce(app);
    var vt = try replay(alloc, wire.bytes.items, 12, 80, 11);
    const hist = try vt.history(alloc, 12);
    const uno = rowIndex(hist, "linea-uno") orelse return error.NoLine;
    if (!std.mem.eql(u8, hist[uno + 1], "linea-dos")) {
        std.debug.print("\n--- filas en blanco entre linea-uno y linea-dos:\n", .{});
        vt_mod.dump(hist, uno -| 2, uno + 6);
        return error.GapAfterShrink;
    }
    try testing.expectEqual(@as(?u16, 9), try vt.lastSeparatorRow(alloc));
}

test "el borde vivo: filas libres solo con la banda asentada; el reconcile las junta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try shrunkApp(alloc, &wire, false, "linea-uno\n");
    defer app.deinit();
    // Las 2 filas que soltó la banda (aire + Thinking) quedan entre el
    // borde vivo y el tope de la banda, que sigue anclada al fondo.
    const edge = app.inlineDocEdgeForTesting();
    const top = app.inlineOwnedTopForTesting();
    try testing.expectEqual(@as(u16, 2), top - edge);
    try testing.expectEqual(@as(u16, 9), top);
    // La línea siguiente ocupa la primera fila libre; la banda no se mueve.
    try writeDoc(app, alloc, "linea-dos\n");
    try commitOnce(app);
    try testing.expectEqual(edge + 1, app.inlineDocEdgeForTesting());
    try testing.expectEqual(top, app.inlineOwnedTopForTesting());
    // El reconcile reconstruye la ventana sin filas libres.
    try app.applyTerminalSize(12, 80);
    try commitOnce(app);
    try testing.expectEqual(app.inlineOwnedTopForTesting(), app.inlineDocEdgeForTesting());

    // Sin asentar, la banda sigue al documento: nunca hay filas libres.
    var wire2: Wire = .{ .alloc = alloc };
    const loose = try app_mod.ThriftyApp.init(alloc, .{ .rows = 24, .cols = 80, .start_row = 1, .frame_sink = wire2.sink() });
    defer loose.deinit();
    try commitOnce(loose);
    loose.thinking = true;
    try commitOnce(loose);
    loose.thinking = false;
    try commitOnce(loose);
    try testing.expectEqual(loose.inlineOwnedTopForTesting(), loose.inlineDocEdgeForTesting());
}

test "crecer sobre filas libres no scrollea el documento" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try shrunkApp(alloc, &wire, false, "linea-uno\n");
    defer app.deinit();
    var vt = try replay(alloc, wire.bytes.items, 12, 80, 11);
    const pushed = vt.scrollback.items.len;
    const before = wire.bytes.items.len;

    app.thinking = true;
    try commitOnce(app);
    // Las 2 filas que la banda soltó vuelven a ser suyas: ningún newline
    // de asiento, nada nuevo en el scrollback.
    if (std.mem.indexOfScalar(u8, app.lastDeltaBytesForTesting(), '\n') != null) return error.SeatedOverFreeRows;
    try vt.feed(wire.bytes.items[before..]);
    try testing.expectEqual(pushed, vt.scrollback.items.len);
    // Y el label queda pegado al documento: fila de aire y luego Thinking.
    const uno = (try vt.findRow(alloc, "linea-uno")) orelse return error.NoLine;
    try testing.expectEqual(@as(?u16, uno + 2), try vt.findRow(alloc, "Thinking"));
}

test "el asiento se cuenta desde el borde del documento, no desde la banda" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try shrunkApp(alloc, &wire, true, "linea-uno\n");
    defer app.deinit();

    // Aire + Thinking + 1 fila de vista previa = 3 filas; 2 estaban libres.
    app.ib.reasoning.append("razonamiento corto");
    app.thinking = true;
    try commitOnce(app);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.lastDeltaBytesForTesting(), "\n"));
    var vt = try replay(alloc, wire.bytes.items, 12, 80, 11);
    const hist = try vt.history(alloc, 12);
    const uno = rowIndex(hist, "linea-uno") orelse return error.NoLine;
    // Bajo el documento: aire, Thinking y la vista previa, sin huecos.
    try testing.expectEqualStrings("", hist[uno + 1]);
    try testing.expect(std.mem.indexOf(u8, hist[uno + 2], "Thinking") != null);
    try testing.expect(std.mem.indexOf(u8, hist[uno + 3], "razonamiento corto") != null);
}

test "la salida y la guardia de señales borran desde el borde del documento" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    exit_guard.resetForTesting();
    defer exit_guard.resetForTesting();
    var wire: Wire = .{ .alloc = alloc };
    const app = try shrunkApp(alloc, &wire, false, "linea-uno\n");
    defer app.deinit();
    var vt = try replay(alloc, wire.bytes.items, 12, 80, 11);
    const uno = (try vt.findRow(alloc, "linea-uno")) orelse return error.NoLine;
    // La guardia borra desde la primera fila que no es del documento.
    try testing.expectEqual(uno + 1, exit_guard.snapshot().band_top);

    const before = wire.bytes.items.len;
    app.prepareInlineExit();
    try vt.feed(wire.bytes.items[before..]);
    // El shell retoma en el borde vivo, columna 1: pegado a la conversación,
    // sin las filas que la banda soltó ni filas en blanco de más.
    try testing.expectEqual(uno + 1, vt.row);
    try testing.expectEqual(@as(u16, 1), vt.col);
    var r = uno + 1;
    while (r <= 12) : (r += 1) try testing.expectEqualStrings("", try vt.rowText(alloc, r));
}

test "el reconcile no repite filas que ya estaban en el scrollback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var doc: std.ArrayList(u8) = .empty;
    for (1..21) |i| try doc.print(alloc, "fila-{d:0>2}\n", .{i});
    var wire: Wire = .{ .alloc = alloc };
    const app = try shrunkApp(alloc, &wire, false, doc.items);
    defer app.deinit();

    // Mismo tamaño: el reconcile limpia la ventana (ED 0 desde home, nada
    // al scrollback) y repone solo lo que estaba a la vista.
    try app.applyTerminalSize(12, 80);
    try commitOnce(app);
    var vt = try replay(alloc, wire.bytes.items, 12, 80, 11);
    const hist = try vt.history(alloc, 12);
    for (1..21) |i| {
        const name = try std.fmt.allocPrint(alloc, "fila-{d:0>2}", .{i});
        const n = countRows(hist, name);
        if (n != 1) {
            std.debug.print("\n--- {s} aparece {d} veces:\n", .{ name, n });
            vt_mod.dump(hist, 0, hist.len);
            return error.ReconcileDuplicates;
        }
    }
}

test "el primer frame del turno no pinta el razonamiento del turno anterior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 24,
        .cols = 80,
        .show_thinking = true,
        .replies = &.{"respuesta-del-turno"},
        .frame_sink = wire.sink(),
    });
    defer app.deinit();
    try commitOnce(app);
    // La cola del tap es del query anterior (el turno que ya terminó).
    app.ib.reasoning.append("RAZONAMIENTO-VIEJO del query anterior");
    try typeText(app, "hola");
    try app.ingestByte('\r');
    try testing.expect(std.mem.indexOf(u8, wire.bytes.items, "RAZONAMIENTO-VIEJO") == null);
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(alloc), "respuesta-del-turno") != null);
}

test "con filas libres, la fila de actividad sigue al documento y el footer queda al fondo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 30,
        .cols = 80,
        .show_thinking = true,
        .frame_sink = wire.sink(),
    });
    defer app.deinit();
    try commitOnce(app);
    try writeDoc(app, alloc, "bloque-uno\n");
    try commitOnce(app);
    // Turno en vuelo: piensa con 4 filas de vista previa y llega la
    // respuesta (la vista previa se va, la fila de actividad sigue).
    app.stream.active = true;
    app.thinking = true;
    app.ib.reasoning.append(LONG_REASONING);
    try commitOnce(app);
    app.thinking = false;
    try commitOnce(app);

    var vt = try replay(alloc, wire.bytes.items, 30, 80, 0);
    const uno = (try vt.findRow(alloc, "bloque-uno")) orelse return error.NoLine;
    try testing.expectEqualStrings("", try vt.rowText(alloc, uno + 1));
    try testing.expectEqual(@as(?u16, uno + 2), try vt.findRow(alloc, "Thinking"));
    try testing.expect((try vt.findRow(alloc, "ULTIMA-FRASE")) == null);
    try testing.expectEqual(@as(?u16, 27), try vt.lastSeparatorRow(alloc));
}

test "con filas libres, la cola parcial del streaming cae en el borde del documento" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try shrunkApp(alloc, &wire, false, "linea-uno\n");
    defer app.deinit();

    try writeDoc(app, alloc, "cola-parcial");
    try commitOnce(app);
    var vt = try replay(alloc, wire.bytes.items, 12, 80, 11);
    const uno = (try vt.findRow(alloc, "linea-uno")) orelse return error.NoLine;
    try testing.expectEqual(@as(?u16, uno + 1), try vt.findRow(alloc, "cola-parcial"));

    // Al cerrarse la línea se libera en su sitio, una sola vez.
    const before = wire.bytes.items.len;
    try writeDoc(app, alloc, "\n");
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
    try testing.expectEqual(@as(?u16, uno + 1), try vt.findRow(alloc, "cola-parcial"));
    try testing.expectEqual(@as(usize, 1), countRows(try vt.history(alloc, 12), "cola-parcial"));
}
