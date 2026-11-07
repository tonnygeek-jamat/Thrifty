//! CONTRATO integration:tui-historial-limpio — con turnos reales (bash local,
//! respuestas guionadas), lo que la app manda al terminal se reproduce en
//! `test_vt` en modo tmux (scroll-on-clear, el resize de tmux y su reflow al
//! angostar) y se lee como el historial que vería el usuario.
//!
//! - ctrl+l, abrir y cerrar ctrl+o, encoger, crecer y cambiar el ancho tras
//!   una respuesta larga: el historial nunca recibe filas de la banda, ni
//!   copias de la cola, y ninguna fila de la conversación se pierde (cada
//!   marca una vez y en orden, sin huecos). También la secuencia exacta del
//!   e2e de tmux (header con el robot, resúmenes, una fila libre en reposo y
//!   la barra de estado alineada con CHA).
//! - La salida del binario (restauración, franja borrada, aviso de la
//!   sesión) deja el aviso pegado a la conversación.
//! - Ctrl-Z: lo que el shell escribe mientras la sesión está suspendida cae
//!   bajo la conversación, no encima (exit_guard.suspendCycle).
const std = @import("std");
const builtin = @import("builtin");
const vt_mod = @import("test_vt");
const miniswe = @import("miniswe");
const tui = miniswe.tui;
const app_mod = tui.app;
const exit_guard = tui.exit_guard;
const testing = std.testing;

const supports_pty = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

const c = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
};

const o_rdwr: c_int = 0x2;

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

fn toolcallReply(alloc: std.mem.Allocator, cmd: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    const quoted = try std.json.Stringify.valueAlloc(alloc, cmd, .{});
    try function.put(alloc, "arguments", .{ .string = try std.fmt.allocPrint(alloc, "{{\"command\":{s}}}", .{quoted}) });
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

const ANSWER_LINES = 25;

/// Marcas de la conversación, en orden: la salida del comando del paso y
/// cada renglón de la respuesta larga, y la respuesta corta del turno 2.
fn markers(alloc: std.mem.Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(alloc, "PRIMERA-pregunta");
    for (1..ANSWER_LINES + 1) |i| try out.append(alloc, try std.fmt.allocPrint(alloc, "RESP-{d:0>2} ", .{i}));
    try out.append(alloc, "SEGUNDA-pregunta");
    try out.append(alloc, "CORTA-final");
    return out.toOwnedSlice(alloc);
}

/// Filas de la banda: separador, composer vacío (la tarjeta de un prompt en
/// el documento también abre con «┃», pero trae el texto) y actividad.
fn isBandRow(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    return std.mem.startsWith(u8, t, "────") or std.mem.eql(u8, t, "┃") or
        std.mem.indexOf(u8, t, "esc to interrupt") != null;
}

/// Historial + pantalla sobre el footer: cada marca una vez y en orden, nada
/// de la banda en el historial y sin dos filas en blanco seguidas desde la
/// primera marca.
fn expectHistoryClean(alloc: std.mem.Allocator, vt: *vt_mod.Vt, what: []const u8) !void {
    return expectHistoryCleanWith(alloc, vt, try markers(alloc), what);
}

fn expectHistoryCleanWith(alloc: std.mem.Allocator, vt: *vt_mod.Vt, marks: []const []const u8, what: []const u8) !void {
    const sep = (try vt.lastSeparatorRow(alloc)) orelse return error.NoFooter;
    const all = try vt.history(alloc, sep - 1);
    var last: usize = 0;
    for (marks) |m| {
        var n: usize = 0;
        var at: usize = 0;
        for (all, 0..) |line, k| {
            if (std.mem.indexOf(u8, line, m) != null) {
                n += 1;
                at = k;
            }
        }
        if (n != 1 or at < last) {
            std.debug.print("\n--- {s}: «{s}» aparece {d} veces (fila {d}):\n", .{ what, m, n, at });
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
    for (all, 0..) |line, k| {
        if (std.mem.indexOf(u8, line, marks[0]) != null) {
            first = k;
            break;
        }
    }
    var end = all.len;
    while (end > first and all[end - 1].len == 0) end -= 1;
    if (vt_mod.blankRun(all[first..end], 2)) |gap| {
        std.debug.print("\n--- {s}: dos filas en blanco seguidas (fila {d}):\n", .{ what, first + gap });
        vt_mod.dump(all, first, end);
        return error.GapInHistory;
    }
    try testing.expectEqual(@as(usize, 0), vt.clear_pushes);
}

/// Cambio de tamaño: el VT de tmux primero (como el terminal real) y la app
/// después (lo que hace su sonda en el siguiente commit).
fn resize(app: *app_mod.ThriftyApp, wire: *Wire, vt: *vt_mod.Vt, rows: u16, cols: u16) !void {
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

test "turnos reales dentro de tmux: ctrl+l, ctrl+o y resizes no ensucian ni recortan el historial" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    exit_guard.resetForTesting();
    defer exit_guard.resetForTesting();

    var answer: std.ArrayList(u8) = .empty;
    try answer.appendSlice(alloc, "Lista de verificación:\n\n");
    for (1..ANSWER_LINES + 1) |i| try answer.print(alloc, "- RESP-{d:0>2} punto de verificación del inventario\n", .{i});
    var wire: Wire = .{ .alloc = alloc };
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 20,
        .cols = 80,
        .start_row = 1,
        .tmux = true,
        .tool_rows = .detailed,
        .reply_values = &.{
            try toolcallReply(alloc, "printf 'salida-del-paso\\n'"),
            try finalReply(alloc, answer.items),
            try finalReply(alloc, "CORTA-final listo."),
        },
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{}) },
        .frame_sink = wire.sink(),
    });
    defer app.deinit();
    var vt = try vt_mod.Vt.init(alloc, 20, 80, true);
    vt.scroll_on_clear = true;
    vt.reflow_narrow = true;

    try commitOnce(app);
    try submit(app, "PRIMERA-pregunta");
    try commitOnce(app);
    try submit(app, "SEGUNDA-pregunta");
    try commitOnce(app);
    try vt.feed(wire.bytes.items);
    try expectHistoryClean(alloc, &vt, "tras los turnos");

    try keys(app, &wire, &vt, "\x0c");
    try expectHistoryClean(alloc, &vt, "tras ctrl+l");

    // ctrl+o abre el detalle del comando (pantalla alterna) y lo cierra.
    try keys(app, &wire, &vt, "\x0f");
    try testing.expect(vt.in_alt);
    try keys(app, &wire, &vt, "\x0f");
    try testing.expect(!vt.in_alt);
    try expectHistoryClean(alloc, &vt, "tras cerrar ctrl+o");

    try resize(app, &wire, &vt, 14, 80);
    try expectHistoryClean(alloc, &vt, "tras encoger");
    try resize(app, &wire, &vt, 24, 80);
    try expectHistoryClean(alloc, &vt, "tras crecer");
    // Cambio de ancho tras la respuesta: se re-envuelve sin perder lo de antes.
    try resize(app, &wire, &vt, 24, 64);
    try expectHistoryClean(alloc, &vt, "tras angostar");
    try resize(app, &wire, &vt, 24, 90);
    try expectHistoryClean(alloc, &vt, "tras ensanchar");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.shell.transcript.items, "PRIMERA-pregunta"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.shell.transcript.items, "RESP-01 "));

    // La salida del binario: restauración primero, franja borrada y el
    // aviso pegado a la conversación (ni en home ni tras filas en blanco).
    const sep = (try vt.lastSeparatorRow(alloc)).?;
    var last_doc: u16 = sep - 1;
    while (last_doc > 1 and (try vt.rowText(alloc, last_doc)).len == 0) last_doc -= 1;
    try vt.feed(exit_guard.normalExitRestoreSequence(true));
    const before = wire.bytes.items.len;
    app.prepareInlineExit();
    try vt.feed(wire.bytes.items[before..]);
    try vt.feed("\x1b[2msesión abc guardada · para seguir: thrifty -r abc\x1b[0m\n");
    const session = (try vt.findRow(alloc, "sesión abc guardada")) orelse return error.NoSessionLine;
    try testing.expect(session > last_doc);
    try testing.expect(session <= last_doc + 2);
    var r = last_doc + 1;
    while (r < session) : (r += 1) try testing.expectEqualStrings("", try vt.rowText(alloc, r));
    try testing.expect((try vt.findRow(alloc, "────")) == null);
    const all = try vt.history(alloc, vt.rows);
    for (try markers(alloc)) |m| {
        var n: usize = 0;
        for (all) |line| {
            if (std.mem.indexOf(u8, line, m) != null) n += 1;
        }
        try testing.expectEqual(@as(usize, 1), n);
    }
}

/// `out` y `stop` de exit_guard.suspendCycle sobre el mismo wire que los
/// frames (el orden se conserva); `stop` hace de shell: escribe donde está
/// el cursor mientras la sesión está suspendida.
const Suspend = struct {
    wire: *Wire,
    state: *tui.shell_runtime.TerminalState,
    calls: usize = 0,

    var current: ?*Suspend = null;

    pub fn write(self: *Suspend, bytes: []const u8) void {
        self.wire.bytes.appendSlice(self.wire.alloc, bytes) catch {};
    }

    fn stop() void {
        const self = current orelse return;
        self.wire.bytes.appendSlice(self.wire.alloc, "SHELL-SUSPENDIDO") catch {};
    }

    fn suspendNow(ctx: *anyopaque) void {
        const self: *Suspend = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        current = self;
        exit_guard.suspendCycle(self.state, self, null, stop);
    }
};

test "Ctrl-Z: el shell escribe bajo la conversación y al volver nada se repite" {
    if (!supports_pty) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    exit_guard.resetForTesting();
    defer exit_guard.resetForTesting();
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();

    // Un tty de verdad para el termios del ciclo (el wire va al Wire).
    const master = c.posix_openpt(o_rdwr);
    if (master < 0) return error.OpenptFailed;
    defer (std.Io.File{ .handle = master, .flags = .{ .nonblocking = false } }).close(threaded.io());
    if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.GrantptFailed;
    const slave = try std.posix.openatZ(std.posix.AT.FDCWD, c.ptsname(master) orelse return error.PtsnameFailed, .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    defer (std.Io.File{ .handle = slave, .flags = .{ .nonblocking = false } }).close(threaded.io());
    var state = tui.shell_runtime.TerminalState{ .stdin_fd = slave };
    try state.captureOriginalTermios();
    try state.enableRawMode();
    defer state.disableRawMode();
    exit_guard.armModes(slave);

    var wire: Wire = .{ .alloc = alloc };
    var hook = Suspend{ .wire = &wire, .state = &state };
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 16,
        .cols = 70,
        .start_row = 1,
        .frame_sink = wire.sink(),
        .job_control = .{ .ctx = &hook, .suspend_now = Suspend.suspendNow },
    });
    defer app.deinit();
    try commitOnce(app);
    var doc: std.ArrayList(u8) = .empty;
    for (1..31) |i| try doc.print(alloc, "fila-{d:0>2}\n", .{i});
    try app.shell.writeTranscriptClassified(alloc, &app.metrics, doc.items, true, .unknown_raw);
    try commitOnce(app);

    var vt = try vt_mod.Vt.init(alloc, 16, 70, true);
    vt.scroll_on_clear = true;
    try vt.feed(wire.bytes.items);
    const last_doc = (try vt.findRow(alloc, "fila-30")).?;

    const before = wire.bytes.items.len;
    try app.ingestByte(0x1a);
    try testing.expectEqual(@as(usize, 1), hook.calls);
    const cycle = wire.bytes.items[before..];
    const shell_at = std.mem.indexOf(u8, cycle, "SHELL-SUSPENDIDO") orelse return error.NoShellOutput;
    // Hasta donde escribió el shell: cae en el borde, bajo «fila-30».
    try vt.feed(cycle[0 .. shell_at + "SHELL-SUSPENDIDO".len]);
    try testing.expectEqual(last_doc + 1, (try vt.findRow(alloc, "SHELL-SUSPENDIDO")).?);
    try testing.expectEqualStrings("fila-30", try vt.rowText(alloc, last_doc));
    // Al volver, el reconcile repinta sin empujar nada ni repetir filas.
    try vt.feed(cycle[shell_at + "SHELL-SUSPENDIDO".len ..]);
    try testing.expectEqual(@as(usize, 0), vt.clear_pushes);
    const sep = (try vt.lastSeparatorRow(alloc)).?;
    const all = try vt.history(alloc, sep - 1);
    for (1..31) |i| {
        const name = try std.fmt.allocPrint(alloc, "fila-{d:0>2}", .{i});
        var n: usize = 0;
        for (all) |line| {
            if (std.mem.eql(u8, line, name)) n += 1;
        }
        try testing.expectEqual(@as(usize, 1), n);
    }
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

// Como el e2e de tmux, en proceso: el header con el robot, tres pasos, la
// respuesta larga y una corta, ambas con su resumen; en reposo queda una
// fila libre sobre el footer. La barra de estado alinea a la derecha con
// CHA: al angostar ocupa dos filas en tmux aunque su texto sea corto.
test "la secuencia del e2e de tmux en proceso: barra de estado ancha y fila libre al angostar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    exit_guard.resetForTesting();
    defer exit_guard.resetForTesting();
    var answer: std.ArrayList(u8) = .empty;
    try answer.appendSlice(alloc, "Lista de verificación:\n\n");
    for (1..ANSWER_LINES + 1) |i| try answer.print(alloc, "- RESP-{d:0>2} punto de verificación del inventario\n", .{i});
    var wire: Wire = .{ .alloc = alloc };
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 30,
        .cols = 100,
        .start_row = 1,
        .tmux = true,
        .tool_rows = .detailed,
        .welcome_art = true,
        .model_label = "openai/fake",
        .reply_values = &.{
            try toolcallReply(alloc, "printf 'salida-%s\\n' 1-1"),
            try toolcallReply(alloc, "printf 'salida-%s\\n' 1-2"),
            try toolcallReply(alloc, "printf 'salida-%s\\n' 1-3"),
            try usageReply(alloc, answer.items),
            try usageReply(alloc, "CORTA-2 listo."),
        },
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{}) },
        .frame_sink = wire.sink(),
    });
    defer app.deinit();
    var vt = try vt_mod.Vt.init(alloc, 30, 100, true);
    vt.scroll_on_clear = true;
    vt.reflow_narrow = true;
    var marks: std.ArrayList([]const u8) = .empty;
    try marks.appendSlice(alloc, &.{ "LARGA-uno", "salida-1-1", "salida-1-2", "salida-1-3" });
    for (1..ANSWER_LINES + 1) |i| try marks.append(alloc, try std.fmt.allocPrint(alloc, "RESP-{d:0>2} ", .{i}));
    try marks.appendSlice(alloc, &.{ "corta-dos", "CORTA-2" });

    try commitOnce(app);
    try submit(app, "LARGA-uno haz la lista");
    try commitOnce(app);
    try submit(app, "corta-dos");
    try commitOnce(app);
    try commitOnce(app);
    try vt.feed(wire.bytes.items);
    try expectHistoryCleanWith(alloc, &vt, marks.items, "tras los turnos");
    try keys(app, &wire, &vt, "\x0c");
    try expectHistoryCleanWith(alloc, &vt, marks.items, "tras ctrl+l");
    try keys(app, &wire, &vt, "\x0f");
    try keys(app, &wire, &vt, "\x0f");
    try expectHistoryCleanWith(alloc, &vt, marks.items, "tras ctrl+o");
    try resize(app, &wire, &vt, 22, 100);
    try expectHistoryCleanWith(alloc, &vt, marks.items, "tras encoger");
    try resize(app, &wire, &vt, 30, 100);
    try expectHistoryCleanWith(alloc, &vt, marks.items, "tras crecer");
    try resize(app, &wire, &vt, 30, 80);
    try expectHistoryCleanWith(alloc, &vt, marks.items, "tras angostar");
    try resize(app, &wire, &vt, 30, 100);
    try expectHistoryCleanWith(alloc, &vt, marks.items, "tras ensanchar");
}
