//! Primitivas de render de filas del footer del cascaron fx.
//! VERBATIM de fx/src/ui/footer/row_text.zig:1-263, tests in-file incluidos,
//! con estas ediciones autorizadas (PLAN_TUI.md §2):
//! - Swap de estilos: `ui_render` deja de importar `../render.zig` (el
//!   render.zig de fx no se porta, PLAN_TUI.md §5) e importa `../theme.zig`,
//!   que exporta los mismos `divider_style`/`reset_style`/`dim_style` con los
//!   bytes de fx_dark. El alias `ui_render` se conserva para que el cuerpo
//!   quede verbatim.
//! - Rutas espejo: `display_width` y `text_utils` pasan de
//!   `../../core/shared/` a `../shared/`.
//! - Se eliminan los imports de `core/images/image_attachments.zig` y
//!   `core/terminal/engine.zig` y con ellos el unico test que los usaba
//!   ("clipped image badge closes OSC 8 before following cells", fx:169-186):
//!   depende del motor VT y de los badges de imagen, que no entran al
//!   cascaron (PLAN_TUI.md §5, §3.3). Los demas tests quedan verbatim.

const std = @import("std");
const display_width = @import("../shared/display_width.zig");
const text_utils = @import("../shared/text_utils.zig");
const ui_render = @import("../theme.zig");

const Allocator = std.mem.Allocator;

pub const max_top_row_len: usize = 512;

pub fn composeDividerRow(alloc: Allocator, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    try row.appendSlice(alloc, ui_render.divider_style);
    var col: u16 = 0;
    while (col < width) : (col += 1) {
        try row.appendSlice(alloc, "\xe2\x94\x80"); // ─ (U+2500)
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

pub fn appendClipped(alloc: Allocator, out: *std.ArrayList(u8), bytes: []const u8, width: u16) !void {
    const width_usize: usize = width;
    if (width_usize == 0) return;

    var visible: usize = 0;
    var i: usize = 0;
    var sgr_open = false;
    var osc8_open = false;
    var clipped = false;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(bytes, i);
            const seq = bytes[i..end];
            try out.appendSlice(alloc, seq);
            if (seq.len >= 3 and seq[1] == '[' and seq[seq.len - 1] == 'm') {
                sgr_open = !display_width.isSgrReset(seq);
            } else if (display_width.osc8Opens(seq)) |opens| {
                osc8_open = opens;
            }
            i = end;
            continue;
        }
        if (bytes[i] == '\n' or bytes[i] == '\r') {
            if (visible + 1 > width_usize) {
                clipped = true;
                break;
            }
            try out.append(alloc, ' ');
            visible += 1;
            i += 1;
            continue;
        }

        const unit = display_width.displayUnitAt(bytes, i);
        if (unit.byte_len == 0) break;
        const cell_width = unit.cell_width;
        if (visible + cell_width > width_usize) {
            clipped = true;
            break;
        }

        try out.appendSlice(alloc, bytes[i .. i + unit.byte_len]);
        visible += cell_width;
        i += unit.byte_len;
    }
    if (clipped) {
        if (osc8_open) try out.appendSlice(alloc, "\x1b]8;;\x1b\\");
        if (sgr_open) try out.appendSlice(alloc, "\x1b[0m");
    }
}

const EllipsisPlacement = enum {
    trailing,
    middle,
    prefix_biased,
};

pub fn appendSingleLineEllipsized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    return appendProjectedSingleLine(alloc, out, text, width, .trailing);
}

pub fn appendSingleLineMiddleEllipsized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    return appendProjectedSingleLine(alloc, out, text, width, .middle);
}

pub fn appendSingleLinePrefixBiasedEllipsized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    return appendProjectedSingleLine(alloc, out, text, width, .prefix_biased);
}

fn appendProjectedSingleLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    width: usize,
    placement: EllipsisPlacement,
) !void {
    if (width == 0) return;

    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(alloc);
    for (text) |byte| {
        try normalized.append(alloc, if (byte == '\n' or byte == '\r') ' ' else byte);
    }

    if (display_width.visibleWidth(normalized.items) <= width) {
        try out.appendSlice(alloc, normalized.items);
        return;
    }
    if (width == 1) {
        try out.appendSlice(alloc, "…");
        return;
    }

    const content_width = width - 1;
    switch (placement) {
        .trailing => {
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, content_width));
            try out.appendSlice(alloc, "…");
        },
        .middle => {
            const prefix_width = (content_width + 1) / 2;
            const suffix_width = content_width - prefix_width;
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, prefix_width));
            try out.appendSlice(alloc, "…");
            try out.appendSlice(alloc, display_width.suffixByWidth(normalized.items, suffix_width));
        },
        .prefix_biased => {
            const prefix_width = content_width - content_width / 4;
            const suffix_width = content_width - prefix_width;
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, prefix_width));
            try out.appendSlice(alloc, "…");
            try out.appendSlice(alloc, display_width.suffixByWidth(normalized.items, suffix_width));
        },
    }
}

pub fn appendAbsoluteColumn(alloc: Allocator, out: *std.ArrayList(u8), col: u16) !void {
    var buf: [16]u8 = undefined;
    const seq = try std.mem.print(&buf, "\x1b[{d}G", .{col});
    try out.appendSlice(alloc, seq);
}

/// Pads `out` with spaces until its visible width reaches `target_col`.
/// No-op when the row is already at or past the column.
/// Appends untrusted text as one line: control bytes escaped, whitespace
/// flattened, and the end ellipsized to `width` columns.
pub fn appendTerminalSafeSingleLine(alloc: Allocator, row: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    var encoded = try text_utils.encodeTerminalSafeInline(alloc, text, 4096);
    defer encoded.deinit(alloc);
    try appendSingleLineEllipsized(alloc, row, encoded.bytes, width);
}

/// A dim label, then its value from `value_col`; both untrusted text.
pub fn composeFactRow(alloc: Allocator, label: []const u8, value: []const u8, width: u16, value_col: usize, value_style: []const u8) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, ui_render.dim_style);
    if (width > 4) try row.appendSlice(alloc, "  ");
    const col = @min(value_col, width);
    try appendTerminalSafeSingleLine(alloc, &row, label, col -| 2);
    try appendSpacesToColumn(alloc, &row, col);
    try row.appendSlice(alloc, ui_render.reset_style);
    try row.appendSlice(alloc, value_style);
    try appendTerminalSafeSingleLine(alloc, &row, value, @as(usize, width) -| col);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// One styled line of untrusted text, indented.
pub fn composeTextRow(alloc: Allocator, text: []const u8, width: u16, style: []const u8, indent: usize) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, style);
    if (indent > 0) try row.appendNTimes(alloc, ' ', @min(indent, width));
    try appendTerminalSafeSingleLine(alloc, &row, text, @as(usize, width) -| indent);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

pub fn appendSpacesToColumn(alloc: Allocator, out: *std.ArrayList(u8), target_col: usize) !void {
    const current = display_width.visibleWidthIgnoringAnsi(out.items);
    if (current >= target_col) return;
    try out.appendNTimes(alloc, ' ', target_col - current);
}

/// Appends a right-aligned `{start+1}–{end}/{total}` scroll range if it fits within `width`.
pub fn appendHeaderRangeIfFits(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    start: usize,
    visible: usize,
    total: usize,
    width: u16,
    tag_style: []const u8,
) !void {
    if (visible == 0 or total <= visible) return;
    const end = @min(total, start + visible);
    var buf: [32]u8 = undefined;
    const range = std.fmt.bufPrint(&buf, "{d}–{d}/{d}", .{ start + 1, end, total }) catch return;
    const range_width = display_width.visibleWidthIgnoringAnsi(range);
    const current_width = display_width.visibleWidthIgnoringAnsi(row.items);
    if (current_width + 2 + range_width > width) return;
    try row.appendNTimes(alloc, ' ', @as(usize, width) - range_width - current_width);
    try row.appendSlice(alloc, tag_style);
    try row.appendSlice(alloc, range);
    try row.appendSlice(alloc, ui_render.reset_style);
}

test "footer tiny widths clip prefixes and suppress content units" {
    const alloc = std.testing.allocator;
    const input = "界\xcc\x81\n[Image #5]";

    var zero: std.ArrayList(u8) = .empty;
    defer zero.deinit(alloc);
    try appendClipped(alloc, &zero, input, 0);
    try std.testing.expectEqual(@as(usize, 0), zero.items.len);

    var two: std.ArrayList(u8) = .empty;
    defer two.deinit(alloc);
    try appendClipped(alloc, &two, input, 2);
    try std.testing.expect(std.unicode.utf8ValidateSlice(two.items));
    try std.testing.expectEqualStrings("界\xcc\x81", two.items);
}

test "footer clipping never splits Unicode display units" {
    const alloc = std.testing.allocator;
    const emoji = "\u{1F469}\u{200D}\u{1F4BB}";

    var narrow: std.ArrayList(u8) = .empty;
    defer narrow.deinit(alloc);
    try appendClipped(alloc, &narrow, emoji, 1);
    try std.testing.expectEqualStrings("", narrow.items);

    var exact: std.ArrayList(u8) = .empty;
    defer exact.deinit(alloc);
    try appendClipped(alloc, &exact, emoji, 2);
    try std.testing.expectEqualStrings(emoji, exact.items);

    const text_presentation = "\u{2600}\u{FE0E}";
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try appendClipped(alloc, &text, text_presentation, 1);
    try std.testing.expectEqualStrings(text_presentation, text.items);
}

test "single line ellipsis projections preserve semantic tails" {
    const alloc = std.testing.allocator;

    var trailing: std.ArrayList(u8) = .empty;
    defer trailing.deinit(alloc);
    try appendSingleLineEllipsized(alloc, &trailing, "abcdef", 4);
    try std.testing.expectEqualStrings("abc…", trailing.items);

    var middle: std.ArrayList(u8) = .empty;
    defer middle.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &middle, "abcdef", 5);
    try std.testing.expectEqualStrings("ab…ef", middle.items);

    var prefix_biased: std.ArrayList(u8) = .empty;
    defer prefix_biased.deinit(alloc);
    try appendSingleLinePrefixBiasedEllipsized(alloc, &prefix_biased, "abcdefghijkl", 7);
    try std.testing.expectEqualStrings("abcde…l", prefix_biased.items);

    var exact: std.ArrayList(u8) = .empty;
    defer exact.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &exact, "a\nb", 3);
    try std.testing.expectEqualStrings("a b", exact.items);

    var one: std.ArrayList(u8) = .empty;
    defer one.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &one, "界a", 1);
    try std.testing.expectEqualStrings("…", one.items);

    var unicode: std.ArrayList(u8) = .empty;
    defer unicode.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &unicode, "界abcdef", 5);
    try std.testing.expectEqualStrings("界…ef", unicode.items);
    try std.testing.expectEqual(@as(usize, 5), display_width.visibleWidth(unicode.items));

    var zero: std.ArrayList(u8) = .empty;
    defer zero.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, &zero, "abcdef", 0);
    try std.testing.expectEqual(@as(usize, 0), zero.items.len);
}
