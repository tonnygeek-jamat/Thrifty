//! Contrato C6 (PLAN_CARCASA §C6): ThriftyApp — el puente entre el arnés de
//! Thrifty (modelos/agentes del clon) y la carcasa TUI REAL de fx: posee el
//! composer verbatim (C2), alimenta el TranscriptRuntime real (C5) con los
//! turnos del modelo, y responde a los EventLoopCallbacks del event loop
//! verbatim. Sustituye al Host improvisado de v2 según el ledger #26.
//!
//! Pines: composición por bytes a través del composer real, submit que
//! consulta al modelo determinista y deja el turno del usuario y la
//! respuesta en el transcript, callbacks cableados al event loop, costo del
//! turno alimentando la vista de uso (msg.extra.cost, decisión aprobada), y
//! borrado por codepoint. La cobertura visual completa llega con
//! integration:tui-boot-v3 (golden bytes) y e2e:tui-cli.

const std = @import("std");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
const testing = std.testing;

test "ThriftyApp compone con el composer real: bytes imprimibles al edit_state" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{ "respuesta uno", "respuesta dos" },
    });
    defer app.deinit();

    try app.ingestByte('h');
    try app.ingestByte('i');
    try testing.expectEqualStrings("hi", app.composer.edit_state.input.items);
    try testing.expectEqual(@as(usize, 2), app.composer.edit_state.cursor);
}

test "0x7f borra un codepoint completo sin partir UTF-8" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"x"} });
    defer app.deinit();

    for ("ñ") |b| try app.ingestByte(b);
    for ("a") |b| try app.ingestByte(b);
    try app.ingestByte(0x7f);
    try testing.expectEqualStrings("ñ", app.composer.edit_state.input.items);
    try app.ingestByte(0x7f);
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);
}

test "submit consulta al modelo y alimenta el transcript real" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"hola desde el modelo"},
    });
    defer app.deinit();

    for ("¿qué ves?") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    // El turno del usuario (prompt card) y la respuesta quedaron en el
    // store del TranscriptRuntime real.
    try testing.expect(app.lastUserEntryId() != null);
    const reply = try app.transcriptTextForTesting(alloc);
    defer alloc.free(reply);
    try testing.expect(std.mem.indexOf(u8, reply, "hola desde el modelo") != null);
    // El composer queda listo para el siguiente turno.
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);
}

test "los EventLoopCallbacks cablean el event loop verbatim" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"r"} });
    defer app.deinit();

    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.handle_byte(cb.ctx, 'o');
    try cb.handle_byte(cb.ctx, 'k');
    try testing.expectEqualStrings("ok", app.composer.edit_state.input.items);
    try cb.settle_delivery_epoch(cb.ctx);
    try cb.commit_frame(cb.ctx);
}

test "0x03 pide salir del event loop" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"r"} });
    defer app.deinit();

    var should_exit = false;
    _ = app.callbacks(&should_exit);
    try app.ingestByte(0x03);
    try testing.expect(app.exitRequested());
    try testing.expect(should_exit);
}

test "el costo del turno alimenta la vista de uso" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"r"} });
    defer app.deinit();

    try testing.expectEqual(@as(f64, 0), app.totalCost());
    app.registerTurnCost(0.25);
    app.registerTurnCost(1.5);
    try testing.expectEqual(@as(f64, 1.75), app.totalCost());
    try testing.expect(app.usageTurns() == 2);
}

test "submit vacío no consulta ni escribe el transcript" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"no debe aparecer"} });
    defer app.deinit();

    try app.ingestByte('\r');
    try testing.expect(app.lastUserEntryId() == null);
    try testing.expectEqual(@as(usize, 0), app.stepsUsed());
}

// ---------------------------------------------------------------------------
// Golden del footer fx real (integration:tui-boot-v3 los cubre por PTY;
// aquí van los bytes exactos que el pipeline produce para este estado).
// ---------------------------------------------------------------------------

fn footerRowText(
    alloc: std.mem.Allocator,
    app: *app_mod.ThriftyApp,
    row_number: u16,
) ![]const u8 {
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    for (frame.rows.items) |row| {
        if (row.row == row_number) return try alloc.dupe(u8, row.text.items);
    }
    return error.TestUnexpectedResult;
}

test "el footer fx real: prompt rail, input y hint con bytes exactos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .rows = 12,
        .cols = 80,
        .model_label = "gpt-5.1",
    });
    defer app.deinit();

    for ("hi") |b| try app.ingestByte(b);

    // Fila de input: el rail blanco conectado de fx (┃) + espacio + texto +
    // erase-to-EOL.
    const input_row = try footerRowText(alloc, app, 4);
    try testing.expectEqualStrings("\x1b[38;5;255m┃\x1b[0m hi\x1b[K", input_row);

    // Hint row: modo ask + etiqueta del modelo, dim.
    const hint_row = try footerRowText(alloc, app, 6);
    try testing.expectEqualStrings("\x1b[38;5;245mask · gpt-5.1\x1b[0m", hint_row);

    // Divisor superior: 80 celdas de ─ con el color divider de fx_dark.
    const divider = try footerRowText(alloc, app, 3);
    try testing.expect(divider.len == 255);
    try testing.expect(std.mem.startsWith(u8, divider, "\x1b[38;5;240m"));
    var dashes: usize = 0;
    var i: usize = 0;
    while (i + 3 <= divider.len) : (i += 1) {
        if (std.mem.eql(u8, divider[i .. i + 3], "─")) {
            dashes += 1;
            i += 2;
        }
    }
    try testing.expectEqual(@as(usize, 80), dashes);

    // El cursor queda en la fila de input, tras "hi".
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    try testing.expectEqual(@as(u16, 4), frame.cursor.row);
    try testing.expectEqual(@as(u16, 5), frame.cursor.col);
    try testing.expect(frame.cursor_visible);
}

test "el pipeline no corrompe UTF-8 del contenido del modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const content = "\u{a1}Hola! \u{1f44b} \u{bf}En qu\u{e9} puedo ayudarte hoy? \u{2014}claro\u{2014}";
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{content} });
    defer app.deinit();

    for ("hi") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    // El transcript no debe re-codificar: los bytes UTF-8 originales deben
    // sobrevivir (y NO aparecer su forma doble-codificada C3 82/83).
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "\u{a1}Hola!") != null);
    try testing.expect(std.mem.indexOf(u8, t, "\u{1f44b}") != null);
    try testing.expect(std.mem.indexOf(u8, t, "\u{bf}En qu\u{e9}") != null);
    // forma mojibake doble-codificada NO presente
    try testing.expect(std.mem.indexOf(u8, t, "\u{c2}\u{a1}") == null);
}

test "el frame proyecta '• Thinking' mientras el query está en vuelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"r"} });
    defer app.deinit();

    for ("hi") |b| try app.ingestByte(b);
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    app.thinking = true;
    try cb.commit_frame(cb.ctx);
    app.thinking = false;
    // La fila de actividad usa el estilo exacto de fx: bullet en
    // permission_auto_style + " Thinking", entre transcript y footer.
    const want_bullet = try std.fmt.allocPrint(alloc, "{s}•{s}", .{
        tui.theme.permission_auto_style,
        "\x1b[0m",
    });
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), want_bullet) != null);
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), " Thinking") != null);
}

test "commit_frame emite las rows del footer fx al frame" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"r"} });
    defer app.deinit();

    for ("ok") |b| try app.ingestByte(b);
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), " ok") != null);
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "ask") != null);
}
