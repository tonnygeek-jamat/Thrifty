//! Panel vivo de tareas (`todo_write`) sobre el composer.
//!
//!     ╭ Tasks ━━━─── 2/4 · Wire footer todo panel
//!     │ ✓ Add todo domain validation and types
//!     │ ✓ Register todo_write schema in actions_toolcall
//!     │ ● Wire footer todo panel
//!     ╰ ○ Run unit and integration test suites
//!
//! Comparte la gramática visual de `queue_panel.zig` (`╭`, `│`, `╰`):
//! - Encabezado con barra de progreso compacta, conteo `done/total` y el paso
//!   actualmente en curso (`in_progress`).
//! - Tope acotado de filas (`max_item_rows`) centrado alrededor del paso activo
//!   para nunca invadir el área de lectura en listas largas.
//! - Ninguna fila excede `width` columnas visibles ni deja secuencias ANSI
//!   abiertas o bytes de control crudos.
const std = @import("std");
const todo_mod = @import("../shared/todo_types.zig");
const display_width = @import("../shared/display_width.zig");
const input_presentation = @import("input_presentation.zig");
const row_text = @import("row_text.zig");

const Allocator = std.mem.Allocator;

pub const View = struct {
    items: []const todo_mod.Item = &.{},
    is_light: bool = false,
    truecolor: bool = false,
    color_enabled: bool = true,
};

pub const title = "Tasks";
pub const max_item_rows: u16 = 5;
pub const header_rows: u16 = 1;
pub const top_gap_rows: u16 = 1;
pub const bar_cells: usize = 6;

const top_corner = "╭ ";
const rail = "│ ";
const bottom_corner = "╰ ";
const separator = " · ";
const bar_filled_glyph = "━";
const bar_empty_glyph = "─";
const reset = "\x1b[0m";

pub const Palette = struct {
    frame: []const u8 = "",
    title: []const u8 = "",
    count: []const u8 = "",
    muted: []const u8 = "",
    bar_empty: []const u8 = "",
    done: []const u8 = "",
    active: []const u8 = "",
    pending_glyph: []const u8 = "",
    active_text: []const u8 = "",
    pending_text: []const u8 = "",
    done_text: []const u8 = "",
    reset: []const u8 = "",
};

pub const plain_palette: Palette = .{};

pub fn palette(view: View) Palette {
    if (!view.color_enabled) return plain_palette;
    if (view.is_light) {
        return if (view.truecolor) .{
            .frame = "\x1b[38;2;76;114;156m",
            .title = "\x1b[1m\x1b[38;5;233m",
            .count = "\x1b[38;5;238m",
            .muted = "\x1b[38;5;244m",
            .bar_empty = "\x1b[38;5;250m",
            .done = "\x1b[38;2;26;140;80m",
            .active = "\x1b[38;2;36;110;210m",
            .pending_glyph = "\x1b[38;5;245m",
            .active_text = "\x1b[1m\x1b[38;5;232m",
            .pending_text = "\x1b[38;5;237m",
            .done_text = "\x1b[38;5;245m",
            .reset = reset,
        } else .{
            .frame = "\x1b[38;5;67m",
            .title = "\x1b[1m\x1b[38;5;233m",
            .count = "\x1b[38;5;238m",
            .muted = "\x1b[38;5;244m",
            .bar_empty = "\x1b[38;5;250m",
            .done = "\x1b[38;5;28m",
            .active = "\x1b[38;5;26m",
            .pending_glyph = "\x1b[38;5;245m",
            .active_text = "\x1b[1m\x1b[38;5;232m",
            .pending_text = "\x1b[38;5;237m",
            .done_text = "\x1b[38;5;245m",
            .reset = reset,
        };
    }
    return if (view.truecolor) .{
        .frame = "\x1b[38;2;98;138;180m",
        .title = "\x1b[1m\x1b[38;5;255m",
        .count = "\x1b[38;5;251m",
        .muted = "\x1b[38;5;244m",
        .bar_empty = "\x1b[38;5;239m",
        .done = "\x1b[38;2;78;201;132m",
        .active = "\x1b[38;2;110;168;255m",
        .pending_glyph = "\x1b[38;5;242m",
        .active_text = "\x1b[1m\x1b[38;5;255m",
        .pending_text = "\x1b[38;5;250m",
        .done_text = "\x1b[38;5;243m",
        .reset = reset,
    } else .{
        .frame = "\x1b[38;5;67m",
        .title = "\x1b[1m\x1b[38;5;255m",
        .count = "\x1b[38;5;251m",
        .muted = "\x1b[38;5;244m",
        .bar_empty = "\x1b[38;5;239m",
        .done = "\x1b[38;5;78m",
        .active = "\x1b[38;5;75m",
        .pending_glyph = "\x1b[38;5;242m",
        .active_text = "\x1b[1m\x1b[38;5;255m",
        .pending_text = "\x1b[38;5;250m",
        .done_text = "\x1b[38;5;243m",
        .reset = reset,
    };
}

/// Filas de contenido que pide el panel (cabecera + ítems visibles, con fila
/// de resumen `+N more` si la lista supera `max_item_rows`).
pub fn contentRows(items: []const todo_mod.Item) u16 {
    if (items.len == 0) return 0;
    const item_rows: u16 = @intCast(@min(items.len, max_item_rows));
    return header_rows +| item_rows;
}

const Window = struct {
    start: usize,
    end: usize,
    has_more_footer: bool,
};

fn computeWindow(items: []const todo_mod.Item, item_budget: u16) Window {
    if (item_budget == 0 or items.len == 0) {
        return .{ .start = 0, .end = 0, .has_more_footer = false };
    }
    if (items.len <= item_budget) {
        return .{ .start = 0, .end = items.len, .has_more_footer = false };
    }
    const has_more = item_budget >= 2;
    const visible_slots: usize = if (has_more) item_budget - 1 else 1;

    var focus: ?usize = null;
    for (items, 0..) |it, idx| {
        if (it.status == .in_progress) {
            focus = idx;
            break;
        }
    }
    if (focus == null) {
        var idx = items.len;
        while (idx > 0) {
            idx -= 1;
            if (items[idx].status == .completed) {
                focus = idx;
                break;
            }
        }
    }
    const anchor = focus orelse 0;
    // Dejamos ver 1 tarea recién completada arriba del paso activo si cabe.
    const lead: usize = if (visible_slots >= 3) 1 else 0;
    const start = @min(anchor -| lead, items.len - visible_slots);
    return .{
        .start = start,
        .end = start + visible_slots,
        .has_more_footer = has_more,
    };
}

fn appendProgressBar(alloc: Allocator, out: *std.ArrayList(u8), summary: todo_mod.Summary, pal: Palette) !void {
    if (summary.total == 0) return;
    const done_cells: usize = (summary.done * bar_cells) / summary.total;
    const has_active_cell = summary.in_progress > 0 and done_cells < bar_cells;
    var i: usize = 0;
    while (i < bar_cells) : (i += 1) {
        if (i < done_cells) {
            try out.appendSlice(alloc, pal.done);
            try out.appendSlice(alloc, bar_filled_glyph);
        } else if (i == done_cells and has_active_cell) {
            try out.appendSlice(alloc, pal.active);
            try out.appendSlice(alloc, bar_filled_glyph);
        } else {
            try out.appendSlice(alloc, pal.bar_empty);
            try out.appendSlice(alloc, bar_empty_glyph);
        }
    }
    try out.appendSlice(alloc, pal.reset);
}

pub fn composeHeaderRow(
    alloc: Allocator,
    summary: todo_mod.Summary,
    pal: Palette,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width < 3) return row;

    const inner: usize = width - 2;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);

    var count_buf: [32]u8 = undefined;
    const count_str = std.fmt.bufPrint(&count_buf, "{d}/{d}", .{ summary.done, summary.total }) catch "";

    // Construcción adaptable al ancho disponible:
    // "Tasks ━━━─── 2/4 · <active> (+1)"
    try content.appendSlice(alloc, pal.title);
    try content.appendSlice(alloc, title);
    try content.appendSlice(alloc, pal.reset);

    var used: usize = display_width.visibleWidth(title);
    if (inner >= used + 1 + bar_cells + 1 + count_str.len and inner >= 24) {
        try content.append(alloc, ' ');
        try appendProgressBar(alloc, &content, summary, pal);
        used += 1 + bar_cells;
    }

    if (inner >= used + 1 + count_str.len) {
        try content.append(alloc, ' ');
        try content.appendSlice(alloc, if (summary.done == summary.total) pal.done else pal.count);
        try content.appendSlice(alloc, count_str);
        try content.appendSlice(alloc, pal.reset);
        used += 1 + count_str.len;
    }

    if (summary.active_content) |active| {
        var extra_buf: [20]u8 = undefined;
        const extra_str = if (summary.active_extra > 0)
            std.fmt.bufPrint(&extra_buf, " (+{d})", .{summary.active_extra}) catch ""
        else
            "";
        const extra_w = display_width.visibleWidth(extra_str);
        const sep_w = display_width.visibleWidth(separator);
        if (inner > used + sep_w + extra_w + 3) {
            const active_budget = inner - used - sep_w - extra_w;
            try content.appendSlice(alloc, pal.muted);
            try content.appendSlice(alloc, separator);
            try content.appendSlice(alloc, pal.pending_text);
            try row_text.appendTerminalSafeSingleLine(alloc, &content, active, active_budget);
            if (extra_str.len > 0) {
                try content.appendSlice(alloc, pal.active);
                try content.appendSlice(alloc, extra_str);
            }
            try content.appendSlice(alloc, pal.reset);
        }
    } else if (summary.done == summary.total and inner >= used + display_width.visibleWidth(" · completed")) {
        try content.appendSlice(alloc, pal.done);
        try content.appendSlice(alloc, " · completed");
        try content.appendSlice(alloc, pal.reset);
    }

    try row.appendSlice(alloc, pal.frame);
    try row.appendSlice(alloc, top_corner);
    try row.appendSlice(alloc, pal.reset);
    try row_text.appendClipped(alloc, &row, content.items, @intCast(inner));
    if (pal.reset.len > 0) try row.appendSlice(alloc, pal.reset);
    return row;
}

fn composeItemRow(
    alloc: Allocator,
    item: todo_mod.Item,
    is_bottom: bool,
    pal: Palette,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width < 3) return row;

    const border = if (is_bottom) bottom_corner else rail;
    try row.appendSlice(alloc, pal.frame);
    try row.appendSlice(alloc, border);
    try row.appendSlice(alloc, pal.reset);

    const inner: usize = width - 2;
    if (inner < 2) return row;

    const glyph_style = switch (item.status) {
        .completed => pal.done,
        .in_progress => pal.active,
        .pending => pal.pending_glyph,
    };
    const text_style = switch (item.status) {
        .completed => pal.done_text,
        .in_progress => pal.active_text,
        .pending => pal.pending_text,
    };

    try row.appendSlice(alloc, glyph_style);
    try row.appendSlice(alloc, item.status.glyph());
    try row.appendSlice(alloc, pal.reset);
    if (inner >= 3) {
        try row.append(alloc, ' ');
        try row.appendSlice(alloc, text_style);
        try row_text.appendTerminalSafeSingleLine(alloc, &row, item.content, inner - 2);
        try row.appendSlice(alloc, pal.reset);
    }
    return row;
}

fn composeMoreRow(
    alloc: Allocator,
    above: usize,
    below: usize,
    pal: Palette,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    if (width < 3) return row;

    try row.appendSlice(alloc, pal.frame);
    try row.appendSlice(alloc, bottom_corner);
    try row.appendSlice(alloc, pal.reset);

    const inner: usize = width - 2;
    var buf: [64]u8 = undefined;
    const label = if (above > 0 and below > 0)
        std.fmt.bufPrint(&buf, "… +{d} above · +{d} more", .{ above, below }) catch "…"
    else if (above > 0)
        std.fmt.bufPrint(&buf, "… +{d} completed above", .{above}) catch "…"
    else
        std.fmt.bufPrint(&buf, "… +{d} more", .{below}) catch "…";

    try row.appendSlice(alloc, pal.muted);
    try row_text.appendSingleLineEllipsized(alloc, &row, label, inner);
    try row.appendSlice(alloc, pal.reset);
    return row;
}

pub fn composeRows(
    alloc: Allocator,
    view: View,
    width: u16,
    budget: u16,
) !input_presentation.ComposedInputRows {
    var composed: input_presentation.ComposedInputRows = .{};
    errdefer composed.deinit(alloc);
    if (view.items.len == 0 or budget == 0 or width == 0) return composed;

    const pal = palette(view);
    const summary = todo_mod.summarize(view.items);

    if (budget == 1) {
        try appendOwnedRow(alloc, &composed, try composeHeaderRow(alloc, summary, pal, width));
        return composed;
    }

    try appendOwnedRow(alloc, &composed, try composeHeaderRow(alloc, summary, pal, width));

    const item_budget: u16 = @min(budget - 1, max_item_rows);
    const win = computeWindow(view.items, item_budget);
    for (view.items[win.start..win.end], win.start..) |item, idx| {
        const is_last_row = !win.has_more_footer and (idx + 1 == win.end);
        try appendOwnedRow(alloc, &composed, try composeItemRow(alloc, item, is_last_row, pal, width));
    }
    if (win.has_more_footer) {
        const above = win.start;
        const below = view.items.len - win.end;
        try appendOwnedRow(alloc, &composed, try composeMoreRow(alloc, above, below, pal, width));
    }
    return composed;
}

fn appendOwnedRow(alloc: Allocator, composed: *input_presentation.ComposedInputRows, row: std.ArrayList(u8)) !void {
    var owned = row;
    composed.rows.append(alloc, owned) catch |err| {
        owned.deinit(alloc);
        return err;
    };
}
