//! Panel de la cola: los mensajes que el usuario envía mientras el turno
//! trabaja, a la vista sobre el composer hasta que les toca.
//!
//!     ╭ En cola (2) · salen al terminar la tarea
//!     │ 1 también actualiza el README
//!     │ 2 y luego corre los tests
//!     ╰ ↑ editar o quitar · enter enviar ya
//!
//! Antes el mensaje desaparecía del composer al dar Enter y no volvía a verse
//! hasta que entraba a la conversación: no había forma de saber que estaba en
//! espera, ni de cambiarlo, ni de quitarlo sin cortar el turno con Esc.
//!
//! - Cada mensaje lleva su número: es el orden en que sale.
//! - Un mensaje ocupa a lo más `max_rows_per_message` filas; lo que no cabe
//!   termina en `…` (para verlo entero se sube al composer con ↑ y Enter).
//! - La última fila dice las teclas que valen en ese momento: con el
//!   composer vacío, cómo subir a la cola y cómo adelantar el envío; con un
//!   borrador, que Enter lo encola; con un mensaje elegido, cómo editarlo,
//!   quitarlo o volver.
//! - Ninguna fila pasa del ancho de la terminal. Los bytes de control de un
//!   mensaje llegan como texto (`\x1b`), nunca crudos.
//! - El panel no crece sin tope: muestra hasta `max_message_rows` filas de
//!   mensajes y el título dice cuántos se ven («3 de 7»).
const std = @import("std");
const display_width = @import("../shared/display_width.zig");
const input_presentation = @import("input_presentation.zig");
const render_input = @import("render_input.zig");
const row_text = @import("row_text.zig");

const Allocator = std.mem.Allocator;

/// Cuándo sale lo encolado.
pub const Delivery = enum {
    /// Al cerrar el turno en curso, cada mensaje como un prompt nuevo.
    task_end,
    /// «Enviar ya»: en el siguiente paso del turno en curso.
    next_step,
};

/// Lo que el footer necesita saber de la cola además de sus mensajes.
pub const View = struct {
    delivery: Delivery = .task_end,
    /// Mensaje elegido con ↑ (índice); null = el foco está en el composer.
    selected: ?usize = null,
    /// Hay algo para el modelo y todavía no se pidió «enviar ya».
    can_send_now: bool = false,
    /// El composer tiene un borrador: ahí ↑ y Enter son del borrador (↑
    /// mueve el cursor, Enter lo encola), no de la cola.
    has_draft: bool = false,
    is_light: bool = false,
};

pub const title = "En cola";
pub const when_task_end = "salen al terminar la tarea";
pub const when_next_step = "entran en el siguiente paso";

/// Filas de mensajes que el panel muestra como mucho.
pub const max_message_rows: u16 = 6;
pub const max_rows_per_message: u16 = render_input.max_steering_message_rows;
/// Título y fila de teclas.
pub const chrome_rows: u16 = 2;
/// Fila en blanco entre la fila de actividad del turno y el panel.
pub const top_gap_rows: u16 = 1;

const top_corner = "╭ ";
const rail = "│ ";
const bottom_corner = "╰ ";
const selected_mark = "❯";
const reset = "\x1b[0m";

/// Colores propios del panel (256 colores). El tema de fx es monocromo: con
/// él, la cola no se distinguía de la conversación.
pub const Palette = struct {
    frame: []const u8,
    title: []const u8,
    muted: []const u8,
    text: []const u8,
    selected: []const u8,
    key: []const u8,
};

pub const dark: Palette = .{
    .frame = "\x1b[38;5;67m",
    .title = "\x1b[1m\x1b[38;5;110m",
    .muted = "\x1b[38;5;243m",
    .text = "\x1b[38;5;249m",
    .selected = "\x1b[1m\x1b[38;5;255m",
    .key = "\x1b[38;5;110m",
};

pub const light: Palette = .{
    .frame = "\x1b[38;5;67m",
    .title = "\x1b[1m\x1b[38;5;25m",
    .muted = "\x1b[38;5;246m",
    .text = "\x1b[38;5;240m",
    .selected = "\x1b[1m\x1b[38;5;232m",
    .key = "\x1b[38;5;25m",
};

pub fn palette(is_light: bool) Palette {
    return if (is_light) light else dark;
}

/// Una tecla de la fila de ayuda: `↑ editar o quitar`.
pub const KeyHint = struct {
    key: []const u8,
    label: []const u8,
};

// De la más completa a la más corta: se usa la primera que cabe.
const composer_send_hints = [_][]const KeyHint{
    &.{ .{ .key = "↑", .label = "editar o quitar" }, .{ .key = "enter", .label = "enviar ya" } },
    &.{ .{ .key = "↑", .label = "editar" }, .{ .key = "enter", .label = "enviar ya" } },
    &.{ .{ .key = "↑", .label = "editar" }, .{ .key = "enter", .label = "ya" } },
    &.{.{ .key = "↑", .label = "editar" }},
};

const composer_hints = [_][]const KeyHint{
    &.{.{ .key = "↑", .label = "editar o quitar" }},
    &.{.{ .key = "↑", .label = "editar" }},
};

// Con un borrador en el composer no se anuncia ↑: no subiría a la cola.
const draft_hints = [_][]const KeyHint{
    &.{.{ .key = "enter", .label = "encolar también este" }},
    &.{.{ .key = "enter", .label = "encolar" }},
};

const selection_hints = [_][]const KeyHint{
    &.{ .{ .key = "enter", .label = "editar" }, .{ .key = "⌫", .label = "quitar" }, .{ .key = "↑↓", .label = "elegir" }, .{ .key = "esc", .label = "volver" } },
    &.{ .{ .key = "enter", .label = "editar" }, .{ .key = "⌫", .label = "quitar" }, .{ .key = "esc", .label = "volver" } },
    &.{ .{ .key = "enter", .label = "editar" }, .{ .key = "⌫", .label = "quitar" } },
    &.{.{ .key = "⌫", .label = "quitar" }},
};

const hint_separator = " · ";

fn hintWidth(hints: []const KeyHint) usize {
    var width: usize = 0;
    for (hints, 0..) |hint, index| {
        if (index > 0) width += display_width.visibleWidth(hint_separator);
        width += display_width.visibleWidth(hint.key) + 1 + display_width.visibleWidth(hint.label);
    }
    return width;
}

/// Las teclas que valen ahora, en la forma más completa que cabe en `width`
/// celdas (la esquina del marco ya descontada por quien llama).
pub fn keyHints(view: View, width: usize) []const KeyHint {
    const variants: []const []const KeyHint = if (view.selected != null)
        &selection_hints
    else if (view.has_draft)
        &draft_hints
    else if (view.can_send_now)
        &composer_send_hints
    else
        &composer_hints;
    for (variants) |variant| {
        if (hintWidth(variant) <= width) return variant;
    }
    return variants[variants.len - 1];
}

fn digits(value: usize) u16 {
    var n = value;
    var count: u16 = 1;
    while (n >= 10) : (n /= 10) count += 1;
    return count;
}

/// Celdas antes del texto de un mensaje: riel, número y un espacio.
pub fn prefixCells(count: usize) u16 {
    return 2 + digits(count) + 1;
}

/// Cómo se parte `message` en las filas del panel. `count` es el total de
/// mensajes en cola (fija el ancho del número).
pub fn messageLayout(message: []const u8, width: u16, count: usize) render_input.SteeringMessageLayout {
    // steering_message_layout ya descuenta dos celdas de riel.
    const extra = prefixCells(count) - 2;
    return render_input.steering_message_layout(message, width -| extra, true, max_rows_per_message);
}

/// Los mensajes que caben en `budget` filas.
pub const Window = struct {
    start: usize = 0,
    end: usize = 0,
    /// Filas del primer mensaje visible cuando se ve recortado (0 = entero).
    first_rows: u16 = 0,
    /// Filas del último mensaje visible cuando se ve recortado (0 = entero).
    last_rows: u16 = 0,

    pub fn count(self: Window) usize {
        return self.end - self.start;
    }
};

/// Ventana sobre la cola: los más nuevos, salvo que el elegido quede fuera;
/// entonces empieza en el elegido.
pub fn window(row_counts: []const u16, budget: u16, selected: ?usize) Window {
    if (row_counts.len == 0 or budget == 0) return .{};
    var win: Window = .{ .start = row_counts.len, .end = row_counts.len };
    var left = budget;
    while (win.start > 0 and left > 0) {
        const rows = row_counts[win.start - 1];
        win.start -= 1;
        if (rows >= left) {
            if (rows > left) win.first_rows = left;
            left = 0;
            break;
        }
        left -= rows;
    }
    const chosen = selected orelse return win;
    if (chosen >= win.start or chosen >= row_counts.len) return win;

    win = .{ .start = chosen, .end = chosen };
    left = budget;
    while (win.end < row_counts.len and left > 0) {
        const rows = row_counts[win.end];
        win.end += 1;
        if (rows >= left) {
            if (rows > left) win.last_rows = left;
            break;
        }
        left -= rows;
    }
    return win;
}

/// Filas que el panel pide al footer (título, mensajes, teclas), sin la fila
/// en blanco que lo separa del composer.
pub fn contentRows(messages: []const []const u8, width: u16) u16 {
    if (messages.len == 0) return 0;
    var rows: u16 = 0;
    for (messages) |message| {
        rows +|= messageLayout(message, width, messages.len).row_count;
        if (rows >= max_message_rows) break;
    }
    return @min(rows, max_message_rows) +| chrome_rows;
}

/// «En cola (2) · salen al terminar la tarea», o lo que quepa de eso.
pub fn composeHeaderRow(
    alloc: Allocator,
    count: usize,
    visible: usize,
    view: View,
    width: u16,
) !std.ArrayList(u8) {
    const pal = palette(view.is_light);
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width < 3) return row;

    var label_buf: [64]u8 = undefined;
    const label = if (visible < count)
        std.fmt.bufPrint(&label_buf, "{s} ({d} de {d})", .{ title, visible, count }) catch title
    else
        std.fmt.bufPrint(&label_buf, "{s} ({d})", .{ title, count }) catch title;
    const when = switch (view.delivery) {
        .task_end => when_task_end,
        .next_step => when_next_step,
    };
    const inner: usize = width - 2;
    const label_width = display_width.visibleWidth(label);
    const full_width = label_width + display_width.visibleWidth(hint_separator) + display_width.visibleWidth(when);

    try row.appendSlice(alloc, pal.frame);
    try row.appendSlice(alloc, top_corner);
    try row.appendSlice(alloc, pal.title);
    try row_text.appendClipped(alloc, &row, label, @intCast(inner));
    try row.appendSlice(alloc, reset);
    if (full_width <= inner) {
        try row.appendSlice(alloc, pal.muted);
        try row.appendSlice(alloc, hint_separator);
        try row.appendSlice(alloc, when);
        try row.appendSlice(alloc, reset);
    }
    return row;
}

/// «╰ ↑ editar o quitar · enter enviar ya».
pub fn composeHintRow(alloc: Allocator, view: View, width: u16) !std.ArrayList(u8) {
    const pal = palette(view.is_light);
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width < 3) return row;

    const inner: usize = width - 2;
    try row.appendSlice(alloc, pal.frame);
    try row.appendSlice(alloc, bottom_corner);
    try row.appendSlice(alloc, reset);
    var used: usize = 0;
    for (keyHints(view, inner), 0..) |hint, index| {
        var piece: std.ArrayList(u8) = .empty;
        defer piece.deinit(alloc);
        if (index > 0) {
            try piece.appendSlice(alloc, pal.muted);
            try piece.appendSlice(alloc, hint_separator);
        }
        try piece.appendSlice(alloc, pal.key);
        try piece.appendSlice(alloc, hint.key);
        try piece.appendSlice(alloc, pal.muted);
        try piece.append(alloc, ' ');
        try piece.appendSlice(alloc, hint.label);
        try row_text.appendClipped(alloc, &row, piece.items, @intCast(inner - used));
        used += display_width.visibleWidthIgnoringAnsi(piece.items);
        if (used >= inner) break;
    }
    try row.appendSlice(alloc, reset);
    return row;
}

/// Las filas de un mensaje: `│ 2 texto` y, si sigue, `│   más texto…`.
pub fn composeMessageRows(
    alloc: Allocator,
    message: []const u8,
    index: usize,
    count: usize,
    row_limit: u16,
    view: View,
    width: u16,
) !input_presentation.ComposedInputRows {
    const pal = palette(view.is_light);
    var composed: input_presentation.ComposedInputRows = .{};
    errdefer composed.deinit(alloc);
    var layout = messageLayout(message, width, count);
    const limit = if (row_limit == 0) max_rows_per_message else @min(row_limit, max_rows_per_message);
    if (layout.row_count > limit) {
        layout.row_count = limit;
        layout.truncated = true;
    }
    const chosen = view.selected != null and view.selected.? == index;
    const number_cells = digits(count);
    for (0..layout.row_count) |row_index| {
        var row: std.ArrayList(u8) = .empty;
        errdefer row.deinit(alloc);
        if (width >= prefixCells(count)) {
            try row.appendSlice(alloc, pal.frame);
            try row.appendSlice(alloc, rail);
            if (row_index == 0) {
                if (chosen) {
                    try row.appendSlice(alloc, pal.key);
                    try row.appendSlice(alloc, selected_mark);
                    var pad: u16 = 1;
                    while (pad < number_cells) : (pad += 1) try row.append(alloc, ' ');
                } else {
                    try row.appendSlice(alloc, pal.muted);
                    var number_buf: [24]u8 = undefined;
                    const number = std.fmt.bufPrint(&number_buf, "{d}", .{index + 1}) catch "";
                    var pad: usize = number.len;
                    while (pad < number_cells) : (pad += 1) try row.append(alloc, ' ');
                    try row.appendSlice(alloc, number);
                }
            } else {
                var pad: u16 = 0;
                while (pad < number_cells) : (pad += 1) try row.append(alloc, ' ');
            }
            try row.append(alloc, ' ');
            try row.appendSlice(alloc, reset);
        }
        try row.appendSlice(alloc, if (chosen) pal.selected else pal.text);
        try input_presentation.appendMessageLayoutRow(alloc, &row, layout, row_index);
        try row.appendSlice(alloc, reset);
        try composed.rows.append(alloc, row);
    }
    return composed;
}

/// El panel entero para `budget` filas (sin la fila en blanco de abajo). Con
/// poco lugar se queda primero sin título y luego sin la fila de teclas; al
/// menos una fila es siempre de un mensaje.
pub fn composeRows(
    alloc: Allocator,
    messages: []const []const u8,
    view: View,
    width: u16,
    budget: u16,
) !input_presentation.ComposedInputRows {
    var composed: input_presentation.ComposedInputRows = .{};
    errdefer composed.deinit(alloc);
    if (messages.len == 0 or budget == 0) return composed;

    var message_budget = budget;
    const show_hint = message_budget >= 2;
    if (show_hint) message_budget -= 1;
    const show_header = message_budget >= 2;
    if (show_header) message_budget -= 1;
    message_budget = @min(message_budget, max_message_rows);

    const row_counts = try alloc.alloc(u16, messages.len);
    defer alloc.free(row_counts);
    for (messages, row_counts) |message, *rows| {
        rows.* = @max(messageLayout(message, width, messages.len).row_count, 1);
    }
    const win = window(row_counts, message_budget, view.selected);

    if (show_header) {
        try appendOwnedRow(alloc, &composed, try composeHeaderRow(alloc, messages.len, win.count(), view, width));
    }
    for (messages[win.start..win.end], win.start..) |message, index| {
        const row_limit: u16 = if (index == win.start and win.first_rows > 0)
            win.first_rows
        else if (index + 1 == win.end and win.last_rows > 0)
            win.last_rows
        else
            0;
        var rows = try composeMessageRows(alloc, message, index, messages.len, row_limit, view, width);
        defer rows.deinit(alloc);
        while (rows.rows.items.len > 0) {
            try appendOwnedRow(alloc, &composed, rows.rows.orderedRemove(0));
        }
    }
    if (show_hint) {
        try appendOwnedRow(alloc, &composed, try composeHintRow(alloc, view, width));
    }
    return composed;
}

/// `row` pasa a ser de `composed`; si no entra, se libera aquí.
fn appendOwnedRow(alloc: Allocator, composed: *input_presentation.ComposedInputRows, row: std.ArrayList(u8)) !void {
    var owned = row;
    composed.rows.append(alloc, owned) catch |err| {
        owned.deinit(alloc);
        return err;
    };
}
