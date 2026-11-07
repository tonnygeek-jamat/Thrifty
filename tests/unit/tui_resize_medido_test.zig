//! CONTRATO unit:tui-resize-medido — ronda 4: tras un resize la app MIDE
//! dónde quedó el cursor (la sonda CPR etiquetada del arranque, como fx) y
//! con eso sabe cuántas filas del documento siguen a la vista, en vez de
//! adivinar lo que hizo el terminal.
//!
//! El reconcile borra la pantalla y repinta el documento que sigue a la
//! vista. Hasta la ronda 3 eso salía de un modelo por terminal, que falla
//! justo cuando el terminal hizo otra cosa:
//! - F1: una ráfaga de resizes (arrastrar la ventana): la app no ve todos
//!   los tamaños y el modelo de un solo paso borraba filas que tmux ya había
//!   bajado del historial.
//! - F5: a 4 filas el aviso nunca se pintaba y al volver se perdía una fila.
//! - F6: con el historial casi vacío (una pestaña nueva) el terminal baja
//!   menos filas de las que el modelo suponía y el empuje subía al
//!   historial la banda, filas en blanco y una copia de la conversación.
//! - F8: un terminal sin detectar que solo come filas en blanco al encoger
//!   repetía dos filas (el modelo conservador).
//! El terminal lleva el cursor con su línea en cualquier cambio, así que con
//! el caret medido las filas sobre la banda son exactas; solo queda saber si
//! re-envolvió (tmux e iTerm2 sí, Ghostty en reposo no, un desconocido se
//! mide de las dos maneras). La app espera a que el tamaño se asiente antes
//! de medir y no pinta nada en el medio; mide también el tamaño de la
//! grilla del terminal (un CPR en la esquina 999;999) y si no es el que dice
//! TIOCGWINSZ (tmux junta los resizes de un panel y lo avisa hasta 250 ms
//! después) espera al aviso.
//!
//! Sin respuesta (ssh lento) queda el modelo, que ante una ráfaga o la
//! pantalla de 4 filas repite antes que perder, y no empuja al historial más
//! filas del shell que las que el arranque subió.
//!
//! - F2/F3: XTVERSION (lo contesta quien de verdad recibe la salida: tmux
//!   contesta por sí mismo) elige el modelo; LC_TERMINAL solo ya no.
//! - F7: una tabla que pasa de cuadrícula a fichas con el ancho ya no hace
//!   perder los párrafos de después al volver a ensanchar.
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

fn writeDoc(app: *app_mod.ThriftyApp, alloc: std.mem.Allocator, text: []const u8) !void {
    try app.shell.writeTranscriptClassified(alloc, &app.metrics, text, true, .unknown_raw);
}

fn message(alloc: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(alloc, "role", .{ .string = role });
    try object.put(alloc, "content", .{ .string = content });
    return .{ .object = object };
}

/// El terminal del contrato. `blank_eater`: el de la ronda 2 «fuera de
/// tmux» (encoger solo come filas en blanco del fondo; crecer baja filas
/// del historial), que ningún modelo nombra.
const Term = enum { tmux, iterm2, ghostty, blank_eater };

fn termVt(alloc: std.mem.Allocator, term: Term, rows: u16, cols: u16) !vt_mod.Vt {
    var vt = try vt_mod.Vt.init(alloc, rows, cols, true);
    switch (term) {
        .tmux => {
            vt.scroll_on_clear = true;
            vt.reflow_narrow = true;
        },
        .iterm2 => vt.resize_model = .iterm2,
        .ghostty => vt.resize_model = .ghostty,
        .blank_eater => vt.eat_only_blank = true,
    }
    return vt;
}

/// Un caso: el terminal real (el VT) y lo que la sesión sabe de él.
/// `exact`: cada fila una sola vez; si no, al menos una (nunca se pierde).
const Case = struct {
    term: Term,
    kind: Kind,
    exact: bool,
    name: []const u8,
};

const measured_cases = [_]Case{
    .{ .term = .tmux, .kind = .tmux, .exact = true, .name = "tmux" },
    .{ .term = .iterm2, .kind = .iterm2, .exact = true, .name = "iTerm2" },
    .{ .term = .ghostty, .kind = .ghostty, .exact = true, .name = "Ghostty" },
    .{ .term = .tmux, .kind = .unknown, .exact = true, .name = "desconocido en tmux" },
    .{ .term = .blank_eater, .kind = .unknown, .exact = true, .name = "desconocido que come blancos" },
};

fn appFor(alloc: std.mem.Allocator, wire: *Wire, case: Case, rows: u16, cols: u16, replies: []const std.json.Value, measure: bool, launch_rows: ?u32) !*app_mod.ThriftyApp {
    return app_mod.ThriftyApp.init(alloc, .{
        .rows = rows,
        .cols = cols,
        .start_row = 1,
        .tmux = case.kind == .tmux,
        .terminal = if (case.kind == .tmux) .unknown else case.kind,
        .reply_values = replies,
        .frame_sink = wire.sink(),
        .resize_measure = measure,
        .launch_history_rows = launch_rows,
    });
}

/// El shell antes de la sesión: `n` filas «pre-NN» y el empuje del arranque
/// del binario (las filas sobre el cursor al historial, el cursor en home).
fn shellBefore(alloc: std.mem.Allocator, vt: *vt_mod.Vt, n: usize) !u32 {
    for (1..n + 1) |i| try vt.feed(try std.fmt.allocPrint(alloc, "pre-{d:0>2}\r\n", .{i}));
    var push: Buf = .{ .alloc = alloc };
    tui.startup_probe.writeLaunchScrollbackPush(&push, vt.rows, vt.row);
    const pushed = tui.startup_probe.launchPushCount(vt.rows, vt.row);
    try vt.feed(push.bytes.items);
    return pushed;
}

/// Lo que el terminal contestó, de vuelta a la app como entrada (como llega
/// por stdin en el binario).
fn deliverReplies(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp, vt: *vt_mod.Vt) !void {
    const reply = try alloc.dupe(u8, vt.replies.items);
    vt.replies.clearRetainingCapacity();
    for (reply) |b| try app.ingestByte(b);
}

/// El resize asentado: la app ya vio los tamaños que alcanzó a leer; el
/// frame siguiente solo pregunta dónde quedó el cursor, la respuesta del VT
/// vuelve como entrada (o la sonda vence sin respuesta) y el frame de
/// después repinta.
fn settle(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp, wire: *Wire, vt: *vt_mod.Vt, answer: bool) !void {
    // Una sonda vieja todavía en vuelo (de antes de otro resize) cuesta una
    // vuelta más: su respuesta se descarta y sale otra.
    var round: usize = 0;
    while (round < 6) : (round += 1) {
        const before = wire.bytes.items.len;
        try commitOnce(app);
        try vt.feed(wire.bytes.items[before..]);
        if (!app.resizeProbePendingForTesting()) return;
        if (answer) {
            try deliverReplies(alloc, app, vt);
        } else {
            vt.replies.clearRetainingCapacity();
            app.expireResizeProbeForTesting();
        }
    }
    return error.ProbeNeverSettled;
}

/// Una ráfaga: el terminal pasa por todos los tamaños; la app solo lee los
/// marcados en `seen` (TIOCGWINSZ por frame) y no pinta hasta que se asienta.
fn burst(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp, wire: *Wire, vt: *vt_mod.Vt, sizes: []const [2]u16, seen: []const bool, answer: bool) !void {
    for (sizes, seen) |s, see| {
        try vt.resize(s[0], s[1]);
        if (!see) continue;
        // El mismo tamaño que la app ya tenía: el binario solo ve el
        // SIGWINCH (la ráfaga volvió al tamaño de antes entre dos lecturas).
        if (s[0] == app.shell.layout.rows and s[1] == app.shell.layout.cols) {
            app.noteResizeSignal();
        } else {
            try app.applyTerminalSize(s[0], s[1]);
        }
    }
    try settle(alloc, app, wire, vt, answer);
}

/// Solo «─» (al menos 30): el separador de la banda (un renglón de una
/// tabla partido por el reflow también empieza con «─», pero trae «┬» o «╮»).
fn isSeparatorRow(t: []const u8) bool {
    if (t.len < 30 * "─".len) return false;
    var i: usize = 0;
    while (i < t.len) : (i += "─".len) {
        if (!std.mem.startsWith(u8, t[i..], "─")) return false;
    }
    return true;
}

fn isBandRow(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    return isSeparatorRow(t) or std.mem.eql(u8, t, "┃") or
        std.mem.indexOf(u8, t, "esc to interrupt") != null or std.mem.startsWith(u8, t, "ask ·") or
        std.mem.indexOf(u8, t, "Terminal too small") != null;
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
/// blanco seguidas desde la primera marca.
fn expectMarks(alloc: std.mem.Allocator, vt: *vt_mod.Vt, marks: []const []const u8, whole: bool, exact: bool, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)) orelse {
        std.debug.print("\n--- {s}: sin footer en pantalla\n", .{what});
        var r: u16 = 1;
        while (r <= vt.rows) : (r += 1) std.debug.print("{d:>4}|{s}\n", .{ r, try vt.rowText(alloc, r) });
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

/// La franja al fondo (separador en rows-3 y la barra de estado en la
/// última fila) o, sin `strict`, pegada al documento con todo en blanco
/// debajo (la regla de la ronda 3 cuando el hueco libre sería mayor que el
/// documento a la vista).
fn expectFooterPlaced(alloc: std.mem.Allocator, vt: *vt_mod.Vt, strict: bool, what: []const u8) !void {
    const sep_opt = try vt.lastSeparatorRow(alloc);
    var ok = false;
    if (sep_opt) |sep| {
        ok = sep == vt.rows - 3 and (try vt.rowText(alloc, vt.rows)).len > 0;
        if (!ok and !strict) {
            ok = sep + 3 <= vt.rows and (try vt.rowText(alloc, sep + 3)).len > 0;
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

const ROWS: u16 = 16;
const COLS: u16 = 60;
const DOC_LINES = 30;

fn seatedApp(alloc: std.mem.Allocator, wire: *Wire, case: Case, measure: bool) !*app_mod.ThriftyApp {
    const app = try appFor(alloc, wire, case, ROWS, COLS, &.{}, measure, null);
    errdefer app.deinit();
    try commitOnce(app);
    var doc: std.ArrayList(u8) = .empty;
    for (1..DOC_LINES + 1) |i| try doc.print(alloc, "fila-{d:0>2}\n", .{i});
    try writeDoc(app, alloc, doc.items);
    try commitOnce(app);
    return app;
}

// ---------- quién es el terminal ----------

test "F2/F3: XTVERSION elige el modelo (tmux contesta aunque el entorno diga otra cosa) y LC_TERMINAL solo ya no" {
    const detect = tui.resize_model.detect;
    // El arnés con `env -i` dentro de tmux: sin TMUX ni TERM_PROGRAM, tmux
    // contesta XTVERSION por sí mismo.
    try testing.expectEqual(Kind.tmux, detect(.{ .xtversion = "tmux 3.7c", .term = "xterm-256color" }));
    try testing.expectEqual(Kind.tmux, detect(.{ .xtversion = "tmux 3.7c", .term_program = "iTerm.app" }));
    try testing.expectEqual(Kind.iterm2, detect(.{ .xtversion = "iTerm2 3.5.11", .term = "xterm-256color" }));
    try testing.expectEqual(Kind.ghostty, detect(.{ .xtversion = "ghostty 1.1.3", .term = "xterm-256color" }));
    // Otro nombre: un terminal sin modelo, diga lo que diga el entorno.
    try testing.expectEqual(Kind.unknown, detect(.{ .xtversion = "WezTerm 20240203", .term_program = "iTerm.app" }));
    // Un multiplexor manda sobre lo que conteste el de afuera.
    try testing.expectEqual(Kind.tmux, detect(.{ .tmux = true, .xtversion = "iTerm2 3.5" }));
    try testing.expectEqual(Kind.tmux, detect(.{ .term = "screen-256color", .xtversion = "iTerm2 3.5" }));
    // iTerm2 → tmux (default-terminal xterm-256color) → ssh: el LC_TERMINAL
    // del cliente llega hasta Thrifty, pero la grilla es de tmux.
    try testing.expectEqual(Kind.unknown, detect(.{ .term = "xterm-256color", .lc_terminal = "iTerm2" }));
    try testing.expectEqual(Kind.iterm2, detect(.{ .term_program = "iTerm.app", .lc_terminal = "iTerm2" }));

    const find = tui.resize_model.findXtversionReply;
    const bytes = "x\x1bP>|tmux 3.7c\x1b\\y";
    const r = find(bytes).?;
    try testing.expectEqualStrings("tmux 3.7c", r.name);
    try testing.expectEqualStrings("x", bytes[0..r.start]);
    try testing.expectEqualStrings("y", bytes[r.end..]);
    try testing.expect(find("\x1b[12;1R") == null);
}

// ---------- F1: ráfagas de resizes ----------

const Burst = struct {
    sizes: []const [2]u16,
    seen: []const bool,
    name: []const u8,
    /// Angosta y vuelve a ensanchar. El modo tmux del VT parte las filas al
    /// angostar pero no las vuelve a unir al ensanchar (tmux sí): ahí la
    /// medida cuenta de más una fila partida de la banda y repite una del
    /// documento, nunca pierde. Lo exacto en tmux lo fija el e2e
    /// tui-resize-rafaga-tmux con un tmux de verdad.
    width: bool = false,
};

const bursts = [_]Burst{
    // X1: encoge, crece y vuelve en 20 ms; la app solo lee el último tamaño.
    .{ .sizes = &.{ .{ 11, 60 }, .{ 22, 60 }, .{ 16, 60 } }, .seen = &.{ false, false, true }, .name = "11-22-16, visto el último" },
    // Ve todos, sin pintar en el medio (espera a que se asiente).
    .{ .sizes = &.{ .{ 12, 60 }, .{ 20, 60 }, .{ 14, 60 } }, .seen = &.{ true, true, true }, .name = "12-20-14, vistos todos" },
    // La pantalla de 4 filas en el medio de la ráfaga.
    .{ .sizes = &.{ .{ 4, 60 }, .{ 16, 60 } }, .seen = &.{ false, true }, .name = "4 filas en el medio" },
    // Ancho y alto (Zb): ve uno del medio y el último (al final: en el VT de
    // tmux puede dejar una fila repetida).
    .{ .sizes = &.{ .{ 18, 44 }, .{ 12, 66 }, .{ 20, 50 }, .{ 16, 60 } }, .seen = &.{ false, true, false, true }, .name = "ancho y alto", .width = true },
};

fn seatedBursts(case: Case, answer: bool) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try seatedApp(alloc, &wire, case, true);
    defer app.deinit();
    var vt = try termVt(alloc, case.term, ROWS, COLS);
    try vt.feed(wire.bytes.items);
    const marks = try numbered(alloc, "fila-{d:0>2}", DOC_LINES);
    try expectMarks(alloc, &vt, marks, true, true, "antes");
    for (bursts) |b| {
        try burst(alloc, app, &wire, &vt, b.sizes, b.seen, answer);
        const what = try std.fmt.allocPrint(alloc, "{s}: ráfaga {s}{s}", .{ case.name, b.name, if (answer) "" else " (sin respuesta)" });
        const exact = answer and case.exact and !(b.width and case.term == .tmux);
        try expectMarks(alloc, &vt, marks, true, exact, what);
        try expectFooterPlaced(alloc, &vt, false, what);
    }
}

test "F1: una ráfaga de resizes que la app ve a medias, medida, no pierde ni repite filas" {
    for (measured_cases) |case| try seatedBursts(case, true);
}

test "F1: sin respuesta a la sonda, la ráfaga puede repetir filas pero nunca perderlas" {
    for (measured_cases) |case| try seatedBursts(case, false);
}

test "la sonda: una respuesta de antes de otro resize no cuenta y las teclas de alrededor llegan al composer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const case = measured_cases[0];
    const app = try seatedApp(alloc, &wire, case, true);
    defer app.deinit();
    var vt = try termVt(alloc, case.term, ROWS, COLS);
    try vt.feed(wire.bytes.items);
    const marks = try numbered(alloc, "fila-{d:0>2}", DOC_LINES);

    try vt.resize(11, COLS);
    try app.applyTerminalSize(11, COLS);
    const before = wire.bytes.items.len;
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
    try testing.expect(app.resizeProbePendingForTesting());
    // Una tecla antes de la respuesta.
    try app.ingestByte('x');
    // Otro resize antes de leer la respuesta: la que llega es del tamaño viejo.
    try vt.resize(19, COLS);
    try app.applyTerminalSize(19, COLS);
    try deliverReplies(alloc, app, &vt);
    try app.ingestByte('y');
    try settle(alloc, app, &wire, &vt, true);
    try expectMarks(alloc, &vt, marks, true, true, "tras la respuesta vieja");
    try expectFooterPlaced(alloc, &vt, false, "tras la respuesta vieja");
    try testing.expectEqualStrings("xy", app.composerTextForTesting());
}

test "F1: tmux avisa el tamaño tarde (junta los resizes 250 ms): con la grilla de otro tamaño no se repinta, y al llegar el aviso sí, exacto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const case = measured_cases[0];
    const app = try seatedApp(alloc, &wire, case, true);
    defer app.deinit();
    var vt = try termVt(alloc, case.term, ROWS, COLS);
    try vt.feed(wire.bytes.items);
    const marks = try numbered(alloc, "fila-{d:0>2}", DOC_LINES);
    // tmux: 16 -> 11 (avisado en el acto), 11 -> 22 -> 19 y 60 -> 50
    // columnas (en su grilla ya, el aviso todavía no llegó).
    try vt.resize(11, COLS);
    try app.applyTerminalSize(11, COLS);
    try vt.resize(22, COLS);
    try vt.resize(19, 50);
    var before = wire.bytes.items.len;
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
    try testing.expect(app.resizeProbePendingForTesting());
    try deliverReplies(alloc, app, &vt);
    // La grilla mide 19x50 y el tamaño dice 11x60: nada se repinta.
    before = wire.bytes.items.len;
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
    try deliverReplies(alloc, app, &vt);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
    try testing.expect(std.mem.indexOf(u8, wire.bytes.items[before..], "\x1b[2;1H\x1b[J") == null);
    // Llega el aviso: se mide de nuevo y se repinta una vez, exacto.
    try burst(alloc, app, &wire, &vt, &.{.{ 19, 50 }}, &.{true}, true);
    try expectMarks(alloc, &vt, marks, true, true, "tras el aviso tardío");
    try expectFooterPlaced(alloc, &vt, false, "tras el aviso tardío");
}

test "con resize_settle_ms nada se pinta mientras el tamaño cambia" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var wire: Wire = .{ .alloc = alloc };
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = ROWS,
        .cols = COLS,
        .start_row = 1,
        .tmux = true,
        .frame_sink = wire.sink(),
        .resize_settle_ms = 60,
    });
    defer app.deinit();
    try commitOnce(app);
    var doc: std.ArrayList(u8) = .empty;
    for (1..DOC_LINES + 1) |i| try doc.print(alloc, "fila-{d:0>2}\n", .{i});
    try writeDoc(app, alloc, doc.items);
    try commitOnce(app);
    var vt = try termVt(alloc, .tmux, ROWS, COLS);
    try vt.feed(wire.bytes.items);
    const marks = try numbered(alloc, "fila-{d:0>2}", DOC_LINES);

    const before = wire.bytes.items.len;
    try vt.resize(11, COLS);
    try app.applyTerminalSize(11, COLS);
    try commitOnce(app);
    try vt.resize(20, COLS);
    try app.applyTerminalSize(20, COLS);
    try commitOnce(app);
    try testing.expectEqual(before, wire.bytes.items.len);
    std.Io.sleep(threaded.io(), std.Io.Duration.fromMilliseconds(90), .awake) catch {};
    try commitOnce(app);
    try testing.expect(wire.bytes.items.len > before);
    try vt.feed(wire.bytes.items[before..]);
    // Sin la sonda (resize_measure apagado) la ráfaga cae en lo conservador.
    try expectMarks(alloc, &vt, marks, true, false, "tras asentarse");
    try expectFooterPlaced(alloc, &vt, false, "tras asentarse");
}

// ---------- F6: el historial casi vacío ----------

fn shallowShortSession(case: Case, answer: bool, cap: bool) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    var vt = try termVt(alloc, case.term, 20, COLS);
    // Una pestaña nueva: el prompt en la fila 2, una fila del shell arriba.
    const pushed = try shellBefore(alloc, &vt, 1);
    try testing.expectEqual(@as(u32, 1), pushed);
    const app = try appFor(alloc, &wire, case, 20, COLS, &.{}, true, if (cap) pushed else null);
    defer app.deinit();
    try commitOnce(app);
    try writeDoc(app, alloc, "doc-01\ndoc-02\ndoc-03\ndoc-04\ndoc-05\ndoc-06\n");
    try commitOnce(app);
    try vt.feed(wire.bytes.items);
    var marks: std.ArrayList([]const u8) = .empty;
    try marks.append(alloc, "pre-01");
    try marks.appendSlice(alloc, try numbered(alloc, "doc-{d:0>2}", 6));
    try expectMarks(alloc, &vt, marks.items, true, true, "antes");
    const steps = [_][2]u16{ .{ 40, COLS }, .{ 30, COLS }, .{ 20, COLS }, .{ 26, COLS - 10 } };
    for (steps) |s| {
        try burst(alloc, app, &wire, &vt, &.{s}, &.{true}, answer);
        const what = try std.fmt.allocPrint(alloc, "{s}: sesión corta, historial de 1 fila, {d}x{d}{s}", .{ case.name, s[1], s[0], if (answer) "" else " (sin respuesta)" });
        try expectMarks(alloc, &vt, marks.items, true, true, what);
        // La conversación corta sigue pegada a su borde: la banda la sigue.
        const sep = (try vt.lastSeparatorRow(alloc)).?;
        try testing.expect(sep < vt.rows - 3);
    }
}

test "F6: con una sola fila del shell en el historial, crecer o encoger una sesión corta no sube la banda, blancos ni copias al historial (medido)" {
    const cases = [_]Case{ measured_cases[0], measured_cases[1], measured_cases[2], measured_cases[3] };
    for (cases) |case| try shallowShortSession(case, true, false);
}

test "F6: sin respuesta, el empuje no pasa de las filas que el arranque subió al historial" {
    const cases = [_]Case{ measured_cases[0], measured_cases[1] };
    for (cases) |case| try shallowShortSession(case, false, true);
}

// ---------- F5: la pantalla de 4 filas ----------

fn tooSmallAndBack(case: Case, answer: bool, free_rows: bool) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try seatedApp(alloc, &wire, case, true);
    defer app.deinit();
    if (free_rows) {
        // La banda asentada crece (aire + Thinking) y encoge: filas libres
        // entre el documento y el footer. A 4 filas Ghostty guarda las de
        // abajo y sube al historial las libres: el caret queda con menos
        // filas encima que la banda pintada, y la medida igual vale.
        app.thinking = true;
        try commitOnce(app);
        app.thinking = false;
        try commitOnce(app);
        try testing.expect(app.inlineOwnedTopForTesting() > app.inlineDocEdgeForTesting());
    }
    var vt = try termVt(alloc, case.term, ROWS, COLS);
    try vt.feed(wire.bytes.items);
    const marks = try numbered(alloc, "fila-{d:0>2}", DOC_LINES);

    try vt.resize(4, COLS);
    try app.applyTerminalSize(4, COLS);
    var before = wire.bytes.items.len;
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
    // El aviso se ve, en la fila del caret (la del composer: nada del
    // documento se borra para pintarlo).
    try testing.expect((try vt.findRow(alloc, "Terminal too small")) != null);
    before = wire.bytes.items.len;
    try commitOnce(app);
    try testing.expectEqual(before, wire.bytes.items.len);

    try burst(alloc, app, &wire, &vt, &.{.{ ROWS, COLS }}, &.{true}, answer);
    const what = try std.fmt.allocPrint(alloc, "{s}: 4 filas y de vuelta{s}{s}", .{ case.name, if (free_rows) " con filas libres" else "", if (answer) "" else " (sin respuesta)" });
    try expectMarks(alloc, &vt, marks, true, answer, what);
    try expectFooterPlaced(alloc, &vt, false, what);
    try testing.expect((try vt.findRow(alloc, "Terminal too small")) == null);
}

test "F5: a 4 filas el aviso se pinta en la fila del caret y al volver ninguna fila se pierde" {
    const cases = [_]Case{ measured_cases[0], measured_cases[1], measured_cases[2] };
    for (cases) |case| {
        try tooSmallAndBack(case, true, false);
        try tooSmallAndBack(case, true, true);
        try tooSmallAndBack(case, false, false);
    }
}

// ---------- F8: un terminal sin detectar ----------

fn blankEaterShrinkGrow(answer: bool) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const case = measured_cases[4];
    const app = try seatedApp(alloc, &wire, case, true);
    defer app.deinit();
    var vt = try termVt(alloc, case.term, ROWS, COLS);
    try vt.feed(wire.bytes.items);
    const marks = try numbered(alloc, "fila-{d:0>2}", DOC_LINES);
    const steps = [_][2]u16{ .{ ROWS - 5, COLS }, .{ ROWS + 3, COLS } };
    for (steps) |s| {
        try burst(alloc, app, &wire, &vt, &.{s}, &.{true}, answer);
        const what = try std.fmt.allocPrint(alloc, "desconocido que come blancos: {d} filas{s}", .{ s[0], if (answer) "" else " (sin respuesta)" });
        try expectMarks(alloc, &vt, marks, true, answer, what);
        try expectFooterPlaced(alloc, &vt, answer, what);
    }
}

test "F8: un terminal sin detectar que solo come filas en blanco: encoger y crecer, medidos, ni repiten ni pierden filas y el footer queda al fondo" {
    try blankEaterShrinkGrow(true);
}

test "F8: el mismo terminal sin respuesta a la sonda puede repetir filas, nunca perderlas (lo elegido para lo desconocido)" {
    try blankEaterShrinkGrow(false);
}

// ---------- F7: una tabla que cambia de forma con el ancho ----------

/// Intro, una tabla de 5 columnas (cuadrícula a 100 columnas, fichas a 40)
/// y 14 párrafos cortos.
fn tableAnswer(alloc: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "Resumen del inventario:\n\n");
    try out.appendSlice(alloc, "| Producto | Existencias | Umbral | Proveedor | Estado |\n|---|---|---|---|---|\n");
    for (1..5) |i| try out.print(alloc, "| tornillo{d} | 120{d} | 30{d} | acme{d} | revisar{d} |\n", .{ i, i, i, i, i });
    for (1..15) |i| try out.print(alloc, "\nPAR-{d:0>2}-ini texto breve Z{d:0>2}\n", .{ i, i });
    return out.toOwnedSlice(alloc);
}

fn tableWidthChange(case: Case, measure: bool) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const replies = [_]std.json.Value{try message(alloc, "assistant", try tableAnswer(alloc))};
    const app = try appFor(alloc, &wire, case, 20, 100, &replies, measure, null);
    defer app.deinit();
    try commitOnce(app);
    var warm: std.ArrayList(u8) = .empty;
    for (1..21) |i| try warm.print(alloc, "fila-{d:0>2}\n", .{i});
    try writeDoc(app, alloc, warm.items);
    try commitOnce(app);
    for ("PREGUNTA-unica") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try commitOnce(app);
    var vt = try termVt(alloc, case.term, 20, 100);
    try vt.feed(wire.bytes.items);
    var marks: std.ArrayList([]const u8) = .empty;
    try marks.appendSlice(alloc, try numbered(alloc, "fila-{d:0>2}", 20));
    try marks.append(alloc, "PREGUNTA-unica");
    try marks.append(alloc, "Resumen del inventario");
    try marks.appendSlice(alloc, try numbered(alloc, "PAR-{d:0>2}-ini", 14));
    try expectMarks(alloc, &vt, marks.items, false, true, "antes");
    const widths = [_]u16{ 40, 100, 40, 100 };
    for (widths) |w| {
        if (measure) {
            try burst(alloc, app, &wire, &vt, &.{.{ 20, w }}, &.{true}, true);
        } else {
            const before = wire.bytes.items.len;
            try vt.resize(20, w);
            try app.applyTerminalSize(20, w);
            try commitOnce(app);
            try vt.feed(wire.bytes.items[before..]);
        }
        const what = try std.fmt.allocPrint(alloc, "{s}{s}: tabla, tras pasar a {d} columnas", .{ case.name, if (measure) " (medido)" else "", w });
        // Repetir la tabla (o un renglón cortado) vale; perder párrafos no.
        try expectMarks(alloc, &vt, marks.items, false, false, what);
        try expectFooterPlaced(alloc, &vt, false, what);
    }
}

test "F7: una tabla que pasa de cuadrícula a fichas y vuelve no pierde los párrafos de después (tmux, iTerm2, Ghostty; con y sin medida)" {
    const cases = [_]Case{ measured_cases[0], measured_cases[1], measured_cases[2] };
    for (cases) |case| {
        try tableWidthChange(case, false);
        try tableWidthChange(case, true);
    }
}

// ---------- XTVERSION que llega tarde ----------

test "una respuesta de XTVERSION que llega tarde no se escribe en el composer y nombra al terminal desconocido" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var wire: Wire = .{ .alloc = alloc };
    const app = try appFor(alloc, &wire, measured_cases[3], ROWS, COLS, &.{}, true, null);
    defer app.deinit();
    try commitOnce(app);
    // La sonda del arranque venció (máquina cargada, ssh lento): la
    // respuesta llega como entrada, entre teclas.
    for ("a\x1bP>|tmux 3.7c\x1b\\b") |b| try app.ingestByte(b);
    try commitOnce(app);
    try testing.expectEqualStrings("ab", app.composerTextForTesting());
    try testing.expectEqual(Kind.tmux, app.opts.terminal);
    // Un ESC P que no es esa respuesta sigue su camino (aquí, nada).
    for ("\x1bPx") |b| try app.ingestByte(b);
    try testing.expectEqualStrings("abx", app.composerTextForTesting());
}
