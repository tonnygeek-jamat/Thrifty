//! Vista previa del razonamiento bajo «• Thinking»: la COLA del texto (lo que
//! el modelo está pensando ahora), en pocas filas y limpia para la terminal.
//!
//! - Sin markdown de énfasis (`**`, backticks, `#` de título, `>` de cita).
//! - Sin controles: ESC, BEL y compañía se vuelven espacio (el texto del
//!   modelo nunca mueve el cursor ni cambia colores); UTF-8 inválido se tira.
//! - Sin líneas en blanco y con los espacios colapsados.
//! - Corte por palabra al ancho visible; una palabra más larga que la fila se
//!   parte entre caracteres, nunca a mitad de uno.
//! - Si quedó texto oculto arriba, la primera fila empieza con «…».
const std = @import("std");
const display_width = @import("../shared/display_width.zig");

/// Filas de vista previa según la terminal: 4 con sitio, 2 en una chica,
/// ninguna en una diminuta o angosta (como «esc to interrupt», < 45 cols).
pub fn maxRows(rows: u16, cols: u16) usize {
    if (cols < 45) return 0;
    if (rows >= 20) return 4;
    if (rows >= 12) return 2;
    return 0;
}

/// Las últimas `max_rows` filas de `text` envuelto a `width` columnas.
/// `truncated`: el texto ya llega recortado por delante (cola del tap).
pub fn tailRows(alloc: std.mem.Allocator, text: []const u8, truncated: bool, width: usize, max_rows: usize) ![]const []const u8 {
    if (max_rows == 0 or width < 2) return &.{};
    var rows: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const clean = try cleanLine(alloc, raw);
        if (clean.len == 0) continue;
        try wrapInto(alloc, &rows, clean, width);
    }
    if (rows.items.len == 0) return &.{};
    const start = rows.items.len -| max_rows;
    const out = rows.items[start..];
    if (start > 0 or truncated) out[0] = try withEllipsis(alloc, out[0], width);
    return out;
}

fn withEllipsis(alloc: std.mem.Allocator, row: []const u8, width: usize) ![]const u8 {
    const prefix = display_width.prefixByWidth(row, width -| 1);
    return std.mem.concat(alloc, u8, &.{ "…", std.mem.trimEnd(u8, prefix, " ") });
}

/// Una línea del razonamiento, lista para pintarse en una sola fila lógica.
fn cleanLine(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b < 0x80) {
            i += 1;
            if (b < 0x20 or b == 0x7f) {
                try out.append(alloc, ' ');
            } else if (b == '`') {
                continue;
            } else if (b == '*' and i < raw.len and raw[i] == '*') {
                i += 1;
            } else {
                try out.append(alloc, b);
            }
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + n > raw.len) break;
        const cp = std.unicode.utf8Decode(raw[i .. i + n]) catch {
            i += 1;
            continue;
        };
        // Controles C1 (U+0080–U+009F): igual que los C0.
        if (cp < 0xA0) {
            try out.append(alloc, ' ');
        } else {
            try out.appendSlice(alloc, raw[i .. i + n]);
        }
        i += n;
    }
    var line = std.mem.trim(u8, out.items, " ");
    // Título o cita de markdown al inicio de la línea.
    if (line.len > 0 and line[0] == '#') {
        const hashes = std.mem.indexOfNone(u8, line, "#") orelse line.len;
        if (hashes == line.len or line[hashes] == ' ') line = line[hashes..];
    } else if (std.mem.startsWith(u8, line, "> ") or std.mem.eql(u8, line, ">")) {
        line = line[1..];
    }
    // Espacios colapsados.
    var collapsed: std.ArrayList(u8) = .empty;
    errdefer collapsed.deinit(alloc);
    var prev_space = true;
    for (std.mem.trim(u8, line, " ")) |c| {
        if (c == ' ') {
            if (prev_space) continue;
            prev_space = true;
        } else prev_space = false;
        try collapsed.append(alloc, c);
    }
    while (collapsed.items.len > 0 and collapsed.items[collapsed.items.len - 1] == ' ') {
        collapsed.items.len -= 1;
    }
    return collapsed.toOwnedSlice(alloc);
}

/// Corte por palabra: cada fila mide como mucho `width` columnas visibles.
fn wrapInto(alloc: std.mem.Allocator, rows: *std.ArrayList([]const u8), line: []const u8, width: usize) !void {
    var row_start: usize = 0;
    var row_width: usize = 0;
    var last_space: ?usize = null;
    var after_space_width: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        const unit = display_width.displayUnitAt(line, i);
        if (unit.byte_len == 0) break;
        const next = i + unit.byte_len;
        const is_space = unit.byte_len == 1 and line[i] == ' ';
        if (is_space) {
            last_space = i;
            after_space_width = 0;
        }
        if (row_width + unit.cell_width > width) {
            if (last_space) |sp| {
                if (sp > row_start) {
                    try rows.append(alloc, line[row_start..sp]);
                    row_start = sp + 1;
                    last_space = null;
                    if (sp == i) {
                        i = next;
                        row_width = 0;
                        after_space_width = 0;
                    } else {
                        row_width = after_space_width;
                        after_space_width = 0;
                    }
                    continue;
                }
            }
            if (i > row_start) {
                try rows.append(alloc, line[row_start..i]);
                row_start = i;
                row_width = 0;
                last_space = null;
                after_space_width = 0;
                continue;
            }
        }
        row_width += unit.cell_width;
        if (!is_space and last_space != null) after_space_width += unit.cell_width;
        i = next;
    }
    if (row_start < line.len) try rows.append(alloc, line[row_start..]);
}
