//! CONTRATO integration:tui-resize-medido — ronda 4: turnos reales (bash
//! local, respuestas guionadas) con la app midiendo el cursor tras cada
//! resize (la sonda CPR del binario), en cada terminal del VT de prueba.
//!
//! - Una pestaña nueva: una sola fila del shell en el historial; con la
//!   sesión todavía corta la ventana crece y vuelve (F6: antes el empuje
//!   subía al historial la banda, filas en blanco y una copia del header).
//! - Un turno con dos pasos y una respuesta con una tabla y párrafos.
//! - Ráfagas de resizes que la app ve a medias (F1), la tabla que pasa a
//!   fichas y vuelve (F7) y la pantalla de 4 filas (F5): ninguna fila de la
//!   conversación se pierde ni se repite y nada de la banda llega al
//!   historial.
//! - Un segundo turno cae pegado y la salida deja el aviso de la sesión
//!   pegado a la conversación.
//! - Un terminal desconocido medido nunca pierde filas (puede repetir
//!   alguna en un cambio de ancho, si no re-envolvía).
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

/// Una ráfaga: el terminal pasa por todos los tamaños, la app lee los
/// marcados en `seen`; el frame siguiente pregunta dónde quedó el cursor,
/// la respuesta del VT vuelve como entrada y el de después repinta.
fn burst(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp, wire: *Wire, vt: *vt_mod.Vt, sizes: []const [2]u16, seen: []const bool) !void {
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
    var round: usize = 0;
    while (round < 6) : (round += 1) {
        const before = wire.bytes.items.len;
        try commitOnce(app);
        try vt.feed(wire.bytes.items[before..]);
        if (!app.resizeProbePendingForTesting()) return;
        const reply = try alloc.dupe(u8, vt.replies.items);
        vt.replies.clearRetainingCapacity();
        for (reply) |b| try app.ingestByte(b);
    }
    return error.ProbeNeverSettled;
}

fn resize(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp, wire: *Wire, vt: *vt_mod.Vt, rows: u16, cols: u16) !void {
    try burst(alloc, app, wire, vt, &.{.{ rows, cols }}, &.{true});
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

/// Cada marca al menos una vez y en orden (una sola vez con `exact`; las
/// filas del shell, siempre una sola vez); nada de la banda en el
/// historial; sin dos filas en blanco seguidas desde la primera marca de la
/// sesión (tres en un terminal desconocido, `known` falso: en la costura de
/// un cambio de ancho puede quedar un blanco de más, como en la ronda 3);
/// el footer al fondo o pegado al documento.
fn expectClean(alloc: std.mem.Allocator, vt: *vt_mod.Vt, marks: []const []const u8, exact: bool, known: bool, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)) orelse {
        std.debug.print("\n--- {s}: sin footer en pantalla\n", .{what});
        var r: u16 = 1;
        while (r <= vt.rows) : (r += 1) std.debug.print("{d:>4}|{s}\n", .{ r, try vt.rowText(alloc, r) });
        return error.NoFooter;
    };
    const all = try vt.history(alloc, sep - 1);
    var last: usize = 0;
    for (marks) |m| {
        const shell_row = std.mem.startsWith(u8, m, "pre-");
        const n = countWith(all, m);
        const at = firstWith(all, m) orelse 0;
        const ok = n > 0 and at >= last and (n == 1 or (!shell_row and !exact));
        if (!ok) {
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
    var first: usize = 0;
    for (marks) |m| {
        if (!std.mem.startsWith(u8, m, "pre-")) {
            first = firstWith(all, m) orelse 0;
            break;
        }
    }
    var end = all.len;
    while (end > first and all[end - 1].len == 0) end -= 1;
    if (vt_mod.blankRun(all[first..end], if (known) 2 else 3)) |gap| {
        std.debug.print("\n--- {s}: dos filas en blanco seguidas (fila {d}):\n", .{ what, first + gap });
        vt_mod.dump(all, first, end);
        return error.GapInHistory;
    }
    try testing.expectEqual(@as(usize, 0), vt.clear_pushes);
    // El footer al fondo o pegado al documento con blanco debajo.
    const at_bottom = sep == vt.rows - 3 and (try vt.rowText(alloc, vt.rows)).len > 0;
    var placed = at_bottom;
    if (!placed) {
        placed = sep + 3 <= vt.rows and (try vt.rowText(alloc, sep + 3)).len > 0;
        var r: u16 = sep + 4;
        while (placed and r <= vt.rows) : (r += 1) {
            if ((try vt.rowText(alloc, r)).len > 0) placed = false;
        }
    }
    if (!placed) {
        std.debug.print("\n--- {s}: el footer no está al fondo ni pegado al documento:\n", .{what});
        var r: u16 = 1;
        while (r <= vt.rows) : (r += 1) std.debug.print("{d:>4}|{s}\n", .{ r, try vt.rowText(alloc, r) });
        return error.FooterNotAtBottom;
    }
}

const ROWS: u16 = 22;
const COLS: u16 = 100;

fn answerText(alloc: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "Revisé el inventario:\n\n");
    try out.appendSlice(alloc, "| Producto | Existencias | Umbral | Proveedor | Estado |\n|---|---|---|---|---|\n");
    for (1..4) |i| try out.print(alloc, "| tornillo{d} | 120{d} | 30{d} | acme{d} | revisar{d} |\n", .{ i, i, i, i, i });
    for (1..11) |i| try out.print(alloc, "\nPAR-{d:0>2}-ini el umbral de stock bajo cuadra Z{d:0>2}\n", .{ i, i });
    return out.toOwnedSlice(alloc);
}

fn conversation(alloc: std.mem.Allocator, case: Case) !void {
    exit_guard.resetForTesting();
    defer exit_guard.resetForTesting();
    var wire: Wire = .{ .alloc = alloc };
    var vt = try termVt(alloc, case.term, ROWS, COLS);
    // Una pestaña nueva: una fila del shell y el prompt en la fila 2.
    try vt.feed("pre-01\r\n");
    const pushed = tui.startup_probe.launchPushCount(vt.rows, vt.row);
    var push: Buf = .{ .alloc = alloc };
    tui.startup_probe.writeLaunchScrollbackPush(&push, vt.rows, vt.row);
    try vt.feed(push.bytes.items);
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = ROWS,
        .cols = COLS,
        .start_row = 1,
        .tmux = case.kind == .tmux,
        .terminal = if (case.kind == .tmux) .unknown else case.kind,
        .tool_rows = .detailed,
        .welcome_art = true,
        .model_label = "openai/fake",
        .resize_measure = true,
        .launch_history_rows = pushed,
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
    try commitOnce(app);
    try vt.feed(wire.bytes.items);

    var marks: std.ArrayList([]const u8) = .empty;
    try marks.append(alloc, "pre-01");
    try marks.append(alloc, "hrifty v");
    try expectClean(alloc, &vt, marks.items, true, case.exact, "al arrancar");

    // F6: la sesión corta crece y vuelve con el historial casi vacío.
    try resize(alloc, app, &wire, &vt, ROWS + 10, COLS);
    try expectClean(alloc, &vt, marks.items, case.exact, case.exact, try std.fmt.allocPrint(alloc, "{s}: crecer con la sesión corta", .{case.name}));
    try resize(alloc, app, &wire, &vt, ROWS, COLS);
    try expectClean(alloc, &vt, marks.items, case.exact, case.exact, try std.fmt.allocPrint(alloc, "{s}: volver con la sesión corta", .{case.name}));

    try submit(app, &wire, &vt, "PRIMERA-pregunta");
    try marks.appendSlice(alloc, &.{ "PRIMERA-pregunta", "salida-1", "salida-2", "Revisé el inventario" });
    for (1..11) |i| try marks.append(alloc, try std.fmt.allocPrint(alloc, "PAR-{d:0>2}-ini", .{i}));
    try expectClean(alloc, &vt, marks.items, case.exact, case.exact, try std.fmt.allocPrint(alloc, "{s}: tras el turno", .{case.name}));

    // F1: ráfagas que la app ve a medias.
    try burst(alloc, app, &wire, &vt, &.{ .{ 16, COLS }, .{ 30, COLS }, .{ ROWS, COLS } }, &.{ false, false, true });
    try expectClean(alloc, &vt, marks.items, case.exact, case.exact, try std.fmt.allocPrint(alloc, "{s}: ráfaga de alto", .{case.name}));
    try burst(alloc, app, &wire, &vt, &.{ .{ 30, 110 }, .{ 18, 90 }, .{ 26, 120 }, .{ ROWS, COLS } }, &.{ false, true, false, true });
    // El cambio de ancho puede repetir la línea que el borde cortó.
    try expectClean(alloc, &vt, marks.items, false, case.exact, try std.fmt.allocPrint(alloc, "{s}: ráfaga de alto y ancho", .{case.name}));
    // F7: la tabla pasa a fichas y vuelve.
    try resize(alloc, app, &wire, &vt, ROWS, 40);
    try expectClean(alloc, &vt, marks.items, false, case.exact, try std.fmt.allocPrint(alloc, "{s}: tabla en fichas", .{case.name}));
    try resize(alloc, app, &wire, &vt, ROWS, COLS);
    try expectClean(alloc, &vt, marks.items, false, case.exact, try std.fmt.allocPrint(alloc, "{s}: tabla de vuelta", .{case.name}));
    // F5: 4 filas y de vuelta.
    try vt.resize(4, COLS);
    try app.applyTerminalSize(4, COLS);
    const before_small = wire.bytes.items.len;
    try commitOnce(app);
    try vt.feed(wire.bytes.items[before_small..]);
    try testing.expect((try vt.findRow(alloc, "Terminal too small")) != null);
    try resize(alloc, app, &wire, &vt, ROWS, COLS);
    try expectClean(alloc, &vt, marks.items, false, case.exact, try std.fmt.allocPrint(alloc, "{s}: 4 filas y de vuelta", .{case.name}));
    try keys(app, &wire, &vt, "\x0c");
    try expectClean(alloc, &vt, marks.items, false, case.exact, try std.fmt.allocPrint(alloc, "{s}: ctrl+l", .{case.name}));

    try submit(app, &wire, &vt, "SEGUNDA-pregunta");
    try marks.appendSlice(alloc, &.{ "SEGUNDA-pregunta", "CORTA-final" });
    try expectClean(alloc, &vt, marks.items, false, case.exact, try std.fmt.allocPrint(alloc, "{s}: tras el segundo turno", .{case.name}));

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

test "turnos reales medidos en tmux, iTerm2 y Ghostty: historial corto, ráfagas, la tabla y 4 filas no pierden ni ensucian filas" {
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

test "turnos reales medidos en un terminal desconocido: ninguna fila se pierde (tmux, iTerm2 y Ghostty de verdad)" {
    if (!supports_shell) return error.SkipZigTest;
    const cases = [_]Case{
        .{ .term = .tmux, .kind = .unknown, .exact = false, .name = "desconocido en tmux" },
        .{ .term = .iterm2, .kind = .unknown, .exact = false, .name = "desconocido en iTerm2" },
        .{ .term = .ghostty, .kind = .unknown, .exact = false, .name = "desconocido en Ghostty" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try conversation(arena.allocator(), case);
    }
}
