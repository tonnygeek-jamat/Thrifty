//! CONTRATO unit:tui-resize-terminales — el reconcile de un resize (y el de
//! ctrl+l, ctrl+o o fg) sabe qué hace CADA terminal con la pantalla y no
//! pierde, repite ni ensucia filas del historial.
//!
//! El reconcile borra la pantalla visible y repinta el documento que sigue a
//! la vista; si cree que hay menos filas del documento de las que hay, el
//! borrado se come filas que no están en ningún otro lado, y si cree que hay
//! más, repite filas que ya están en el historial. Cada terminal cambia la
//! pantalla a su manera (citas en tests/vt_scrollback.zig):
//! - tmux: crecer baja filas del historial; encoger come primero las filas
//!   bajo el cursor (la barra de estado); angostar parte filas y ancla abajo.
//! - iTerm2: re-envuelve siempre y llena la pantalla desde abajo: crecer baja
//!   filas del historial esté donde esté el cursor, y encoger una sesión
//!   corta también las baja.
//! - Ghostty (Thrifty reposa en ?7l): sin reflow; crecer agrega filas en
//!   blanco abajo (el cursor nunca está en la última fila); encoger quita
//!   primero filas sin texto del fondo.
//! - Desconocido: lo más conservador (repetir antes que perder): asume que
//!   crecer bajó filas, que encoger se comió las de bajo el cursor y, si el
//!   ancho cambió, repinta desde la primera línea que el terminal pudo dejar
//!   a la vista, re-envolviera o no. Dos rincones quedan fuera a propósito:
//!   un iTerm2 sin detectar (sin TERM_PROGRAM ni XTVERSION) que baja filas
//!   al ENCOGER una sesión corta, y un terminal que NO baja filas al crecer
//!   más que una sesión corta: el empuje que salva el historial del shell en
//!   los que sí las bajan sube ahí filas de la conversación y de la banda.
//!   (Ronda 4: el binario mide el cursor tras el resize y esos rincones
//!   quedan para cuando el terminal no contesta; ver tui-resize-medido.)
//!
//! Y lo que arreglan estos contratos:
//! - P1: con la conversación más corta que la pantalla, crecer borraba las
//!   filas del shell de antes de la sesión que el terminal baja del
//!   historial (seq 141-150 y los avisos de Grepy en el arnés).
//! - P3: tras un reconcile con filas libres (ctrl+l, cerrar ctrl+o, resize,
//!   fg) el footer flotaba sobre el fondo hasta el siguiente prompt; ahora
//!   la banda sigue asentada y las filas libres quedan entre ambos.
//! - P4: un cambio de ancho con la respuesta en pantalla repetía (o perdía)
//!   tantas filas como cambiaba el alto de la respuesta re-envuelta: el
//!   replay se elige ahora por POSICIÓN en el documento, midiendo la
//!   respuesta como el terminal la tiene pintada.
//! - P5: modelos por terminal (TERM_PROGRAM) fuera de tmux.
const std = @import("std");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
const vt_mod = @import("test_vt");
const testing = std.testing;
const Kind = tui.resize_model.Kind;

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

/// Salida de `writeLaunchScrollbackPush` (el empuje del arranque del binario).
const Buf = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn write(self: *Buf, data: []const u8) void {
        self.bytes.appendSlice(self.alloc, data) catch {};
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

/// El terminal del contrato.
const Term = enum { tmux, iterm2, ghostty };

fn termVt(alloc: std.mem.Allocator, term: Term, rows: u16, cols: u16) !vt_mod.Vt {
    var vt = try vt_mod.Vt.init(alloc, rows, cols, true);
    switch (term) {
        .tmux => {
            vt.scroll_on_clear = true;
            vt.reflow_narrow = true;
        },
        .iterm2 => vt.resize_model = .iterm2,
        .ghostty => vt.resize_model = .ghostty,
    }
    return vt;
}

/// Un caso: el terminal real (el VT) y lo que la sesión sabe de él. `exact`:
/// cada fila exactamente una vez; si no (terminal desconocido), al menos una.
const Case = struct {
    term: Term,
    kind: Kind,
    exact: bool,
    name: []const u8,
};

const exact_cases = [_]Case{
    .{ .term = .tmux, .kind = .tmux, .exact = true, .name = "tmux" },
    .{ .term = .iterm2, .kind = .iterm2, .exact = true, .name = "iTerm2" },
    .{ .term = .ghostty, .kind = .ghostty, .exact = true, .name = "Ghostty" },
};

const unknown_cases = [_]Case{
    .{ .term = .tmux, .kind = .unknown, .exact = false, .name = "desconocido en tmux" },
    .{ .term = .iterm2, .kind = .unknown, .exact = false, .name = "desconocido en iTerm2" },
    .{ .term = .ghostty, .kind = .unknown, .exact = false, .name = "desconocido en Ghostty" },
};

fn appFor(alloc: std.mem.Allocator, wire: *Wire, case: Case, rows: u16, cols: u16, replies: []const std.json.Value) !*app_mod.ThriftyApp {
    return app_mod.ThriftyApp.init(alloc, .{
        .rows = rows,
        .cols = cols,
        .start_row = 1,
        .tmux = case.kind == .tmux,
        .terminal = if (case.kind == .tmux) .unknown else case.kind,
        .reply_values = replies,
        .frame_sink = wire.sink(),
    });
}

/// El shell antes de la sesión: `n` filas «pre-NN» y el empuje del
/// arranque del binario (las filas sobre el cursor al historial, el cursor
/// en home).
fn shellBefore(alloc: std.mem.Allocator, vt: *vt_mod.Vt, n: usize) !void {
    for (1..n + 1) |i| try vt.feed(try std.fmt.allocPrint(alloc, "pre-{d:0>2}\r\n", .{i}));
    var push: Buf = .{ .alloc = alloc };
    tui.startup_probe.writeLaunchScrollbackPush(&push, vt.rows, vt.row);
    try vt.feed(push.bytes.items);
}

fn resizeBoth(app: *app_mod.ThriftyApp, wire: *Wire, vt: *vt_mod.Vt, rows: u16, cols: u16) !void {
    const before = wire.bytes.items.len;
    try vt.resize(rows, cols);
    try app.applyTerminalSize(rows, cols);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
}

fn keys(app: *app_mod.ThriftyApp, wire: *Wire, vt: *vt_mod.Vt, bytes: []const u8) !void {
    const before = wire.bytes.items.len;
    for (bytes) |b| try app.ingestByte(b);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
}

fn isBandRow(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    return std.mem.startsWith(u8, t, "────") or std.mem.eql(u8, t, "┃") or
        std.mem.indexOf(u8, t, "esc to interrupt") != null or std.mem.startsWith(u8, t, "ask ·");
}

fn countWith(lines: []const []const u8, needle: []const u8, whole: bool) usize {
    var n: usize = 0;
    for (lines) |line| {
        const hit = if (whole) std.mem.eql(u8, line, needle) else std.mem.indexOf(u8, line, needle) != null;
        if (hit) n += 1;
    }
    return n;
}

fn firstWith(lines: []const []const u8, needle: []const u8, whole: bool) ?usize {
    for (lines, 0..) |line, i| {
        const hit = if (whole) std.mem.eql(u8, line, needle) else std.mem.indexOf(u8, line, needle) != null;
        if (hit) return i;
    }
    return null;
}

/// Historial + pantalla sobre el footer: cada marca una vez (`exact`) o al
/// menos una, en orden; nada de la banda en el historial y sin dos filas en
/// blanco seguidas desde la primera marca. `whole`: la marca es la fila
/// entera.
fn expectMarks(alloc: std.mem.Allocator, vt: *vt_mod.Vt, marks: []const []const u8, whole: bool, exact: bool, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)) orelse {
        std.debug.print("\n--- {s}: sin footer en pantalla\n", .{what});
        return error.NoFooter;
    };
    const all = try vt.history(alloc, sep - 1);
    var last: usize = 0;
    for (marks) |m| {
        const n = countWith(all, m, whole);
        const at = firstWith(all, m, whole) orelse 0;
        if (n == 0 or (exact and n != 1) or at < last) {
            std.debug.print("\n--- {s}: «{s}» aparece {d} veces (primera en la fila {d}):\n", .{ what, m, n, at });
            vt_mod.dump(all, 0, all.len);
            return error.HistoryNotIntact;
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
    const first = firstWith(all, marks[0], whole) orelse 0;
    var end = all.len;
    while (end > first and all[end - 1].len == 0) end -= 1;
    if (vt_mod.blankRun(all[first..end], 2)) |gap| {
        std.debug.print("\n--- {s}: dos filas en blanco seguidas (fila {d}):\n", .{ what, first + gap });
        vt_mod.dump(all, first, end);
        return error.GapInHistory;
    }
    try testing.expectEqual(@as(usize, 0), vt.clear_pushes);
}

/// La franja al fondo: separador en rows-3 y la barra de estado en la última
/// fila.
fn expectFooterAtBottom(alloc: std.mem.Allocator, vt: *vt_mod.Vt, what: []const u8) !void {
    return expectFooterPlaced(alloc, vt, true, what);
}

/// Con `strict`, como expectFooterAtBottom. Si no, también vale la banda
/// pegada al documento con todo en blanco debajo: cuando el hueco libre
/// sería mayor que el documento a la vista (tras encoger mucho, tras crecer
/// en Ghostty, que no baja filas, o tras ensanchar una respuesta que ocupa
/// menos filas) un encogido siguiente lo subiría al historial, y la banda
/// sigue al documento.
fn expectFooterPlaced(alloc: std.mem.Allocator, vt: *vt_mod.Vt, strict: bool, what: []const u8) !void {
    const sep_opt = try vt.lastSeparatorRow(alloc);
    var ok = false;
    if (sep_opt) |sep| {
        ok = sep == vt.rows - 3 and (try vt.rowText(alloc, vt.rows)).len > 0;
        if (!ok and !strict) {
            ok = sep + 3 <= vt.rows and (try vt.rowText(alloc, sep + 3)).len > 0 and
                (sep < 3 or (try vt.rowText(alloc, sep - 1)).len > 0 or (try vt.rowText(alloc, sep - 2)).len > 0);
            var r: u16 = sep + 4;
            while (ok and r <= vt.rows) : (r += 1) {
                if ((try vt.rowText(alloc, r)).len > 0) ok = false;
            }
        }
    }
    if (!ok) {
        std.debug.print("\n--- {s}: el footer no está en las últimas filas{s}:\n", .{ what, if (strict) "" else " ni pegado al documento" });
        var r: u16 = 1;
        while (r <= vt.rows) : (r += 1) std.debug.print("{d:>4}|{s}\n", .{ r, try vt.rowText(alloc, r) });
        return error.FooterNotAtBottom;
    }
}

fn numbered(alloc: std.mem.Allocator, comptime fmt: []const u8, n: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (1..n + 1) |i| try out.append(alloc, try std.fmt.allocPrint(alloc, fmt, .{i}));
    return out.toOwnedSlice(alloc);
}

// ---------- el VT de prueba: iTerm2 ----------

test "VT iTerm2: crecer baja filas del historial aunque el cursor esté arriba" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try termVt(alloc, .iterm2, 5, 20);
    for (1..11) |i| try vt.feed(try std.fmt.allocPrint(alloc, "L{d}\r\n", .{i}));
    try testing.expectEqual(@as(usize, 6), vt.scrollback.items.len);
    try vt.feed("\x1b[2;1H");
    try vt.resize(8, 20);
    // Las últimas 8 filas de [historial, L7..L10, fila del cursor]: L4..L10.
    try testing.expectEqualStrings("L4", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("L10", try vt.rowText(alloc, 7));
    try testing.expectEqual(@as(usize, 3), vt.scrollback.items.len);
    // El cursor sigue a su línea (L8).
    try testing.expectEqual(@as(u16, 5), vt.row);
}

test "VT iTerm2: encoger con la última fila usada sobre el alto nuevo baja filas del historial" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try termVt(alloc, .iterm2, 10, 20);
    for (1..14) |i| try vt.feed(try std.fmt.allocPrint(alloc, "L{d}\r\n", .{i}));
    // Historial L1..L4; la pantalla se borra (ED 0 desde home, sin empujar).
    try testing.expectEqual(@as(usize, 4), vt.scrollback.items.len);
    try vt.feed("\x1b[H\x1b[Ja\r\nb\r\nc\r\nd\r\ne\r\nf");
    // U = 6 (f, con el cursor); encoger 2 (menos que U) y U < 8: la última
    // fila usada cae en la última fila nueva y arriba bajan L3 y L4.
    try vt.resize(8, 20);
    try testing.expectEqualStrings("L3", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("a", try vt.rowText(alloc, 3));
    try testing.expectEqualStrings("f", try vt.rowText(alloc, 8));
    try testing.expectEqual(@as(usize, 2), vt.scrollback.items.len);
    try testing.expectEqual(@as(u16, 8), vt.row);
    // Encoger tanto o más que U no mueve nada.
    try vt.resize(14, 20);
    try vt.feed("\x1b[H\x1b[Jx\r\ny");
    try vt.resize(4, 20);
    try testing.expectEqualStrings("x", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("y", try vt.rowText(alloc, 2));
}

test "VT iTerm2: con la banda al fondo, encoger sube las filas de arriba" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try termVt(alloc, .iterm2, 6, 20);
    try vt.feed("L1\r\nL2\r\nL3\r\nL4\r\nL5\r\npie");
    try vt.resize(4, 20);
    try testing.expectEqualStrings("L3", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("pie", try vt.rowText(alloc, 4));
    try testing.expectEqual(@as(usize, 2), vt.scrollback.items.len);
    try testing.expectEqualStrings("L2", vt.scrollback.items[1]);
}

test "VT iTerm2: angostar parte las filas duras y re-envuelve las suaves; ensanchar las vuelve a unir" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try termVt(alloc, .iterm2, 6, 10);
    // Una línea suave de 12 (dos filas), una dura de 8 y una dura de 10
    // pintada sin autowrap en la última fila.
    try vt.feed("abcdefghijXY\r\n12345678\r\n\x1b[?7l\x1b[6;1H──────────\x1b[5;1H");
    try testing.expect(vt.rowWrapped(1));
    try testing.expect(!vt.rowWrapped(2));
    try vt.resize(6, 5);
    // [abcde fghij XY][12345 678][][][───── ─────]: 9 filas, quedan las 6
    // de abajo.
    try testing.expectEqualStrings("12345", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("678", try vt.rowText(alloc, 2));
    try testing.expectEqualStrings("─────", try vt.rowText(alloc, 5));
    try testing.expectEqualStrings("─────", try vt.rowText(alloc, 6));
    try testing.expectEqual(@as(usize, 3), vt.scrollback.items.len);
    try testing.expectEqualStrings("XY", vt.scrollback.items[2]);
    try vt.resize(6, 10);
    try testing.expectEqual(@as(usize, 0), vt.scrollback.items.len);
    try testing.expectEqualStrings("abcdefghij", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("XY", try vt.rowText(alloc, 2));
    try testing.expectEqualStrings("12345678", try vt.rowText(alloc, 3));
    try testing.expectEqualStrings("──────────", try vt.rowText(alloc, 6));
}

// ---------- el VT de prueba: Ghostty ----------

test "VT Ghostty: crecer con el cursor fuera de la última fila agrega filas en blanco abajo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try termVt(alloc, .ghostty, 5, 20);
    for (1..11) |i| try vt.feed(try std.fmt.allocPrint(alloc, "L{d}\r\n", .{i}));
    try vt.feed("\x1b[2;1H");
    try vt.resize(8, 20);
    try testing.expectEqualStrings("L7", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("", try vt.rowText(alloc, 8));
    try testing.expectEqual(@as(usize, 6), vt.scrollback.items.len);
    try testing.expectEqual(@as(u16, 2), vt.row);
}

test "VT Ghostty: con el cursor en la última fila, crecer baja filas del historial" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try termVt(alloc, .ghostty, 5, 20);
    for (1..11) |i| try vt.feed(try std.fmt.allocPrint(alloc, "L{d}\r\n", .{i}));
    try testing.expectEqual(@as(u16, 5), vt.row);
    try vt.resize(8, 20);
    try testing.expectEqualStrings("L4", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("L10", try vt.rowText(alloc, 7));
    try testing.expectEqual(@as(usize, 3), vt.scrollback.items.len);
    try testing.expectEqual(@as(u16, 8), vt.row);
}

test "VT Ghostty: encoger quita filas sin texto del fondo y después sube las de arriba" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try termVt(alloc, .ghostty, 6, 20);
    try vt.feed("a\r\nb\r\nc");
    try vt.resize(2, 20);
    // Tres filas vacías del fondo se van; falta una: «a» sube.
    try testing.expectEqualStrings("b", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("c", try vt.rowText(alloc, 2));
    try testing.expectEqual(@as(usize, 1), vt.scrollback.items.len);
    try testing.expectEqual(@as(u16, 2), vt.row);
    // Un espacio escrito es texto: esa fila no se quita.
    var vt2 = try termVt(alloc, .ghostty, 4, 20);
    try vt2.feed("a\r\nb\x1b[4;1H \x1b[2;1H");
    try vt2.resize(3, 20);
    try testing.expectEqualStrings("b", try vt2.rowText(alloc, 1));
    try testing.expectEqual(@as(usize, 1), vt2.scrollback.items.len);
}

test "VT Ghostty: angostar sin reflow corta la pantalla y el historial" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var vt = try termVt(alloc, .ghostty, 3, 10);
    try vt.feed("0123456789\r\n\r\n\r\n\x1b[?7l\x1b[1;1Habcdefghij\x1b[3;1H");
    try testing.expectEqual(@as(usize, 1), vt.scrollback.items.len);
    try vt.resize(3, 6);
    try testing.expectEqualStrings("abcdef", try vt.rowText(alloc, 1));
    try testing.expectEqualStrings("012345", vt.scrollback.items[0]);
    try testing.expectEqual(@as(u16, 3), vt.row);
}

// ---------- el terminal, según el entorno ----------

test "el terminal se deduce de TMUX, TERM, TERM_PROGRAM y LC_TERMINAL" {
    const detect = tui.resize_model.detect;
    try testing.expectEqual(Kind.tmux, detect(.{ .tmux = true, .term_program = "iTerm.app" }));
    try testing.expectEqual(Kind.tmux, detect(.{ .term = "screen-256color", .term_program = "iTerm.app" }));
    try testing.expectEqual(Kind.tmux, detect(.{ .term = "tmux-256color" }));
    try testing.expectEqual(Kind.tmux, detect(.{ .term_program = "tmux" }));
    try testing.expectEqual(Kind.iterm2, detect(.{ .term = "xterm-256color", .term_program = "iTerm.app" }));
    try testing.expectEqual(Kind.ghostty, detect(.{ .term = "xterm-ghostty", .term_program = "ghostty" }));
    try testing.expectEqual(Kind.ghostty, detect(.{ .term = "xterm-ghostty" }));
    try testing.expectEqual(Kind.apple_terminal, detect(.{ .term_program = "Apple_Terminal" }));
    // Ronda 4 (F3): LC_TERMINAL solo ya no elige iTerm2. Un panel de tmux
    // conserva el LC_TERMINAL=iTerm2 del cliente y el ssh de macOS lo
    // reenvía, así que elegía el modelo de iTerm2 para una grilla de tmux;
    // por ssh desde iTerm2 lo identifica XTVERSION (contrato
    // tui-resize-medido).
    try testing.expectEqual(Kind.unknown, detect(.{ .term = "xterm-256color", .lc_terminal = "iTerm2" }));
    try testing.expectEqual(Kind.unknown, detect(.{ .term = "xterm-256color" }));
    try testing.expectEqual(Kind.unknown, detect(.{ .term_program = "vscode" }));
    try testing.expectEqual(Kind.unknown, detect(.{}));
}

// ---------- P1: lo del shell que el terminal baja al crecer ----------

/// Sesión corta (welcome + 6 filas) tras 40 filas del shell; crece y vuelve.
fn shortSessionGrow(case: Case) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    var vt = try termVt(alloc, case.term, 20, 60);
    try shellBefore(alloc, &vt, 40);
    const app = try appFor(alloc, &wire, case, 20, 60, &.{});
    defer app.deinit();
    try commitOnce(app);
    try writeDoc(app, alloc, "doc-01\ndoc-02\ndoc-03\ndoc-04\ndoc-05\ndoc-06\n");
    try commitOnce(app);
    try vt.feed(wire.bytes.items);
    var marks: std.ArrayList([]const u8) = .empty;
    try marks.appendSlice(alloc, try numbered(alloc, "pre-{d:0>2}", 40));
    try marks.appendSlice(alloc, try numbered(alloc, "doc-{d:0>2}", 6));
    try expectMarks(alloc, &vt, marks.items, true, true, "antes de crecer");

    const what_grow = try std.fmt.allocPrint(alloc, "{s}: tras crecer", .{case.name});
    try resizeBoth(app, &wire, &vt, 26, 60);
    try expectMarks(alloc, &vt, marks.items[0..40], true, true, what_grow);
    try expectMarks(alloc, &vt, marks.items[40..], true, case.exact, what_grow);
    const what_back = try std.fmt.allocPrint(alloc, "{s}: tras volver", .{case.name});
    try resizeBoth(app, &wire, &vt, 20, 60);
    try expectMarks(alloc, &vt, marks.items[0..40], true, true, what_back);
    try expectMarks(alloc, &vt, marks.items[40..], true, case.exact, what_back);
    // La conversación corta sigue pegada a su borde: la banda la sigue.
    const sep = (try vt.lastSeparatorRow(alloc)).?;
    try testing.expect(sep < vt.rows - 3);
}

test "P1: crecer con la conversación corta no borra el historial previo del shell (tmux, iTerm2, Ghostty)" {
    for (exact_cases) |case| try shortSessionGrow(case);
}

test "P1: terminal desconocido: crecer con la conversación corta tampoco borra el historial previo" {
    // iTerm2 sin detectar baja filas también al ENCOGER la sesión corta: fuera
    // (ver el encabezado).
    try shortSessionGrow(unknown_cases[0]);
    try shortSessionGrow(unknown_cases[2]);
}

// ---------- la banda asentada en cada terminal ----------

const ROWS: u16 = 16;
const COLS: u16 = 60;
const DOC_LINES = 30;

fn seatedApp(alloc: std.mem.Allocator, wire: *Wire, case: Case) !*app_mod.ThriftyApp {
    const app = try appFor(alloc, wire, case, ROWS, COLS, &.{});
    errdefer app.deinit();
    try commitOnce(app);
    var doc: std.ArrayList(u8) = .empty;
    for (1..DOC_LINES + 1) |i| try doc.print(alloc, "fila-{d:0>2}\n", .{i});
    try writeDoc(app, alloc, doc.items);
    try commitOnce(app);
    return app;
}

fn seatedResizes(case: Case) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try seatedApp(alloc, &wire, case);
    defer app.deinit();
    var vt = try termVt(alloc, case.term, ROWS, COLS);
    try vt.feed(wire.bytes.items);
    const marks = try numbered(alloc, "fila-{d:0>2}", DOC_LINES);
    try expectMarks(alloc, &vt, marks, true, true, "antes");
    const steps = [_][2]u16{
        .{ ROWS + 6, COLS }, // crecer
        .{ ROWS - 5, COLS }, // encoger
        .{ ROWS, COLS }, // volver
        .{ ROWS, COLS - 16 }, // angostar
        .{ ROWS, COLS }, // ensanchar
        .{ ROWS - 4, COLS - 12 }, // encoger y angostar
        .{ ROWS + 2, COLS }, // crecer y ensanchar
    };
    for (steps) |s| {
        try resizeBoth(app, &wire, &vt, s[0], s[1]);
        const what = try std.fmt.allocPrint(alloc, "{s}: tras {d}x{d}", .{ case.name, s[1], s[0] });
        try expectMarks(alloc, &vt, marks, true, case.exact, what);
        try expectFooterPlaced(alloc, &vt, false, what);
    }
}

test "banda asentada: crecer, encoger, angostar, ensanchar y ambos no pierden ni repiten filas (tmux, iTerm2, Ghostty)" {
    for (exact_cases) |case| try seatedResizes(case);
}

test "banda asentada en un terminal desconocido: los mismos resizes no pierden filas (tmux, iTerm2, Ghostty)" {
    for (unknown_cases) |case| try seatedResizes(case);
}

// ---------- P3: el footer sigue al fondo tras un reconcile con filas libres ----------

const NoSuspend = struct {
    calls: usize = 0,
    fn suspendNow(ctx: *anyopaque) void {
        const self: *NoSuspend = @ptrCast(@alignCast(ctx));
        self.calls += 1;
    }
};

fn freeRowsReconciles(case: Case) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    var stub: NoSuspend = .{};
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = ROWS,
        .cols = COLS,
        .start_row = 1,
        .tmux = case.kind == .tmux,
        .terminal = if (case.kind == .tmux) .unknown else case.kind,
        .frame_sink = wire.sink(),
        .job_control = .{ .ctx = &stub, .suspend_now = NoSuspend.suspendNow },
    });
    defer app.deinit();
    try commitOnce(app);
    var doc: std.ArrayList(u8) = .empty;
    for (1..DOC_LINES + 1) |i| try doc.print(alloc, "fila-{d:0>2}\n", .{i});
    try writeDoc(app, alloc, doc.items);
    try commitOnce(app);
    // La banda asentada crece (aire + Thinking) y encoge: 2 filas libres.
    app.thinking = true;
    try commitOnce(app);
    app.thinking = false;
    try commitOnce(app);
    var vt = try termVt(alloc, case.term, ROWS, COLS);
    try vt.feed(wire.bytes.items);
    const marks = try numbered(alloc, "fila-{d:0>2}", DOC_LINES);
    try expectFooterAtBottom(alloc, &vt, "con filas libres");
    try testing.expectEqual(@as(u16, 2), app.inlineOwnedTopForTesting() - app.inlineDocEdgeForTesting());

    try keys(app, &wire, &vt, "\x0c");
    const what1 = try std.fmt.allocPrint(alloc, "{s}: tras ctrl+l", .{case.name});
    try expectMarks(alloc, &vt, marks, true, true, what1);
    try expectFooterAtBottom(alloc, &vt, what1);
    // La banda sigue asentada: las filas libres quedan entre el documento y
    // la banda.
    try testing.expectEqual(@as(u16, 2), app.inlineOwnedTopForTesting() - app.inlineDocEdgeForTesting());
    try keys(app, &wire, &vt, "\x0c");
    const what2 = try std.fmt.allocPrint(alloc, "{s}: tras el segundo ctrl+l", .{case.name});
    try expectMarks(alloc, &vt, marks, true, true, what2);
    try expectFooterAtBottom(alloc, &vt, what2);

    // fg: el ciclo de Ctrl-Z vuelve con un reconcile.
    try keys(app, &wire, &vt, "\x1a");
    try testing.expectEqual(@as(usize, 1), stub.calls);
    const what3 = try std.fmt.allocPrint(alloc, "{s}: tras fg", .{case.name});
    try expectMarks(alloc, &vt, marks, true, true, what3);
    try expectFooterAtBottom(alloc, &vt, what3);

    // Un resize solo de alto, con las filas libres, y de vuelta.
    try resizeBoth(app, &wire, &vt, ROWS - 3, COLS);
    const what4 = try std.fmt.allocPrint(alloc, "{s}: tras encoger con filas libres", .{case.name});
    try expectMarks(alloc, &vt, marks, true, true, what4);
    try expectFooterAtBottom(alloc, &vt, what4);
    try resizeBoth(app, &wire, &vt, ROWS, COLS);
    const what5 = try std.fmt.allocPrint(alloc, "{s}: tras volver a crecer", .{case.name});
    try expectMarks(alloc, &vt, marks, true, true, what5);
    try expectFooterAtBottom(alloc, &vt, what5);

    // La línea siguiente ocupa la primera fila libre, pegada al documento.
    const before = wire.bytes.items.len;
    try writeDoc(app, alloc, "fila-31\n");
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
    const all = try vt.history(alloc, (try vt.lastSeparatorRow(alloc)).? - 1);
    const at = firstWith(all, "fila-31", true) orelse return error.NoLine;
    try testing.expectEqualStrings("fila-30", all[at - 1]);
    try expectFooterAtBottom(alloc, &vt, "tras la línea siguiente");
}

test "P3: con filas libres, ctrl+l, fg y un resize dejan el footer al fondo y dos seguidos no repiten filas" {
    for (exact_cases) |case| try freeRowsReconciles(case);
}

// ---------- P4: cambio de ancho con la respuesta en pantalla ----------

/// Seis párrafos de 56 columnas: a 60 columnas (58 sin el margen) un
/// renglón cada uno, a 48 o 52 dos. Abren con ANS-k-ini y cierran con Zk,
/// en las últimas columnas: el corte mecánico de un terminal que parte la
/// fila dura (tmux, iTerm2) nunca parte la marca.
fn answerText(alloc: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (1..7) |i| {
        if (i > 1) try out.appendSlice(alloc, "\n\n");
        try out.print(alloc, "ANS-{d}-ini revisé el umbral del inventario y todo bien Z{d}", .{ i, i });
    }
    return out.toOwnedSlice(alloc);
}

/// Como expectMarks, pero una línea que el borde de arriba cortó se repinta
/// entera (P4: repetir unas filas antes que perderlas): una marca puede
/// repetirse justo en el borde del historial (cada aparición a lo sumo a
/// dos filas de la anterior), y entre todas las marcas, una repetición por
/// resize como mucho.
fn expectMarksCut(alloc: std.mem.Allocator, vt: *vt_mod.Vt, marks: []const []const u8, max_cuts: usize, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)) orelse return error.NoFooter;
    const all = try vt.history(alloc, sep - 1);
    var repeats: usize = 0;
    for (marks) |m| {
        const n = countWith(all, m, false);
        var ok = n >= 1;
        if (n > 1) {
            var prev = firstWith(all, m, false).?;
            var k: usize = 1;
            while (k < n) : (k += 1) {
                const next = (firstWith(all[prev + 1 ..], m, false) orelse 0) + prev + 1;
                if (next - prev > 2) ok = false;
                prev = next;
            }
            repeats += n - 1;
        }
        if (!ok) {
            std.debug.print("\n--- {s}: «{s}» aparece {d} veces (primera en la fila {d}):\n", .{ what, m, n, firstWith(all, m, false) orelse 0 });
            vt_mod.dump(all, 0, all.len);
            return error.HistoryNotIntact;
        }
    }
    if (repeats > max_cuts) {
        std.debug.print("\n--- {s}: {d} filas repetidas (como mucho {d}):\n", .{ what, repeats, max_cuts });
        vt_mod.dump(all, 0, all.len);
        return error.TooManyRepeats;
    }
    // Lo demás como siempre (orden, banda, huecos), sin exigir una sola vez.
    try expectMarks(alloc, vt, marks, false, false, what);
}

fn answerWidthChange(case: Case) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const replies = [_]std.json.Value{try message(alloc, "assistant", try answerText(alloc))};
    const app = try appFor(alloc, &wire, case, 20, 60, &replies);
    defer app.deinit();
    try commitOnce(app);
    var warm: std.ArrayList(u8) = .empty;
    for (1..21) |i| try warm.print(alloc, "fila-{d:0>2}\n", .{i});
    try writeDoc(app, alloc, warm.items);
    try commitOnce(app);
    try typeText(app, "PREGUNTA-unica");
    try app.ingestByte('\r');
    try commitOnce(app);
    var vt = try termVt(alloc, case.term, 20, 60);
    try vt.feed(wire.bytes.items);
    var marks: std.ArrayList([]const u8) = .empty;
    try marks.appendSlice(alloc, try numbered(alloc, "fila-{d:0>2}", 20));
    try marks.append(alloc, "PREGUNTA-unica");
    for (1..7) |i| {
        try marks.append(alloc, try std.fmt.allocPrint(alloc, "ANS-{d}-ini", .{i}));
        try marks.append(alloc, try std.fmt.allocPrint(alloc, "Z{d}", .{i}));
    }
    try expectMarks(alloc, &vt, marks.items, false, true, "antes");
    // El ancho va y vuelve (el alto de la respuesta re-envuelta cambia).
    const widths = [_]u16{ 48, 60, 52, 60 };
    for (widths, 1..) |w, done| {
        try resizeBoth(app, &wire, &vt, 20, w);
        const what = try std.fmt.allocPrint(alloc, "{s}: tras pasar a {d} columnas", .{ case.name, w });
        if (case.exact) {
            try expectMarksCut(alloc, &vt, marks.items, done, what);
        } else {
            try expectMarks(alloc, &vt, marks.items, false, false, what);
        }
        try expectFooterPlaced(alloc, &vt, false, what);
        try testing.expectEqual(w, app.answer_reflow_state.cols);
    }
}

test "P4: un cambio de ancho con la respuesta en pantalla no pierde filas y solo repite la línea cortada (tmux, iTerm2, Ghostty)" {
    for (exact_cases) |case| try answerWidthChange(case);
}

test "P4: terminal desconocido: el cambio de ancho con la respuesta en pantalla no pierde filas" {
    for (unknown_cases) |case| try answerWidthChange(case);
}
