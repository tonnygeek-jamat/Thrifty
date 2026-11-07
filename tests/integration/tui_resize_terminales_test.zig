//! CONTRATO integration:tui-resize-terminales — turnos reales (bash local,
//! respuestas guionadas) en cada terminal: lo que la app manda se reproduce
//! en `test_vt` con el modelo de resize de ese terminal (tmux, iTerm2 o
//! Ghostty; ver tests/vt_scrollback.zig) y se lee como el historial que
//! vería el usuario al hacer scroll.
//!
//! - Antes de la sesión hay 40 filas del shell; con la conversación todavía
//!   corta (el header con el robot) la ventana crece y vuelve: esas filas
//!   siguen en el historial, una vez y en orden (antes el reconcile borraba
//!   las que el terminal bajaba del historial).
//! - Un turno con dos pasos y una respuesta de párrafos que cambian de alto
//!   con el ancho; el menú slash se abre y se cierra (deja filas libres) y
//!   ctrl+l, ctrl+o y una serie de resizes (alto, ancho y ambos) no pierden,
//!   repiten ni ensucian filas, y el footer sigue en las últimas filas.
//! - Un segundo turno cae pegado, y la salida deja el aviso de la sesión
//!   pegado a la conversación.
//! - En un terminal desconocido el modelo conservador nunca pierde filas
//!   (puede repetir algunas).
const std = @import("std");
const builtin = @import("builtin");
const vt_mod = @import("test_vt");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const app_mod = tui.app;
const exit_guard = tui.exit_guard;
const testing = std.testing;
const Kind = tui.resize_model.Kind;

const supports_shell = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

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

const Buf = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn write(self: *Buf, data: []const u8) void {
        self.bytes.appendSlice(self.alloc, data) catch {};
    }
};

fn toolcallReply(alloc: std.mem.Allocator, id: []const u8, cmd: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    const quoted = try std.json.Stringify.valueAlloc(alloc, cmd, .{});
    try function.put(alloc, "arguments", .{ .string = try std.fmt.allocPrint(alloc, "{{\"command\":{s}}}", .{quoted}) });
    var call: std.json.ObjectMap = .empty;
    try call.put(alloc, "id", .{ .string = id });
    try call.put(alloc, "type", .{ .string = "function" });
    try call.put(alloc, "function", .{ .object = function });
    var calls = std.json.Array.init(alloc);
    try calls.append(.{ .object = call });
    var act: std.json.ObjectMap = .empty;
    try act.put(alloc, "command", .{ .string = cmd });
    try act.put(alloc, "tool_call_id", .{ .string = id });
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

fn usageReply(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "prompt_tokens", .{ .integer = 11 });
    try extra.put(alloc, "completion_tokens", .{ .integer = 7 });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = text });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

fn commitOnce(app: *app_mod.ThriftyApp) !void {
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
}

fn submit(app: *app_mod.ThriftyApp, wire: *Wire, vt: *vt_mod.Vt, text: []const u8) !void {
    const before = wire.bytes.items.len;
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try commitOnce(app);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
}

fn keys(app: *app_mod.ThriftyApp, wire: *Wire, vt: *vt_mod.Vt, bytes: []const u8) !void {
    const before = wire.bytes.items.len;
    for (bytes) |b| try app.ingestByte(b);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
}

/// El terminal primero (como el real) y la app después (su sonda).
fn resize(app: *app_mod.ThriftyApp, wire: *Wire, vt: *vt_mod.Vt, rows: u16, cols: u16) !void {
    const before = wire.bytes.items.len;
    try vt.resize(rows, cols);
    try app.applyTerminalSize(rows, cols);
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before..]);
}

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

const Case = struct { term: Term, kind: Kind, exact: bool, name: []const u8 };

fn isBandRow(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    return std.mem.startsWith(u8, t, "────") or std.mem.eql(u8, t, "┃") or
        std.mem.indexOf(u8, t, "esc to interrupt") != null or std.mem.startsWith(u8, t, "ask ·");
}

fn countWith(lines: []const []const u8, needle: []const u8) usize {
    var n: usize = 0;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) n += 1;
    }
    return n;
}

fn firstWith(lines: []const []const u8, needle: []const u8) ?usize {
    for (lines, 0..) |line, i| {
        if (std.mem.indexOf(u8, line, needle) != null) return i;
    }
    return null;
}

/// Historial + pantalla sobre el footer: las filas del shell una vez y en
/// orden; las de la conversación una vez (`exact`) o al menos una; nada de la
/// banda en el historial; sin dos filas en blanco seguidas en la
/// conversación (tres en un terminal desconocido: lo repetido puede abrir
/// con la fila en blanco de un párrafo); y el footer en las últimas filas si
/// `bottom`.
///
/// `cuts`: cambios de ancho hechos. Una línea que el borde de arriba cortó
/// se repinta entera (repetir antes que perder): con `exact`, una marca
/// puede repetirse justo en el borde del historial (cada aparición a dos
/// filas de la anterior como mucho), una repetición por cambio de ancho.
fn expectClean(alloc: std.mem.Allocator, vt: *vt_mod.Vt, marks: []const []const u8, exact: bool, cuts: usize, bottom: bool, what: []const u8) !void {
    return expectCleanPlaced(alloc, vt, marks, exact, cuts, bottom, true, what);
}

fn expectCleanPlaced(alloc: std.mem.Allocator, vt: *vt_mod.Vt, marks: []const []const u8, exact: bool, cuts: usize, bottom: bool, bottom_strict: bool, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)) orelse {
        std.debug.print("\n--- {s}: sin footer en pantalla\n", .{what});
        return error.NoFooter;
    };
    const all = try vt.history(alloc, sep - 1);
    var last: usize = 0;
    var repeats: usize = 0;
    for (marks) |m| {
        const shell_row = std.mem.startsWith(u8, m, "pre-");
        const n = countWith(all, m);
        const at = firstWith(all, m) orelse 0;
        var ok = n > 0 and at >= last;
        if (n > 1 and shell_row) ok = false;
        if (n > 1 and exact and !shell_row) {
            var prev = at;
            var k: usize = 1;
            while (k < n) : (k += 1) {
                const next = (firstWith(all[prev + 1 ..], m) orelse 0) + prev + 1;
                if (next - prev > 2) ok = false;
                prev = next;
            }
            repeats += n - 1;
        }
        if (!ok) {
            std.debug.print("\n--- {s}: «{s}» aparece {d} veces (primera en la fila {d}):\n", .{ what, m, n, at });
            vt_mod.dump(all, 0, all.len);
            return error.HistoryNotIntact;
        }
        last = at;
    }
    if (repeats > cuts) {
        std.debug.print("\n--- {s}: {d} filas repetidas (como mucho {d}):\n", .{ what, repeats, cuts });
        vt_mod.dump(all, 0, all.len);
        return error.TooManyRepeats;
    }
    for (vt.scrollback.items) |line| {
        if (isBandRow(line)) {
            std.debug.print("\n--- {s}: fila de la banda en el historial: «{s}»\n", .{ what, line });
            vt_mod.dump(all, 0, all.len);
            return error.BandInHistory;
        }
    }
    // Sin huecos desde la primera fila de la conversación.
    var first: usize = 0;
    for (marks, 0..) |m, i| {
        if (!std.mem.startsWith(u8, m, "pre-")) {
            first = firstWith(all, marks[i]) orelse 0;
            break;
        }
    }
    var end = all.len;
    while (end > first and all[end - 1].len == 0) end -= 1;
    if (vt_mod.blankRun(all[first..end], if (exact) 2 else 3)) |gap| {
        std.debug.print("\n--- {s}: dos filas en blanco seguidas (fila {d}):\n", .{ what, first + gap });
        vt_mod.dump(all, first, end);
        return error.GapInHistory;
    }
    try testing.expectEqual(@as(usize, 0), vt.clear_pushes);
    if (bottom) try expectFooterPlaced(alloc, vt, bottom_strict, what);
}

/// Con `strict` el footer en las últimas filas (separador en rows-3, barra
/// de estado al fondo). Si no, también vale la banda pegada al documento con
/// todo en blanco debajo: tras encoger mucho (o crecer en Ghostty, que no
/// baja filas) el hueco libre sería mayor que el documento a la vista y un
/// encogido siguiente lo subiría al historial; ahí la banda sigue al
/// documento.
fn expectFooterPlaced(alloc: std.mem.Allocator, vt: *vt_mod.Vt, strict: bool, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)).?;
    const at_bottom = sep == vt.rows - 3 and (try vt.rowText(alloc, vt.rows)).len > 0;
    var ok = at_bottom;
    if (!ok and !strict) {
        // La barra de estado en sep+3, nada debajo y el documento pegado.
        ok = sep + 3 <= vt.rows and (try vt.rowText(alloc, sep + 3)).len > 0 and
            (sep < 3 or (try vt.rowText(alloc, sep - 1)).len > 0 or (try vt.rowText(alloc, sep - 2)).len > 0);
        var r: u16 = sep + 4;
        while (ok and r <= vt.rows) : (r += 1) {
            if ((try vt.rowText(alloc, r)).len > 0) ok = false;
        }
    }
    if (!ok) {
        std.debug.print("\n--- {s}: el footer no está al fondo ni pegado al documento:\n", .{what});
        var r: u16 = 1;
        while (r <= vt.rows) : (r += 1) std.debug.print("{d:>4}|{s}\n", .{ r, try vt.rowText(alloc, r) });
        return error.FooterNotAtBottom;
    }
}

const ROWS: u16 = 22;
const COLS: u16 = 80;
const PARAGRAPHS = 8;

/// Párrafos de 67 columnas: a 80 un renglón, a 64 dos. Abren con ANS-k-ini
/// y cierran con Zk en las últimas columnas: el corte mecánico de un
/// terminal que parte la fila dura (tmux, iTerm2) nunca parte la marca.
fn answerText(alloc: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "Revisé el inventario:\n\n");
    for (1..PARAGRAPHS + 1) |i| {
        if (i > 1) try out.appendSlice(alloc, "\n\n");
        try out.print(alloc, "ANS-{d}-ini el umbral de stock bajo y la urgencia faltante cuadran Z{d}", .{ i, i });
    }
    return out.toOwnedSlice(alloc);
}

fn conversation(alloc: std.mem.Allocator, case: Case) !void {
    exit_guard.resetForTesting();
    defer exit_guard.resetForTesting();
    var wire: Wire = .{ .alloc = alloc };
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = ROWS,
        .cols = COLS,
        .start_row = 1,
        .tmux = case.kind == .tmux,
        .terminal = if (case.kind == .tmux) .unknown else case.kind,
        .tool_rows = .detailed,
        .welcome_art = true,
        .model_label = "openai/fake",
        .reply_values = &.{
            try toolcallReply(alloc, "call_1", "printf 'salida-%s\\n' 1"),
            try toolcallReply(alloc, "call_2", "printf 'salida-%s\\n' 2"),
            try usageReply(alloc, try answerText(alloc)),
            try usageReply(alloc, "CORTA-final listo."),
        },
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{}) },
        .frame_sink = wire.sink(),
    });
    defer app.deinit();
    var vt = try termVt(alloc, case.term, ROWS, COLS);
    for (1..41) |i| try vt.feed(try std.fmt.allocPrint(alloc, "pre-{d:0>2}\r\n", .{i}));
    var push: Buf = .{ .alloc = alloc };
    tui.startup_probe.writeLaunchScrollbackPush(&push, vt.rows, vt.row);
    try vt.feed(push.bytes.items);
    try commitOnce(app);
    try vt.feed(wire.bytes.items);

    var marks: std.ArrayList([]const u8) = .empty;
    for (1..41) |i| try marks.append(alloc, try std.fmt.allocPrint(alloc, "pre-{d:0>2}", .{i}));
    try marks.append(alloc, "hrifty v");
    try expectClean(alloc, &vt, marks.items, true, 0, false, "al arrancar");

    // La conversación todavía corta: crecer y volver no borra al shell. (Crece
    // menos que el header: un terminal desconocido que NO baja filas recibe el
    // empuje que protege al que sí las baja, y crecer más que la conversación
    // subiría también filas de la banda; ver el encabezado del contrato unit.)
    try resize(app, &wire, &vt, ROWS + 4, COLS);
    try expectClean(alloc, &vt, marks.items, case.exact, 0, false, try std.fmt.allocPrint(alloc, "{s}: crecer con la sesión corta", .{case.name}));
    try resize(app, &wire, &vt, ROWS, COLS);
    try expectClean(alloc, &vt, marks.items, case.exact, 0, false, try std.fmt.allocPrint(alloc, "{s}: volver con la sesión corta", .{case.name}));

    // El turno: dos pasos y la respuesta de párrafos.
    try submit(app, &wire, &vt, "PRIMERA-pregunta");
    try marks.appendSlice(alloc, &.{ "PRIMERA-pregunta", "salida-1", "salida-2" });
    for (1..PARAGRAPHS + 1) |i| {
        try marks.append(alloc, try std.fmt.allocPrint(alloc, "ANS-{d}-ini", .{i}));
        // Ghostty con ?7l (Thrifty en reposo) no re-envuelve: al angostar
        // CORTA todas sus filas, historial incluido (PageList.zig:2831-2858),
        // y lo que pasa de la columna nueva se pierde en el terminal mismo.
        // Ahí solo cuentan las marcas del principio de la fila.
        if (case.term != .ghostty) try marks.append(alloc, try std.fmt.allocPrint(alloc, "Z{d}", .{i}));
    }
    try expectClean(alloc, &vt, marks.items, case.exact, 0, true, try std.fmt.allocPrint(alloc, "{s}: tras el turno", .{case.name}));

    // El menú slash se abre y se cierra: la banda encoge y deja filas libres.
    try keys(app, &wire, &vt, "/");
    try keys(app, &wire, &vt, "\x7f");
    try testing.expect(app.inlineOwnedTopForTesting() > app.inlineDocEdgeForTesting());
    try expectClean(alloc, &vt, marks.items, case.exact, 0, true, try std.fmt.allocPrint(alloc, "{s}: tras cerrar el menú", .{case.name}));
    try keys(app, &wire, &vt, "\x0c");
    try expectClean(alloc, &vt, marks.items, case.exact, 0, true, try std.fmt.allocPrint(alloc, "{s}: ctrl+l con filas libres", .{case.name}));
    try keys(app, &wire, &vt, "\x0c");
    try expectClean(alloc, &vt, marks.items, case.exact, 0, true, try std.fmt.allocPrint(alloc, "{s}: el segundo ctrl+l", .{case.name}));
    try keys(app, &wire, &vt, "\x0f");
    try testing.expect(vt.in_alt);
    try keys(app, &wire, &vt, "\x0f");
    try testing.expect(!vt.in_alt);
    try expectClean(alloc, &vt, marks.items, case.exact, 0, true, try std.fmt.allocPrint(alloc, "{s}: tras cerrar ctrl+o", .{case.name}));

    const steps = [_][2]u16{
        .{ ROWS - 6, COLS }, // encoger
        .{ ROWS + 4, COLS }, // crecer
        .{ ROWS, COLS }, // volver
        .{ ROWS, COLS - 16 }, // angostar: los párrafos pasan a dos renglones
        .{ ROWS, COLS }, // ensanchar
        .{ ROWS - 4, COLS - 10 }, // encoger y angostar
        .{ ROWS, COLS }, // crecer y ensanchar
    };
    var cuts: usize = 0;
    var cols_now: u16 = COLS;
    for (steps) |s| {
        try resize(app, &wire, &vt, s[0], s[1]);
        if (s[1] != cols_now) cuts += 1;
        cols_now = s[1];
        try expectCleanPlaced(alloc, &vt, marks.items, case.exact, cuts, true, false, try std.fmt.allocPrint(alloc, "{s}: tras {d}x{d}", .{ case.name, s[1], s[0] }));
    }

    // Un turno más cae pegado a la conversación.
    try submit(app, &wire, &vt, "SEGUNDA-pregunta");
    try marks.appendSlice(alloc, &.{ "SEGUNDA-pregunta", "CORTA-final" });
    try expectCleanPlaced(alloc, &vt, marks.items, case.exact, cuts, true, false, try std.fmt.allocPrint(alloc, "{s}: tras el segundo turno", .{case.name}));

    // La salida: el aviso de la sesión pegado a la conversación.
    const sep = (try vt.lastSeparatorRow(alloc)).?;
    var last_doc: u16 = sep - 1;
    while (last_doc > 1 and (try vt.rowText(alloc, last_doc)).len == 0) last_doc -= 1;
    try vt.feed(exit_guard.normalExitRestoreSequence(case.kind == .tmux));
    const before = wire.bytes.items.len;
    app.prepareInlineExit();
    try vt.feed(wire.bytes.items[before..]);
    try vt.feed("\x1b[2msesión abc guardada · para seguir: thrifty -r abc\x1b[0m\n");
    const session = (try vt.findRow(alloc, "sesión abc guardada")) orelse return error.NoSessionLine;
    try testing.expect(session > last_doc);
    try testing.expect(session <= last_doc + 2);
    try testing.expect((try vt.findRow(alloc, "────")) == null);
}

test "turnos reales en tmux, iTerm2 y Ghostty: el historial del shell, la conversación y el footer sobreviven a reconciles y resizes" {
    if (!supports_shell) return error.SkipZigTest;
    const cases = [_]Case{
        .{ .term = .tmux, .kind = .tmux, .exact = true, .name = "tmux" },
        .{ .term = .iterm2, .kind = .iterm2, .exact = true, .name = "iTerm2" },
        .{ .term = .ghostty, .kind = .ghostty, .exact = true, .name = "Ghostty" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try conversation(arena.allocator(), case);
    }
}

test "turnos reales en un terminal desconocido: ninguna fila se pierde (tmux y Ghostty de verdad)" {
    if (!supports_shell) return error.SkipZigTest;
    const cases = [_]Case{
        .{ .term = .tmux, .kind = .unknown, .exact = false, .name = "desconocido en tmux" },
        .{ .term = .ghostty, .kind = .unknown, .exact = false, .name = "desconocido en Ghostty" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try conversation(arena.allocator(), case);
    }
}
