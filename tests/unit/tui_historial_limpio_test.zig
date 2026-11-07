//! CONTRATO unit:tui-historial-limpio — el reconcile (ctrl+l, cerrar ctrl+o,
//! resize, volver de Ctrl-Z) no ensucia ni recorta el historial del
//! terminal.
//!
//! Tres bugs viejos que el arreglo de la banda no cerraba:
//! - tmux (scroll-on-clear, encendido por defecto) trata el ED 0 desde
//!   (1,1) del reconcile como «borrar la pantalla» y empuja al historial
//!   todas sus filas usadas: filas libres, separador, composer, barra de
//!   estado y una segunda copia de la cola. Ahora la pantalla se vacía sin
//!   pasar por (1,1) y el ED 0 desde home (el que fijan tui-geometry y
//!   tui-job-control-tmux) llega con la pantalla vacía: no empuja nada.
//! - Al crecer la ventana, tmux baja filas del historial a la pantalla; el
//!   reconcile asentado solo repintaba las que había antes y el borrado se
//!   comía las bajadas (ya no estaban en el historial). Al encoger, tmux
//!   borra primero las filas bajo el cursor (la barra de estado) y el
//!   borrado se comía dos filas del documento que seguían en pantalla. Al
//!   angostar, tmux parte el separador y la barra de estado (alineada con
//!   CHA) en dos filas y sube filas del documento al historial, que el
//!   replay repetía. Ahora el reconcile deduce qué filas del documento
//!   siguen en pantalla y sube al historial (con newlines) las que no caben.
//! - Tras una respuesta, un cambio de ancho cambiaba TODO el documento por la
//!   respuesta sola (el ancla del reflow era el inicio del caché): el
//!   reconcile ya no tenía qué repintar sobre ella. Y un resize mientras el
//!   pacer escribía la respuesta la duplicaba.
//!
//! Los frames se reproducen en `test_vt` en modo tmux (scroll_on_clear, el
//! resize y el reflow al angostar de tmux): lo que el usuario vería al
//! hacer scroll.
const std = @import("std");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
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

fn message(alloc: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(alloc, "role", .{ .string = role });
    try object.put(alloc, "content", .{ .string = content });
    return .{ .object = object };
}

/// VT de tmux (scroll-on-clear y su reflow al angostar) con el cursor en
/// home, como lo deja el empuje del arranque del binario.
fn tmuxVt(alloc: std.mem.Allocator, rows: u16, cols: u16) !vt_mod.Vt {
    var vt = try vt_mod.Vt.init(alloc, rows, cols, true);
    vt.scroll_on_clear = true;
    vt.reflow_narrow = true;
    return vt;
}

const ROWS: u16 = 16;
const COLS: u16 = 60;
const DOC_LINES = 30;

/// App de ROWS x COLS con DOC_LINES filas «fila-NN»: el documento desborda y
/// la banda queda asentada al fondo. `tmux`: la sesión sabe que corre en
/// tmux (el binario lo saca de $TMUX).
fn seatedAppIn(alloc: std.mem.Allocator, wire: *Wire, tmux: bool) !*app_mod.ThriftyApp {
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = ROWS,
        .cols = COLS,
        .start_row = 1,
        .tmux = tmux,
        .frame_sink = wire.sink(),
    });
    errdefer app.deinit();
    try commitOnce(app);
    var doc: std.ArrayList(u8) = .empty;
    for (1..DOC_LINES + 1) |i| try doc.print(alloc, "fila-{d:0>2}\n", .{i});
    try writeDoc(app, alloc, doc.items);
    try commitOnce(app);
    return app;
}

fn seatedApp(alloc: std.mem.Allocator, wire: *Wire) !*app_mod.ThriftyApp {
    return seatedAppIn(alloc, wire, true);
}

fn isBandRow(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    return std.mem.startsWith(u8, t, "────") or std.mem.startsWith(u8, t, "┃ uno") or std.mem.eql(u8, t, "┃");
}

/// Historial + pantalla sobre el footer: cada «fila-NN» una sola vez y en
/// orden, ninguna fila de la banda en el historial y sin dos filas en blanco
/// seguidas entre filas del documento.
fn expectDocIntact(alloc: std.mem.Allocator, vt: *vt_mod.Vt, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)) orelse return error.NoFooter;
    const all = try vt.history(alloc, sep - 1);
    var last: usize = 0;
    for (1..DOC_LINES + 1) |i| {
        const name = try std.fmt.allocPrint(alloc, "fila-{d:0>2}", .{i});
        var n: usize = 0;
        var at: usize = 0;
        for (all, 0..) |line, k| {
            if (std.mem.eql(u8, line, name)) {
                n += 1;
                at = k;
            }
        }
        if (n != 1 or at < last) {
            std.debug.print("\n--- {s}: «{s}» aparece {d} veces (fila {d}):\n", .{ what, name, n, at });
            vt_mod.dump(all, 0, all.len);
            return error.DocNotIntact;
        }
        last = at;
    }
    for (vt.scrollback.items) |line| {
        if (isBandRow(line)) {
            std.debug.print("\n--- {s}: fila de la banda en el historial: «{s}»\n", .{ what, line });
            vt_mod.dump(all, 0, all.len);
            return error.BandInHistory;
        }
    }
    const first = blk: {
        for (all, 0..) |line, k| if (std.mem.eql(u8, line, "fila-01")) break :blk k;
        unreachable;
    };
    if (vt_mod.blankRun(all[first..], 2)) |gap| {
        std.debug.print("\n--- {s}: dos filas en blanco seguidas (fila {d}):\n", .{ what, first + gap });
        vt_mod.dump(all, first, all.len);
        return error.GapInHistory;
    }
}

/// La barra de estado en la última fila (la franja al fondo).
fn expectFooterAtBottom(alloc: std.mem.Allocator, vt: *vt_mod.Vt, what: []const u8) !void {
    if ((try vt.rowText(alloc, vt.rows)).len == 0) {
        std.debug.print("\n--- {s}: el footer no termina en la última fila:\n", .{what});
        var r: u16 = 1;
        while (r <= vt.rows) : (r += 1) std.debug.print("{d:>4}|{s}\n", .{ r, try vt.rowText(alloc, r) });
        return error.FooterNotAtBottom;
    }
}

// ---------- el VT de prueba en modo tmux ----------

test "VT de prueba (tmux): ED 0 en (1,1) empuja las filas usadas; con la pantalla vacía, nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try tmuxVt(alloc, 4, 20);
    try vt.feed("a\r\nb\r\nc\x1b[4;1Hpie\x1b[1;1H");
    try vt.feed("\x1b[H\x1b[J");
    try testing.expectEqual(@as(usize, 1), vt.clear_pushes);
    try testing.expectEqual(@as(usize, 4), vt.scrollback.items.len);
    try testing.expectEqualStrings("pie", vt.scrollback.items[3]);
    // Lo mismo que hace el reconcile ahora: ED 0 desde la fila 2, EL 2 en
    // la 1 y recién entonces el ED 0 desde home.
    try vt.feed("x\r\ny\r\n\x1b[2;1H\x1b[J\x1b[H\x1b[2K\x1b[H\x1b[J");
    try testing.expectEqual(@as(usize, 1), vt.clear_pushes);
    try testing.expectEqual(@as(usize, 4), vt.scrollback.items.len);
    try testing.expectEqualStrings("", try vt.rowText(alloc, 1));
}

test "VT de prueba (tmux): crecer baja filas del historial y encoger come bajo el cursor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try tmuxVt(alloc, 5, 20);
    for (1..11) |i| try vt.feed(try std.fmt.allocPrint(alloc, "L{d}\r\n", .{i}));
    // L7..L10 + la fila del cursor; L1..L6 en el historial.
    try testing.expectEqual(@as(usize, 6), vt.scrollback.items.len);
    try vt.resize(8, 20);
    try testing.expectEqualStrings("L4", try vt.rowText(alloc, 1));
    try testing.expectEqual(@as(usize, 3), vt.scrollback.items.len);
    try testing.expectEqual(@as(u16, 8), vt.row);
    // El cursor en la fila 6 de 8: encoger 4 come las 2 de abajo y sube 2.
    try vt.feed("\x1b[6;1H");
    try vt.resize(4, 20);
    try testing.expectEqual(@as(usize, 5), vt.scrollback.items.len);
    try testing.expectEqualStrings("L5", vt.scrollback.items[4]);
    try testing.expectEqualStrings("L6", try vt.rowText(alloc, 1));
    try testing.expectEqual(@as(u16, 4), vt.row);
    // Lo que un borrado empujó no vuelve a bajar.
    try vt.feed("\x1b[1;1H\x1b[J");
    try vt.resize(6, 20);
    try testing.expectEqualStrings("", try vt.rowText(alloc, 1));
}

// ---------- reconcile sin empujar ----------

test "ctrl+l con la banda asentada no empuja la pantalla al historial de tmux" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try seatedApp(alloc, &wire);
    defer app.deinit();
    var vt = try tmuxVt(alloc, ROWS, COLS);
    try vt.feed(wire.bytes.items);
    try expectDocIntact(alloc, &vt, "antes");

    const before = wire.bytes.items.len;
    try app.ingestByte(12);
    const delta = wire.bytes.items[before..];
    // El borrado que fijan los contratos sigue ahí: ED 0 desde home, nunca
    // ED 2.
    try testing.expect(std.mem.indexOf(u8, delta, "\x1b[H\x1b[J") != null);
    try testing.expect(std.mem.indexOf(u8, delta, "\x1b[2J") == null);
    try vt.feed(delta);
    try testing.expectEqual(@as(usize, 0), vt.clear_pushes);
    try expectDocIntact(alloc, &vt, "tras ctrl+l");
    try expectFooterAtBottom(alloc, &vt, "tras ctrl+l");

    // Un segundo ctrl+l tampoco.
    const again = wire.bytes.items.len;
    try app.ingestByte(12);
    try vt.feed(wire.bytes.items[again..]);
    try testing.expectEqual(@as(usize, 0), vt.clear_pushes);
    try expectDocIntact(alloc, &vt, "tras el segundo ctrl+l");
}

test "al crecer la ventana, las filas que tmux bajó del historial se repintan" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try seatedApp(alloc, &wire);
    defer app.deinit();
    var vt = try tmuxVt(alloc, ROWS, COLS);
    try vt.feed(wire.bytes.items);

    const before = wire.bytes.items.len;
    try vt.resize(ROWS + 6, COLS);
    try app.applyTerminalSize(ROWS + 6, COLS);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
    try testing.expectEqual(@as(usize, 0), vt.clear_pushes);
    try expectDocIntact(alloc, &vt, "tras crecer");
    try expectFooterAtBottom(alloc, &vt, "tras crecer");
    try testing.expectEqual(ROWS + 6 - 3, (try vt.lastSeparatorRow(alloc)).?);
}

test "al encoger la ventana no se pierde ni se repite ninguna fila" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try seatedApp(alloc, &wire);
    defer app.deinit();
    var vt = try tmuxVt(alloc, ROWS, COLS);
    try vt.feed(wire.bytes.items);

    const before = wire.bytes.items.len;
    try vt.resize(ROWS - 5, COLS);
    try app.applyTerminalSize(ROWS - 5, COLS);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
    try testing.expectEqual(@as(usize, 0), vt.clear_pushes);
    try expectDocIntact(alloc, &vt, "tras encoger");
    try expectFooterAtBottom(alloc, &vt, "tras encoger");

    // Y de vuelta al tamaño original.
    const back = wire.bytes.items.len;
    try vt.resize(ROWS, COLS);
    try app.applyTerminalSize(ROWS, COLS);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[back..]);
    try expectDocIntact(alloc, &vt, "tras volver a crecer");
    try expectFooterAtBottom(alloc, &vt, "tras volver a crecer");
}

test "VT de prueba (tmux): angostar parte las filas anchas y sube lo que sobra" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try tmuxVt(alloc, 4, 10);
    try vt.feed("uno\r\ndos\r\n\x1b[?7l\x1b[3;1H──────────\x1b[4;1Hab\x1b[4;3H");
    try vt.resize(4, 6);
    // El separador de 10 ocupa dos filas de 6: «uno» sube al historial.
    try testing.expectEqualStrings("uno", vt.scrollback.items[vt.scrollback.items.len - 1]);
    try testing.expectEqualStrings("dos", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("──────", try vt.rowText(alloc, 2));
    try testing.expectEqualStrings("────", try vt.rowText(alloc, 3));
    try testing.expectEqualStrings("ab", try vt.rowText(alloc, 4));
    try testing.expectEqual(@as(u16, 4), vt.row);
}

test "dentro de tmux, angostar la ventana no repite filas en el historial" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try seatedApp(alloc, &wire);
    defer app.deinit();
    var vt = try tmuxVt(alloc, ROWS, COLS);
    try vt.feed(wire.bytes.items);
    try resizeBoth(app, &wire, &vt, ROWS, COLS - 20);
    try testing.expectEqual(@as(usize, 0), vt.clear_pushes);
    try expectDocIntact(alloc, &vt, "tras angostar");
    try resizeBoth(app, &wire, &vt, ROWS, COLS);
    try expectDocIntact(alloc, &vt, "tras ensanchar");
    // Alto y ancho a la vez.
    try resizeBoth(app, &wire, &vt, ROWS - 4, COLS - 15);
    try expectDocIntact(alloc, &vt, "tras encoger y angostar");
    try resizeBoth(app, &wire, &vt, ROWS + 2, COLS);
    try expectDocIntact(alloc, &vt, "tras crecer y ensanchar");
}

fn resizeBoth(app: *app_mod.ThriftyApp, wire: *Wire, vt: *vt_mod.Vt, rows: u16, cols: u16) !void {
    const before = wire.bytes.items.len;
    try vt.resize(rows, cols);
    try app.applyTerminalSize(rows, cols);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
}

// Ronda 3: sin datos del terminal la sesión usa el modelo conservador (que
// encoger se comió las filas bajo el cursor, como tmux: repetir antes que
// perder), así que este contrato nombra su terminal: Ghostty (TERM_PROGRAM),
// que al encoger quita solo filas sin texto del fondo y al crecer no baja
// filas del historial (el VT en su modo citado; antes era el VT de tmux con
// `eat_only_blank`, que crecía bajando filas como tmux).
test "fuera de tmux (el terminal ancla el fondo), encoger tampoco repite filas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = ROWS,
        .cols = COLS,
        .start_row = 1,
        .terminal = .ghostty,
        .frame_sink = wire.sink(),
    });
    defer app.deinit();
    try commitOnce(app);
    var doc: std.ArrayList(u8) = .empty;
    for (1..DOC_LINES + 1) |i| try doc.print(alloc, "fila-{d:0>2}\n", .{i});
    try writeDoc(app, alloc, doc.items);
    try commitOnce(app);
    var vt = try vt_mod.Vt.init(alloc, ROWS, COLS, true);
    vt.resize_model = .ghostty;
    try vt.feed(wire.bytes.items);

    const before = wire.bytes.items.len;
    try vt.resize(ROWS - 5, COLS);
    try app.applyTerminalSize(ROWS - 5, COLS);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
    try expectDocIntact(alloc, &vt, "tras encoger fuera de tmux");
    try expectFooterAtBottom(alloc, &vt, "tras encoger fuera de tmux");

    const back = wire.bytes.items.len;
    try vt.resize(ROWS + 3, COLS);
    try app.applyTerminalSize(ROWS + 3, COLS);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[back..]);
    try expectDocIntact(alloc, &vt, "tras crecer fuera de tmux");
    // Ronda 3: Ghostty al crecer no baja filas (agrega 8 en blanco abajo) y
    // el hueco quedaría mayor que el documento a la vista (7 filas): un
    // encogido siguiente subiría filas libres en blanco al historial, así que
    // la banda sigue al documento y el blanco queda debajo (antes se pedía el
    // footer en la última fila).
    const sep = (try vt.lastSeparatorRow(alloc)).?;
    try testing.expect((try vt.rowText(alloc, sep - 1)).len > 0 or (try vt.rowText(alloc, sep - 2)).len > 0);
    try testing.expect((try vt.rowText(alloc, sep + 3)).len > 0);
    var r: u16 = sep + 4;
    while (r <= vt.rows) : (r += 1) try testing.expectEqualStrings("", try vt.rowText(alloc, r));
}

test "si la franja crece en el reconcile, las filas que ya no caben suben al historial" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try seatedApp(alloc, &wire);
    defer app.deinit();
    var vt = try tmuxVt(alloc, ROWS, COLS);
    try vt.feed(wire.bytes.items);
    // Dos líneas más en el composer (Alt+Enter) y ctrl+l en el mismo tick:
    // el reconcile ve una franja dos filas más alta que la pintada.
    const before = wire.bytes.items.len;
    try app.composer.edit_state.setText(alloc, "uno\ndos\ntres");
    try app.ingestByte(12);
    try vt.feed(wire.bytes.items[before..]);
    try testing.expectEqual(@as(usize, 0), vt.clear_pushes);
    try expectDocIntact(alloc, &vt, "franja más alta");
}

// ---------- el reflow de la respuesta conserva el documento ----------

const ANSWER = "RESP-uno palabra palabra palabra palabra palabra palabra palabra palabra " ++
    "palabra palabra palabra RESP-dos palabra palabra palabra palabra palabra palabra " ++
    "palabra palabra palabra palabra RESP-tres";

test "un cambio de ancho tras la respuesta solo re-envuelve la respuesta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const replies = [_]std.json.Value{try message(alloc, "assistant", ANSWER)};
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 30,
        .cols = 40,
        .start_row = 1,
        .reply_values = &replies,
    });
    defer app.deinit();
    try commitOnce(app);
    try typeText(app, "PREGUNTA-unica");
    try app.ingestByte('\r');
    try commitOnce(app);
    const old_doc = try alloc.dupe(u8, app.shell.transcript.items);
    const answer_at = std.mem.indexOf(u8, old_doc, "RESP-uno") orelse return error.NoAnswer;
    const prompt_at = std.mem.indexOf(u8, old_doc, "PREGUNTA-unica") orelse return error.NoPrompt;
    try testing.expect(prompt_at < answer_at);
    // Lo que va antes de la respuesta (welcome, tarjeta del prompt).
    const head_end = std.mem.lastIndexOfScalar(u8, old_doc[0..answer_at], '\n').? + 1;
    const head = old_doc[0..head_end];

    try app.applyTerminalSize(30, 100);
    const wide = app.shell.transcript.items;
    try testing.expect(std.mem.startsWith(u8, wide, head));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, wide, "PREGUNTA-unica"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, wide, "RESP-uno"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, wide, "RESP-tres"));
    // A 100 columnas la respuesta cabe en un renglón (antes tenía varios).
    try testing.expect(std.mem.indexOf(u8, wide, "RESP-dos palabra") != null);
    const tail_old = old_doc[std.mem.indexOf(u8, old_doc, "RESP-tres").?..];
    const after_answer_old = tail_old[(std.mem.indexOfScalar(u8, tail_old, '\n') orelse return error.NoEnd) + 1 ..];

    // Otro cambio de ancho: lo que sigue a la respuesta (resumen del turno,
    // si hubo) tampoco se pierde.
    try app.applyTerminalSize(30, 50);
    const narrow = app.shell.transcript.items;
    try testing.expect(std.mem.startsWith(u8, narrow, head));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, narrow, "RESP-uno"));
    try testing.expect(std.mem.endsWith(u8, narrow, after_answer_old));
}

test "tras un cambio de ancho, el reconcile repinta también lo que va antes de la respuesta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const replies = [_]std.json.Value{try message(alloc, "assistant", ANSWER)};
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 30,
        .cols = 40,
        .start_row = 1,
        .reply_values = &replies,
        .frame_sink = wire.sink(),
    });
    defer app.deinit();
    try commitOnce(app);
    try typeText(app, "PREGUNTA-unica");
    try app.ingestByte('\r');
    try commitOnce(app);
    // Todo cabe en pantalla: nada está todavía en el historial.
    var vt = try vt_mod.Vt.init(alloc, 30, 40, true);
    try vt.feed(wire.bytes.items);
    try testing.expectEqual(@as(usize, 0), vt.scrollback.items.len);
    try testing.expect((try vt.findRow(alloc, "PREGUNTA-unica")) != null);

    const before = wire.bytes.items.len;
    try vt.resize(30, 100);
    try app.applyTerminalSize(30, 100);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
    // La tarjeta del prompt se repinta (antes el reconcile solo tenía la
    // respuesta: la borraba y no volvía).
    try testing.expect((try vt.findRow(alloc, "PREGUNTA-unica")) != null);
    try testing.expect((try vt.findRow(alloc, "RESP-uno")) != null);
    const sep = (try vt.lastSeparatorRow(alloc)).?;
    const all = try vt.history(alloc, sep - 1);
    var prompts: usize = 0;
    for (all) |line| {
        if (std.mem.indexOf(u8, line, "PREGUNTA-unica") != null) prompts += 1;
    }
    try testing.expectEqual(@as(usize, 1), prompts);
}

test "una respuesta que repite su primer párrafo no confunde el tramo del reflow" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const para = "PARRAFO-repetido PARRAFO-repetido PARRAFO-repetido PARRAFO-repetido PARRAFO-repetido";
    const replies = [_]std.json.Value{try message(alloc, "assistant", para ++ "\n\n" ++ para ++ "\n\nfin-unico")};
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 30,
        .cols = 100,
        .start_row = 1,
        .reply_values = &replies,
    });
    defer app.deinit();
    try commitOnce(app);
    try typeText(app, "repite");
    try app.ingestByte('\r');
    try commitOnce(app);
    try testing.expectEqual(@as(usize, 10), std.mem.count(u8, app.shell.transcript.items, "PARRAFO-repetido"));
    try app.applyTerminalSize(30, 60);
    try app.applyTerminalSize(30, 90);
    const doc = app.shell.transcript.items;
    try testing.expectEqual(@as(usize, 10), std.mem.count(u8, doc, "PARRAFO-repetido"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc, "fin-unico"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc, "repite"));
}

/// Sonda de tamaño que cambia el ancho cuando la respuesta está a medio
/// escribir (el pacer pinta un frame por bloque).
const MidAnswerProbe = struct {
    app: ?*app_mod.ThriftyApp = null,
    flipped: bool = false,

    fn read(ctx: *anyopaque) ?app_mod.Layout {
        const self: *MidAnswerProbe = @ptrCast(@alignCast(ctx));
        const app = self.app orelse return null;
        const doc = app.shell.transcript.items;
        if (!self.flipped and std.mem.indexOf(u8, doc, "LARGA-01 ") != null and
            std.mem.indexOf(u8, doc, "LARGA-40 ") == null) self.flipped = true;
        return tui.terminal.layoutFromSize(40, if (self.flipped) 90 else 60, 4) catch null;
    }
};

test "un resize mientras el pacer escribe la respuesta no repite filas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var long: std.ArrayList(u8) = .empty;
    for (1..41) |i| try long.print(alloc, "- LARGA-{d:0>2} punto de la lista\n", .{i});
    const replies = [_]std.json.Value{try message(alloc, "assistant", long.items)};
    var probe: MidAnswerProbe = .{};
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 40,
        .cols = 60,
        .start_row = 1,
        .reply_values = &replies,
        .size_probe = .{ .ctx = &probe, .read = MidAnswerProbe.read },
    });
    defer app.deinit();
    probe.app = app;
    try commitOnce(app);
    try typeText(app, "lista larga");
    try app.ingestByte('\r');
    try commitOnce(app);
    // El cambio de ancho llegó con la respuesta a medias.
    try testing.expect(probe.flipped);
    const doc = app.shell.transcript.items;
    for (1..41) |i| {
        const name = try std.fmt.allocPrint(alloc, "LARGA-{d:0>2} ", .{i});
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc, name));
    }
    // La respuesta quedó envuelta al ancho nuevo.
    try testing.expectEqual(@as(u16, 90), app.answer_reflow_state.cols);
}
