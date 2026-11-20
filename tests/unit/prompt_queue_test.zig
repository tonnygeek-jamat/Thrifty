//! CONTRATO unit:prompt-queue — la cola de mensajes que el usuario envía
//! mientras el turno trabaja.
//!
//! Antes el mensaje desaparecía del composer al dar Enter y no volvía a verse
//! hasta que entraba a la conversación; no había forma de cambiarlo ni de
//! quitarlo sin cortar el turno. Aquí se fija:
//!
//! - El panel: título con la cuenta y cuándo salen, mensajes numerados,
//!   fila de teclas; nada pasa del ancho de la terminal.
//! - Las teclas durante el turno: ↑ sube a la cola, ↑↓ eligen, Enter sube el
//!   elegido al composer, Backspace lo quita, Esc vuelve sin cortar el turno.
//! - «Enviar ya»: Enter con el composer vacío.
const std = @import("std");
const testing = std.testing;
const tui = @import("miniswe").tui;
const panel = tui.queue_panel;
const display_width = tui.display_width;

/// `text` sin secuencias de escape.
fn plain(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = @max(display_width.ansiSequenceEnd(text, i), i + 1);
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.items;
}

/// El panel como filas de texto llano.
fn panelRows(alloc: std.mem.Allocator, messages: []const []const u8, view: panel.View, width: u16, budget: u16) ![]const []const u8 {
    var composed = try panel.composeRows(alloc, messages, view, width, budget);
    defer composed.deinit(alloc);
    var rows: std.ArrayList([]const u8) = .empty;
    for (composed.rows.items) |row| {
        try testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        try testing.expect(std.unicode.utf8ValidateSlice(row.items));
        try rows.append(alloc, try plain(alloc, row.items));
    }
    return rows.items;
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

// ---------- el panel ----------

test "panel: título con la cuenta y cuándo salen, mensajes numerados y teclas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{ "también actualiza el README", "y luego corre los tests" };
    const rows = try panelRows(alloc, &messages, .{ .can_send_now = true }, 80, 8);

    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqualStrings("╭ En cola (2) · salen al terminar la tarea", rows[0]);
    try testing.expectEqualStrings("│ 1 también actualiza el README", rows[1]);
    try testing.expectEqualStrings("│ 2 y luego corre los tests", rows[2]);
    try testing.expectEqualStrings("╰ ↑ editar o quitar · enter enviar ya", rows[3]);
}

test "panel: «enviar ya» pedido cambia el título y deja de ofrecerse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{"usa python mejor"};
    const rows = try panelRows(alloc, &messages, .{ .delivery = .next_step }, 80, 8);

    try testing.expectEqualStrings("╭ En cola (1) · entran en el siguiente paso", rows[0]);
    try testing.expectEqualStrings("╰ ↑ editar o quitar", rows[2]);
}

test "panel: sin nada para el modelo no se ofrece «enviar ya»" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{"/compact"};
    const rows = try panelRows(alloc, &messages, .{ .can_send_now = false }, 80, 8);
    try testing.expect(!contains(rows[rows.len - 1], "enviar ya"));
}

test "panel: con un borrador en el composer la tecla que se anuncia es la del borrador" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{"primero"};
    const rows = try panelRows(alloc, &messages, .{ .can_send_now = true, .has_draft = true }, 80, 8);
    try testing.expectEqualStrings("╰ enter encolar también este", rows[rows.len - 1]);
    const narrow = try panelRows(alloc, &messages, .{ .has_draft = true }, 20, 8);
    try testing.expectEqualStrings("╰ enter encolar", narrow[narrow.len - 1]);
    // Con un mensaje elegido mandan las teclas de la cola aunque haya borrador.
    const chosen = try panelRows(alloc, &messages, .{ .selected = 0, .has_draft = true }, 80, 8);
    try testing.expect(contains(chosen[chosen.len - 1], "enter editar"));
}

test "panel: el mensaje elegido lleva la marca y las teclas son las de la cola" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{ "primero", "segundo" };
    const rows = try panelRows(alloc, &messages, .{ .selected = 1, .can_send_now = true }, 80, 8);

    try testing.expectEqualStrings("│ 1 primero", rows[1]);
    try testing.expectEqualStrings("│ ❯ segundo", rows[2]);
    try testing.expectEqualStrings("╰ enter editar · ⌫ quitar · ↑↓ elegir · esc volver", rows[3]);

    // El elegido se pinta distinto de los demás (no sólo la marca).
    var composed = try panel.composeRows(alloc, &messages, .{ .selected = 1 }, 80, 8);
    defer composed.deinit(alloc);
    try testing.expect(contains(composed.rows.items[2].items, panel.dark.selected));
    try testing.expect(!contains(composed.rows.items[1].items, panel.dark.selected));
}

test "panel: un mensaje largo ocupa dos filas y termina en puntos suspensivos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{"uno dos tres cuatro cinco seis siete ocho nueve diez FINAL_OCULTO"};
    const rows = try panelRows(alloc, &messages, .{}, 30, 8);

    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expect(std.mem.startsWith(u8, rows[1], "│ 1 uno dos tres"));
    // La segunda fila no repite el número: es el mismo mensaje.
    try testing.expect(std.mem.startsWith(u8, rows[2], "│   "));
    try testing.expect(std.mem.endsWith(u8, rows[2], "…"));
    for (rows) |row| try testing.expect(!contains(row, "FINAL_OCULTO"));
}

test "panel: los saltos de línea del mensaje se respetan y los bytes de control llegan como texto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{ "línea uno\nlínea dos\nlínea tres", "antes\x1b[2Jdespués" };
    var composed = try panel.composeRows(alloc, &messages, .{}, 60, 8);
    defer composed.deinit(alloc);
    for (composed.rows.items) |row| try testing.expect(!contains(row.items, "\x1b[2J"));

    const rows = try panelRows(alloc, &messages, .{}, 60, 8);
    try testing.expectEqualStrings("│ 1 línea uno", rows[1]);
    try testing.expectEqualStrings("│   línea dos…", rows[2]);
    try testing.expectEqualStrings("│ 2 antes\\x1b[2Jdespués", rows[3]);
}

test "panel: ninguna fila pasa del ancho, en anchos de 3 a 200" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{
        "también actualiza el README y agrega una sección de instalación con los pasos para Windows",
        "界海語界海語界海語界海語界海語",
        "corto",
    };
    for ([_]u16{ 3, 5, 8, 12, 20, 31, 40, 80, 200 }) |width| {
        for ([_]?usize{ null, 0, 2 }) |selected| {
            // panelRows comprueba el ancho de cada fila.
            const rows = try panelRows(alloc, &messages, .{ .selected = selected, .can_send_now = true }, width, 8);
            try testing.expect(rows.len <= 8);
        }
    }
}

test "panel: en terminal angosta las teclas se acortan, no se parten" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{"mensaje"};

    const mid = try panelRows(alloc, &messages, .{ .can_send_now = true }, 30, 8);
    try testing.expectEqualStrings("╰ ↑ editar · enter enviar ya", mid[mid.len - 1]);
    // El título deja de decir cuándo salen antes que partirse.
    try testing.expectEqualStrings("╭ En cola (1)", mid[0]);

    const narrow = try panelRows(alloc, &messages, .{ .can_send_now = true }, 14, 8);
    try testing.expectEqualStrings("╰ ↑ editar", narrow[narrow.len - 1]);

    const chosen = try panelRows(alloc, &messages, .{ .selected = 0 }, 30, 8);
    try testing.expectEqualStrings("╰ enter editar · ⌫ quitar", chosen[chosen.len - 1]);
}

test "panel: con muchos mensajes muestra los últimos y el título dice cuántos se ven" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{ "m1", "m2", "m3", "m4", "m5", "m6", "m7", "m8", "m9" };
    try testing.expectEqual(panel.max_message_rows + panel.chrome_rows, panel.contentRows(&messages, 80));

    const rows = try panelRows(alloc, &messages, .{}, 80, panel.contentRows(&messages, 80));
    try testing.expectEqual(@as(usize, 8), rows.len);
    try testing.expectEqualStrings("╭ En cola (6 de 9) · salen al terminar la tarea", rows[0]);
    try testing.expectEqualStrings("│ 4 m4", rows[1]);
    try testing.expectEqualStrings("│ 9 m9", rows[6]);
}

test "panel: el mensaje elegido siempre se ve aunque sea de los viejos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{ "m1", "m2", "m3", "m4", "m5", "m6", "m7", "m8", "m9" };
    const rows = try panelRows(alloc, &messages, .{ .selected = 1 }, 80, 8);
    try testing.expectEqualStrings("│ ❯ m2", rows[1]);
    try testing.expectEqualStrings("│ 7 m7", rows[6]);
}

test "panel: con dos dígitos los números quedan alineados" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var messages: [10][]const u8 = undefined;
    for (&messages, 0..) |*message, index| message.* = try std.fmt.allocPrint(alloc, "m{d}", .{index + 1});
    const rows = try panelRows(alloc, &messages, .{ .selected = 8 }, 80, 8);
    try testing.expectEqualStrings("│  5 m5", rows[1]);
    try testing.expectEqualStrings("│ ❯  m9", rows[5]);
    try testing.expectEqualStrings("│ 10 m10", rows[6]);
}

test "panel: con poco lugar se queda sin título y luego sin teclas, nunca sin mensaje" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{ "primero", "segundo" };

    const one = try panelRows(alloc, &messages, .{}, 80, 1);
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqualStrings("│ 2 segundo", one[0]);

    const two = try panelRows(alloc, &messages, .{}, 80, 2);
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqualStrings("│ 2 segundo", two[0]);
    try testing.expectEqualStrings("╰ ↑ editar o quitar", two[1]);

    const three = try panelRows(alloc, &messages, .{}, 80, 3);
    try testing.expectEqualStrings("╭ En cola (1 de 2) · salen al terminar la tarea", three[0]);
    try testing.expectEqualStrings("│ 2 segundo", three[1]);

    const none = try panelRows(alloc, &messages, .{}, 80, 0);
    try testing.expectEqual(@as(usize, 0), none.len);
    try testing.expectEqual(@as(u16, 0), panel.contentRows(&.{}, 80));
}

test "panel: tema claro usa su propia paleta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const messages = [_][]const u8{"mensaje"};
    var composed = try panel.composeRows(alloc, &messages, .{ .is_light = true }, 80, 8);
    defer composed.deinit(alloc);
    try testing.expect(contains(composed.rows.items[0].items, panel.light.title));
    try testing.expect(!contains(composed.rows.items[0].items, panel.dark.title));
}

test "ventana: los más nuevos caben primero; el elegido manda" {
    const ones = [_]u16{ 1, 1, 1, 1, 1 };
    try testing.expectEqual(panel.Window{ .start = 2, .end = 5 }, panel.window(&ones, 3, null));
    try testing.expectEqual(panel.Window{ .start = 2, .end = 5 }, panel.window(&ones, 3, 4));
    try testing.expectEqual(panel.Window{ .start = 0, .end = 3 }, panel.window(&ones, 3, 0));
    try testing.expectEqual(panel.Window{ .start = 0, .end = 5 }, panel.window(&ones, 9, null));
    try testing.expectEqual(panel.Window{}, panel.window(&ones, 0, null));
    try testing.expectEqual(panel.Window{}, panel.window(&.{}, 3, null));

    // Un mensaje de dos filas que no cabe entero se ve recortado.
    const mixed = [_]u16{ 2, 2, 1 };
    try testing.expectEqual(panel.Window{ .start = 1, .end = 3, .first_rows = 1 }, panel.window(&mixed, 2, null));
    try testing.expectEqual(panel.Window{ .start = 0, .end = 2, .last_rows = 1 }, panel.window(&mixed, 3, 0));
}

// ---------- las teclas durante el turno ----------

/// El footer que el app pintaría ahora, como filas de texto llano en orden.
fn footerText(alloc: std.mem.Allocator, app: *tui.app.ThriftyApp) ![]const u8 {
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    var row_number: u16 = 0;
    while (row_number <= 200) : (row_number += 1) {
        for (frame.rows.items) |row| {
            if (row.row != row_number) continue;
            try out.appendSlice(alloc, try plain(alloc, row.text.items));
            try out.append(alloc, '\n');
        }
    }
    return out.items;
}

fn turnApp(alloc: std.mem.Allocator) !*tui.app.ThriftyApp {
    const app = try tui.app.ThriftyApp.init(alloc, .{ .rows = 30, .cols = 80 });
    app.thinking = true;
    app.turn_in_flight = true;
    return app;
}

const up = "\x1b[A";
const down = "\x1b[B";
const esc = "\x1b";
const backspace = "\x7f";
const delete = "\x1b[3~";

test "teclas: Enter encola y el footer muestra el panel" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();

    try testing.expect(app.renderContext().queue_panel == null);
    app.handleTurnInput("también actualiza el README\r");
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());
    try testing.expectEqualStrings("", app.composerTextForTesting());

    const view = app.renderContext().queue_panel orelse return error.SinPanel;
    try testing.expectEqual(panel.Delivery.task_end, view.delivery);
    try testing.expect(view.can_send_now);
    try testing.expectEqual(@as(?usize, null), view.selected);

    const frame = try footerText(alloc, app);
    try testing.expect(contains(frame, "╭ En cola (1) · salen al terminar la tarea\n"));
    try testing.expect(contains(frame, "│ 1 también actualiza el README\n"));
    try testing.expect(contains(frame, "╰ ↑ editar o quitar · enter enviar ya\n"));
    // El panel va encima del composer, con una fila en blanco entre ambos.
    const hint_at = std.mem.indexOf(u8, frame, "╰ ↑ editar") orelse return error.SinTeclas;
    const composer_at = std.mem.indexOf(u8, frame, "┃") orelse return error.SinComposer;
    try testing.expect(hint_at < composer_at);
    try testing.expect(contains(frame[hint_at..composer_at], "\n\n"));
}

test "teclas: el panel se ve también mientras corre un comando (no sólo con el modelo pensando)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("mensaje en espera\r");
    // Con un comando corriendo `thinking` es false: antes ahí la cola no se pintaba.
    app.thinking = false;
    const frame = try footerText(alloc, app);
    try testing.expect(contains(frame, "En cola (1)"));
    try testing.expect(contains(frame, "mensaje en espera"));
}

test "teclas: el footer marca el mensaje elegido y cambia las teclas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("uno\r");
    app.handleTurnInput("dos\r");
    app.handleTurnInput(up ++ up);
    const frame = try footerText(alloc, app);
    try testing.expect(contains(frame, "│ ❯ uno\n"));
    try testing.expect(contains(frame, "│ 2 dos\n"));
    try testing.expect(contains(frame, "╰ enter editar · ⌫ quitar · ↑↓ elegir · esc volver\n"));
}

test "teclas: en una terminal de 12 filas la cola deja lugar a la conversación" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try tui.app.ThriftyApp.init(alloc, .{ .rows = 12, .cols = 46 });
    defer app.deinit();
    app.thinking = true;
    app.turn_in_flight = true;
    for ([_][]const u8{ "uno\r", "dos\r", "tres\r", "cuatro\r", "cinco\r", "seis\r", "siete\r" }) |keys| app.handleTurnInput(keys);
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    var top: u16 = std.math.maxInt(u16);
    var bottom: u16 = 0;
    for (frame.rows.items) |row| {
        top = @min(top, row.row);
        bottom = @max(bottom, row.row);
    }
    // El footer entero (cola, composer y barra de estado) ocupa a lo más
    // siete filas: quedan cinco para la conversación y la fila de actividad.
    try testing.expect(bottom - top + 1 <= 7);
    const text = try footerText(alloc, app);
    // Se ve el más nuevo y las teclas; los viejos esperan fuera de la vista.
    try testing.expect(contains(text, "│ 7 siete\n"));
    try testing.expect(contains(text, "╰ ↑ editar o quitar"));
    try testing.expect(!contains(text, "tres"));
    // El mensaje elegido se trae a la vista.
    app.handleTurnInput(up ++ up ++ up);
    const chosen = try footerText(alloc, app);
    try testing.expect(contains(chosen, "│ ❯ cinco\n"));
}

test "teclas: en una terminal baja el panel se encoge y el composer sigue visible" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try tui.app.ThriftyApp.init(alloc, .{ .rows = 8, .cols = 60 });
    defer app.deinit();
    app.thinking = true;
    app.turn_in_flight = true;
    for ([_][]const u8{ "uno\r", "dos\r", "tres\r", "cuatro\r", "cinco\r" }) |keys| app.handleTurnInput(keys);
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    for (frame.rows.items) |row| try testing.expect(row.row <= 8);
    const text = try footerText(alloc, app);
    try testing.expect(contains(text, "┃"));
    try testing.expect(contains(text, "cinco"));
}

test "teclas: ↑ sube a la cola desde el composer vacío; ↑↓ eligen; ↓ en el último vuelve" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("uno\r");
    app.handleTurnInput("dos\r");
    app.handleTurnInput("tres\r");

    app.handleTurnInput(up);
    try testing.expectEqual(@as(?usize, 2), app.queueSelectedForTesting());
    app.handleTurnInput(up);
    try testing.expectEqual(@as(?usize, 1), app.queueSelectedForTesting());
    app.handleTurnInput(up ++ up ++ up);
    try testing.expectEqual(@as(?usize, 0), app.queueSelectedForTesting());
    app.handleTurnInput(down);
    try testing.expectEqual(@as(?usize, 1), app.queueSelectedForTesting());
    app.handleTurnInput(down ++ down);
    try testing.expectEqual(@as(?usize, null), app.queueSelectedForTesting());
    // Nada se movió ni se perdió.
    try testing.expectEqual(@as(usize, 3), app.steeringCountForTesting());
    try testing.expectEqualStrings("", app.composerTextForTesting());
}

test "teclas: con un borrador en el composer ↑ sigue siendo del composer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("uno\r");
    app.handleTurnInput("borrador");
    app.handleTurnInput(up);
    try testing.expectEqual(@as(?usize, null), app.queueSelectedForTesting());
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());
    // Y el panel no anuncia una tecla que ahí no sube a la cola.
    const frame = try footerText(alloc, app);
    try testing.expect(contains(frame, "╰ enter encolar también este\n"));
    try testing.expect(!contains(frame, "↑ editar"));
}

test "teclas: sin cola ↑ no elige nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput(up);
    try testing.expectEqual(@as(?usize, null), app.queueSelectedForTesting());
}

test "teclas: Backspace quita el elegido y el foco pasa al vecino" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("uno\r");
    app.handleTurnInput("dos\r");
    app.handleTurnInput("tres\r");

    app.handleTurnInput(up ++ up);
    app.handleTurnInput(backspace);
    try testing.expectEqual(@as(usize, 2), app.steeringCountForTesting());
    try testing.expectEqualStrings("uno", app.queuedTextForTesting(0));
    try testing.expectEqualStrings("tres", app.queuedTextForTesting(1));
    try testing.expectEqual(@as(?usize, 1), app.queueSelectedForTesting());
    // Nada llegó al composer.
    try testing.expectEqualStrings("", app.composerTextForTesting());

    // La tecla Supr hace lo mismo; al vaciarse la cola el foco vuelve al composer.
    app.handleTurnInput(delete);
    try testing.expectEqual(@as(?usize, 0), app.queueSelectedForTesting());
    app.handleTurnInput(delete);
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
    try testing.expectEqual(@as(?usize, null), app.queueSelectedForTesting());
    try testing.expect(app.renderContext().queue_panel == null);
    try testing.expect(!app.cancel_requested);
}

test "teclas: Enter sube el elegido al composer y Enter lo devuelve a su lugar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("uno\r");
    app.handleTurnInput("dos\r");
    app.handleTurnInput("tres\r");

    app.handleTurnInput(up ++ up ++ "\r");
    try testing.expectEqualStrings("dos", app.composerTextForTesting());
    try testing.expectEqual(@as(usize, 2), app.steeringCountForTesting());
    try testing.expectEqual(@as(?usize, null), app.queueSelectedForTesting());
    // Subirlo no es «enviar ya».
    try testing.expect(!app.queueSendNowForTesting());

    app.handleTurnInput(" corregido\r");
    try testing.expectEqual(@as(usize, 3), app.steeringCountForTesting());
    try testing.expectEqualStrings("uno", app.queuedTextForTesting(0));
    try testing.expectEqualStrings("dos corregido", app.queuedTextForTesting(1));
    try testing.expectEqualStrings("tres", app.queuedTextForTesting(2));
    try testing.expectEqualStrings("", app.composerTextForTesting());

    // El siguiente mensaje nuevo va al final, no al lugar del editado.
    app.handleTurnInput("cuatro\r");
    try testing.expectEqualStrings("cuatro", app.queuedTextForTesting(3));
}

test "teclas: vaciar el composer descarta el mensaje que se subió a editar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("uno\r");
    app.handleTurnInput("dos\r");

    app.handleTurnInput(up ++ up ++ "\r");
    try testing.expectEqualStrings("uno", app.composerTextForTesting());
    app.handleTurnInput("\x15"); // Ctrl+U
    try testing.expectEqualStrings("", app.composerTextForTesting());
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());

    // Lo que se escriba después es un mensaje nuevo: va al final.
    app.handleTurnInput("nuevo\r");
    try testing.expectEqualStrings("dos", app.queuedTextForTesting(0));
    try testing.expectEqualStrings("nuevo", app.queuedTextForTesting(1));
}

test "teclas: Alt+Enter o pegar con un mensaje elegido devuelven el foco al composer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("uno\r");

    app.handleTurnInput(up);
    try testing.expectEqual(@as(?usize, 0), app.queueSelectedForTesting());
    app.handleTurnInput("\x1b\r"); // Alt+Enter: salto de línea en el composer
    try testing.expectEqual(@as(?usize, null), app.queueSelectedForTesting());
    try testing.expectEqualStrings("\n", app.composerTextForTesting());
    try app.composer.edit_state.setText(alloc, "");

    app.handleTurnInput(up);
    try testing.expectEqual(@as(?usize, 0), app.queueSelectedForTesting());
    app.handleTurnInput("\x1b[200~pegado\x1b[201~");
    try testing.expectEqual(@as(?usize, null), app.queueSelectedForTesting());
    try testing.expectEqualStrings("pegado", app.composerTextForTesting());
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());
}

test "teclas: Esc con un mensaje elegido vuelve al composer sin cortar el turno; el siguiente Esc sí corta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("uno\r");
    app.handleTurnInput("dos\r");

    app.handleTurnInput(up);
    app.handleTurnInput(esc);
    try testing.expectEqual(@as(?usize, null), app.queueSelectedForTesting());
    try testing.expect(!app.cancel_requested);
    try testing.expectEqual(@as(usize, 2), app.steeringCountForTesting());

    app.handleTurnInput(esc);
    try testing.expect(app.cancel_requested);
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
    try testing.expectEqualStrings("uno\n\ndos", app.composerTextForTesting());
}

test "teclas: escribir con un mensaje elegido devuelve el foco al composer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("uno\r");
    app.handleTurnInput(up);
    app.handleTurnInput("x");
    try testing.expectEqual(@as(?usize, null), app.queueSelectedForTesting());
    try testing.expectEqualStrings("x", app.composerTextForTesting());
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());
}

test "teclas: Ctrl+C con un mensaje elegido corta el turno y devuelve la cola" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("uno\r");
    app.handleTurnInput(up);
    app.handleTurnInput("\x03");
    try testing.expect(app.cancel_requested);
    try testing.expectEqual(@as(?usize, null), app.queueSelectedForTesting());
    try testing.expectEqualStrings("uno", app.composerTextForTesting());
}

test "enviar ya: Enter con el composer vacío lo pide; el panel lo dice" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();

    // Sin cola, Enter vacío no pide nada.
    app.handleTurnInput("\r");
    try testing.expect(!app.queueSendNowForTesting());

    app.handleTurnInput("usa python mejor\r");
    try testing.expect(!app.queueSendNowForTesting());
    // Unos espacios y Enter sólo limpian el composer.
    app.handleTurnInput("   \r");
    try testing.expect(!app.queueSendNowForTesting());
    try testing.expectEqualStrings("", app.composerTextForTesting());

    app.handleTurnInput("\r");
    try testing.expect(app.queueSendNowForTesting());
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());
    const view = app.renderContext().queue_panel orelse return error.SinPanel;
    try testing.expectEqual(panel.Delivery.next_step, view.delivery);
    try testing.expect(!view.can_send_now);
}

test "enviar ya: un comando / encolado no es para el modelo y no se adelanta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    // Con el menú de comandos abierto y el comando ya completo, Enter lo encola.
    app.handleTurnInput("/usage\r");
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());
    try testing.expectEqualStrings("/usage", app.queuedTextForTesting(0));
    try testing.expectEqualStrings("", app.composerTextForTesting());
    const view = app.renderContext().queue_panel orelse return error.SinPanel;
    try testing.expect(!view.can_send_now);
    app.handleTurnInput("\r");
    try testing.expect(!app.queueSendNowForTesting());
}

test "un comando / a medias: el primer Enter lo completa y el segundo lo encola" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("/usag\r");
    try testing.expectEqualStrings("/usage", app.composerTextForTesting());
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
    app.handleTurnInput("\r");
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());
    try testing.expectEqualStrings("/usage", app.queuedTextForTesting(0));
}

test "enviar ya: quitar lo que se iba a enviar lo deja sin efecto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try turnApp(alloc);
    defer app.deinit();
    app.handleTurnInput("usa python mejor\r");
    app.handleTurnInput("\r");
    try testing.expect(app.queueSendNowForTesting());
    app.handleTurnInput(up ++ backspace);
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
    try testing.expect(!app.queueSendNowForTesting());
    // El siguiente mensaje vuelve a esperar al cierre del turno.
    app.handleTurnInput("otra cosa\r");
    try testing.expect(!app.queueSendNowForTesting());
}

test "/help nombra la cola y sus teclas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try tui.app.ThriftyApp.init(alloc, .{ .rows = 40, .cols = 120 });
    defer app.deinit();
    for ("/help") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const text = try app.transcriptTextForTesting(alloc);
    try testing.expect(contains(text, "during a turn it waits in the queue"));
    try testing.expect(contains(text, "send the queue now"));
    try testing.expect(contains(text, "pick a queued message"));
}
