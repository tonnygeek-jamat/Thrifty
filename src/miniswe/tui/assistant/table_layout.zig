//! Tablas de la respuesta del asistente, ajustadas al ancho de la terminal.
//!
//! El renderer de fx (block_render.renderTablePayload) rellena cada columna
//! hasta su celda más larga y deja el resto al envoltorio de la respuesta:
//! una tabla más ancha que la terminal sale con las filas partidas a media
//! celda y la cuadrícula deshecha. Aquí la tabla se dibuja en una caja
//! redondeada que nunca pasa de `max_width`:
//! - las columnas largas se encogen y su texto se envuelve DENTRO de la
//!   celda, por palabras; un `<br>` del markdown (fuera de código, escapes y
//!   URLs) parte la celda: `markBreaks` lo marca en el texto crudo con
//!   `break_mark` antes de que el presentador lo procese;
//! - los estilos en línea se cierran al final de cada renglón y se reabren
//!   en el siguiente (solo los que siguen activos), así nada se desborda a
//!   los bordes y el tamaño queda lineal en el texto;
//! - si ni encogiendo caben todas las columnas, cada fila se muestra como
//!   una ficha (encabezado │ valor), y si ni eso cabe no se escribe nada
//!   para que quien llama use el renderer de fx.
const std = @import("std");
const payload = @import("../agent/presentation/payload.zig");
const block_render = @import("../agent/presentation/block_render.zig");
const display_width = @import("../shared/display_width.zig");
const tu = @import("../agent/presentation/text_util.zig");
const Allocator = std.mem.Allocator;

pub const Style = struct {
    /// SGR de los bordes de la caja.
    border: []const u8 = "\x1b[38;5;240m",
    /// SGR del texto del encabezado (y de las claves de las fichas).
    header: []const u8 = "\x1b[1;38;5;81m",
};

pub const Layout = enum { grid, records };

const reset = "\x1b[0m";
const link_close = "\x1b]8;;\x1b\\";

/// Una columna no se encoge por debajo de esto (o de su ancho natural, si
/// es menor) antes de pasar a fichas.
pub const min_column_width: usize = 6;
/// Ancho mínimo de la columna de valores de una ficha.
const min_record_value_width: usize = 8;
/// Renglones de un encabezado en cada ficha después de la primera (la
/// primera lo muestra entero; en las demás uno más largo termina en «…»).
/// Así un encabezado enorme no se repite entero en cada fila.
const max_record_key_lines: usize = 3;
/// Una cuadrícula apretada (palabras partidas) cede a las fichas solo si
/// estas no ocupan más de este múltiplo de sus renglones: encabezados largos
/// con valores cortos se leen mejor en la cuadrícula que repetidos por fila.
const records_height_tolerance: usize = 2;

/// Marca de un `<br>` del markdown dentro de una fila de tabla. Es un byte de
/// control que el texto del modelo nunca trae (la app escapa todo C0 salvo
/// `\n` y `\t` antes de renderizar) y que el presentador deja pasar tal cual
/// dentro de las celdas.
pub const break_mark: u8 = 0x1f;

/// Copia `line` a `out` cambiando cada `<br>`, `<br/>` o `<br />` por
/// `break_mark`, salvo los que están en un código en línea, escapados
/// (`\<br>`) o dentro del destino de un enlace (`](…)`).
///
/// Como el presentador, la fila se parte primero en celdas por sus `|` sin
/// escapar y cada celda se lee por separado: un backtick suelto de una
/// celda no se empareja con el de la siguiente.
pub fn appendMarkingBreaks(alloc: Allocator, out: *std.ArrayList(u8), line: []const u8) !void {
    if (std.ascii.findIgnoreCase(line, "<br") == null) return out.appendSlice(alloc, line);
    var start: usize = 0;
    for (line, 0..) |c, i| {
        if (c != '|' or tu.isEscapedPunctuationAt(line, i)) continue;
        try appendCellMarkingBreaks(alloc, out, line[start..i]);
        try out.append(alloc, '|');
        start = i + 1;
    }
    try appendCellMarkingBreaks(alloc, out, line[start..]);
}

fn appendCellMarkingBreaks(alloc: Allocator, out: *std.ArrayList(u8), cell: []const u8) !void {
    var i: usize = 0;
    while (i < cell.len) {
        const c = cell[i];
        if (c == '\\' and i + 1 < cell.len) {
            try out.appendSlice(alloc, cell[i .. i + 2]);
            i += 2;
            continue;
        }
        if (c == '`') {
            var run: usize = 0;
            while (i + run < cell.len and cell[i + run] == '`') run += 1;
            const end = closingBackticks(cell, i + run, run) orelse i + run;
            try out.appendSlice(alloc, cell[i..end]);
            i = end;
            continue;
        }
        if (c == ']' and i + 1 < cell.len and cell[i + 1] == '(') {
            if (linkDestinationEnd(cell, i + 2)) |end| {
                try out.appendSlice(alloc, cell[i..end]);
                i = end;
                continue;
            }
        }
        if (c == '<') {
            if (breakTagLen(cell[i..])) |len| {
                try out.append(alloc, break_mark);
                i += len;
                continue;
            }
        }
        try out.append(alloc, c);
        i += 1;
    }
}

/// Fin (justo después del `)`) del destino de enlace que empieza en `start`
/// (tras el `(`), con las reglas del presentador (inline_render
/// parseLinkDestination): `<…>` o una corrida sin espacios con los
/// paréntesis balanceados, y un título opcional. null si no es un enlace.
fn linkDestinationEnd(text: []const u8, start: usize) ?usize {
    var k = skipInlineSpaces(text, start);
    if (k >= text.len) return null;
    if (text[k] == '<') {
        const close = std.mem.indexOfScalarPos(u8, text, k + 1, '>') orelse return null;
        if (std.mem.indexOfScalar(u8, text[k + 1 .. close], '<') != null) return null;
        k = close + 1;
    } else {
        const url_start = k;
        var depth: usize = 0;
        while (k < text.len) : (k += 1) {
            const byte = text[k];
            if (byte == '\\' and k + 1 < text.len) {
                k += 1;
                continue;
            }
            if (byte <= ' ' or byte == 0x7f) break;
            if (byte == '(') {
                depth += 1;
            } else if (byte == ')') {
                if (depth == 0) break;
                depth -= 1;
            }
        }
        if (depth != 0 or k == url_start) return null;
    }
    const after_url = k;
    k = skipInlineSpaces(text, k);
    if (k > after_url and k < text.len and text[k] != ')') {
        k = linkTitleEnd(text, k) orelse return null;
        k = skipInlineSpaces(text, k);
    }
    if (k >= text.len or text[k] != ')') return null;
    return k + 1;
}

fn skipInlineSpaces(text: []const u8, start: usize) usize {
    var k = start;
    while (k < text.len and (text[k] == ' ' or text[k] == '\t')) k += 1;
    return k;
}

/// Fin de un título de enlace `"…"`, `'…'` o `(…)` que empieza en `start`.
fn linkTitleEnd(text: []const u8, start: usize) ?usize {
    const closer: u8 = switch (text[start]) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return null,
    };
    var k = start + 1;
    while (k < text.len) : (k += 1) {
        if (text[k] == '\\' and k + 1 < text.len) {
            k += 1;
            continue;
        }
        if (text[k] == closer) return k + 1;
    }
    return null;
}

/// Fin (exclusivo) de la corrida de exactamente `run` backticks que cierra
/// un código en línea abierto antes de `from`.
fn closingBackticks(line: []const u8, from: usize, run: usize) ?usize {
    var i = from;
    while (i < line.len) {
        if (line[i] != '`') {
            i += 1;
            continue;
        }
        var n: usize = 0;
        while (i + n < line.len and line[i + n] == '`') n += 1;
        if (n == run) return i + n;
        i += n;
    }
    return null;
}

/// Tabla markdown (`| a | b |\n|---|---|\n…`) como payload, con el mismo
/// parser que el presentador de fx y los `<br>` ya marcados.
pub fn parseMarkdown(alloc: Allocator, markdown: []const u8) !payload.TablePayload {
    var marked: std.ArrayList(u8) = .empty;
    defer marked.deinit(alloc);
    var it = std.mem.splitScalar(u8, markdown, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try marked.append(alloc, '\n');
        first = false;
        try appendMarkingBreaks(alloc, &marked, line);
    }
    var link_id: u32 = 0;
    return block_render.parseTablePayload(alloc, marked.items, &link_id);
}

/// Dibuja `table` en `out` sin pasar de `max_width` columnas visibles por
/// renglón (cada renglón termina en '\n'). Devuelve el layout usado, o null
/// si la tabla no cabe ni en fichas (entonces no escribe nada).
pub fn render(
    alloc: Allocator,
    table: payload.TablePayload,
    max_width: usize,
    style: Style,
    out: *std.ArrayList(u8),
) !?Layout {
    if (table.rows.len == 0 or table.column_count == 0) return null;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cells = try splitCells(arena, table);
    const natural = try arena.alloc(usize, table.column_count);
    const longest_word = try arena.alloc(usize, table.column_count);
    for (natural, longest_word, 0..) |*w, *word, col| {
        w.* = 1;
        word.* = 1;
        for (cells) |row| for (row[col]) |line| {
            w.* = @max(w.*, display_width.visibleWidthIgnoringAnsi(line));
            word.* = @max(word.*, longestWordWidth(line));
        };
    }

    if (try fitColumns(arena, cells, natural, longest_word, max_width)) |fit| {
        // Una cuadrícula que solo cabe partiendo las palabras a
        // `min_column_width` (encabezados incluidos) se lee peor que en
        // fichas: si las fichas caben y no son mucho más altas, van ellas.
        if (fit.cramped) {
            var records: std.ArrayList(u8) = .empty;
            defer records.deinit(alloc);
            if (try renderRecords(alloc, arena, &records, cells, max_width, style)) {
                var grid: std.ArrayList(u8) = .empty;
                defer grid.deinit(alloc);
                try renderGrid(alloc, arena, &grid, cells, fit.widths, table.alignments, style);
                const records_rows = std.mem.count(u8, records.items, "\n");
                const grid_rows = std.mem.count(u8, grid.items, "\n");
                const chosen: Layout = if (records_rows <= grid_rows * records_height_tolerance) .records else .grid;
                try out.appendSlice(alloc, if (chosen == .records) records.items else grid.items);
                return chosen;
            }
        }
        try renderGrid(alloc, arena, out, cells, fit.widths, table.alignments, style);
        return .grid;
    }
    if (try renderRecords(alloc, arena, out, cells, max_width, style)) return .records;
    return null;
}

/// Celdas por fila y columna, cada una partida en sus renglones `<br>`.
/// Las filas cortas se completan con celdas vacías.
fn splitCells(arena: Allocator, table: payload.TablePayload) ![][][]const []const u8 {
    const rows = try arena.alloc([][]const []const u8, table.rows.len);
    for (table.rows, rows) |row, *dst| {
        dst.* = try arena.alloc([]const []const u8, table.column_count);
        for (dst.*, 0..) |*cell, col| {
            cell.* = if (col < row.cells.len) try splitBreaks(arena, row.cells[col]) else &.{""};
        }
    }
    return rows;
}

/// Una celda partida en sus `break_mark`. Un tab de la celda pasa a espacio:
/// fuera del envoltorio el terminal lo llevaría a su parada y correría la
/// caja.
fn splitBreaks(arena: Allocator, raw_cell: []const u8) ![]const []const u8 {
    const cell = if (std.mem.indexOfScalar(u8, raw_cell, '\t') != null)
        try std.mem.replaceOwned(u8, arena, raw_cell, "\t", " ")
    else
        raw_cell;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, cell, break_mark);
    while (it.next()) |part| try parts.append(arena, std.mem.trim(u8, part, " "));
    return parts.items;
}

/// Largo de `<br>`, `<br/>` o `<br />` (sin importar mayúsculas) al inicio
/// de `text`.
fn breakTagLen(text: []const u8) ?usize {
    if (text.len < 4 or !std.ascii.eqlIgnoreCase(text[0..3], "<br")) return null;
    var i: usize = 3;
    while (i < text.len and text[i] == ' ') i += 1;
    if (i < text.len and text[i] == '/') i += 1;
    if (i < text.len and text[i] == '>') return i + 1;
    return null;
}

/// Ancho visible de la palabra más larga de `text` (lo mínimo para no
/// partirla).
fn longestWordWidth(text: []const u8) usize {
    var longest: usize = 0;
    var current: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(text, i);
            continue;
        }
        if (text[i] == ' ' or text[i] == '\t') {
            current = 0;
            i += 1;
            continue;
        }
        const unit = display_width.displayUnitAt(text, i);
        current += unit.cell_width;
        longest = @max(longest, current);
        i += unit.byte_len;
    }
    return longest;
}

/// Anchos de columna que caben en `max_width` con los bordes (`│ a │ b │`:
/// 3 por columna + 1), o null si ni encogiendo caben.
///
/// Cada columna recibe un piso y lo que sobra del ancho se reparte entre las
/// que no llegan a su ancho natural. El piso es, en orden:
/// 1. su palabra más larga (ninguna palabra se parte);
/// 2. si eso no cabe, la palabra más larga hasta un cuarto del ancho (una
///    ruta o un identificador enorme se parte, sin dejar sin lugar al resto);
/// 3. si tampoco, `min_column_width`.
/// El sobrante se reparte de tres maneras —en proporción a lo que a cada
/// columna le falta (como las tablas HTML), parejo (max-min) y completando
/// primero a las que les falta poco— y gana la que deja la tabla más baja.
const Fit = struct {
    widths: []usize,
    /// Solo cupo partiendo palabras hasta `min_column_width`.
    cramped: bool,
};

fn fitColumns(
    arena: Allocator,
    cells: []const []const []const []const u8,
    natural: []const usize,
    longest_word: []const usize,
    max_width: usize,
) !?Fit {
    const overhead = 3 * natural.len + 1;
    if (max_width <= overhead) return null;
    const budget = max_width - overhead;
    var total: usize = 0;
    for (natural) |w| total += w;
    if (total <= budget) return .{ .widths = try arena.dupe(usize, natural), .cramped = false };

    const floors = try arena.alloc(usize, natural.len);
    var cramped = false;
    var floor_total = setFloors(floors, natural, longest_word, std.math.maxInt(usize));
    if (floor_total > budget) floor_total = setFloors(floors, natural, longest_word, @max(min_column_width, budget / 4));
    if (floor_total > budget) {
        floor_total = setFloors(floors, natural, longest_word, 0);
        cramped = true;
    }
    if (floor_total > budget) return null;
    const spare = budget - floor_total;

    const candidates = [_][]usize{
        try shareProportional(arena, floors, natural, spare),
        try shareEvenly(arena, floors, natural, spare),
        try shareSmallestFirst(arena, floors, natural, spare),
    };
    var best = candidates[0];
    var best_cost = try layoutCost(arena, cells, best);
    for (candidates[1..]) |candidate| {
        const cost = try layoutCost(arena, cells, candidate);
        if (cost.height < best_cost.height or
            (cost.height == best_cost.height and cost.wrapped_cells < best_cost.wrapped_cells))
        {
            best = candidate;
            best_cost = cost;
        }
    }
    return .{ .widths = best, .cramped = cramped };
}

/// `spare` repartido en proporción a lo que a cada columna le falta para su
/// ancho natural (redondeo hacia abajo; el resto, de a uno, a las que más
/// les falta).
fn shareProportional(arena: Allocator, floors: []const usize, natural: []const usize, spare: usize) ![]usize {
    const widths = try arena.dupe(usize, floors);
    var demand: usize = 0;
    for (floors, natural) |f, n| demand += n - f;
    var given: usize = 0;
    for (widths, natural, floors) |*w, n, f| {
        const share = (n - f) * spare / @max(demand, 1);
        w.* += share;
        given += share;
    }
    giveOneByOne(widths, natural, spare - given);
    return widths;
}

/// `spare` repartido parejo (max-min): cada vuelta, una parte igual a cada
/// columna que todavía no llega a su ancho natural.
fn shareEvenly(arena: Allocator, floors: []const usize, natural: []const usize, spare: usize) ![]usize {
    const widths = try arena.dupe(usize, floors);
    var left = spare;
    while (left > 0) {
        var wanting: usize = 0;
        for (widths, natural) |w, n| {
            if (w < n) wanting += 1;
        }
        if (wanting == 0) break;
        const fair = @max(left / wanting, 1);
        for (widths, natural) |*w, n| {
            if (left == 0) break;
            if (w.* >= n) continue;
            const give = @min(@min(fair, n - w.*), left);
            w.* += give;
            left -= give;
        }
    }
    return widths;
}

/// Primero completa, de menor a mayor, a las columnas a las que les falta
/// poco (mientras alcance); el resto va en proporción.
fn shareSmallestFirst(arena: Allocator, floors: []const usize, natural: []const usize, spare: usize) ![]usize {
    const widths = try arena.dupe(usize, floors);
    var left = spare;
    while (true) {
        var smallest: ?usize = null;
        for (widths, natural, 0..) |w, n, i| {
            if (w < n and (smallest == null or n - w < natural[smallest.?] - widths[smallest.?])) smallest = i;
        }
        const i = smallest orelse break;
        const missing = natural[i] - widths[i];
        if (missing > left) break;
        widths[i] = natural[i];
        left -= missing;
    }
    return shareProportional(arena, widths, natural, left);
}

/// Reparte `count` columnas extra de a una, a la que más le falta.
fn giveOneByOne(widths: []usize, natural: []const usize, count: usize) void {
    var left = count;
    while (left > 0) {
        var neediest: ?usize = null;
        for (widths, natural, 0..) |w, n, i| {
            if (w < n and (neediest == null or n - w > natural[neediest.?] - widths[neediest.?])) neediest = i;
        }
        const i = neediest orelse return;
        widths[i] += 1;
        left -= 1;
    }
}

const LayoutCost = struct { height: usize, wrapped_cells: usize };

/// Lo que cuesta la cuadrícula con estos anchos: los renglones que ocupa
/// (la celda más alta de cada fila, más los separadores entre filas que se
/// ponen cuando alguna fila envuelve) y, para desempatar, cuántas celdas
/// quedan partidas en más de un renglón.
fn layoutCost(arena: Allocator, cells: []const []const []const []const u8, widths: []const usize) !LayoutCost {
    var cost: LayoutCost = .{ .height = 0, .wrapped_cells = 0 };
    var body_wraps = false;
    for (cells, 0..) |row, r| {
        var height: usize = 1;
        for (row, widths) |parts, w| {
            const lines = (try cellLines(arena, parts, w)).len;
            if (lines > parts.len) cost.wrapped_cells += 1;
            height = @max(height, lines);
        }
        if (r > 0 and height > 1) body_wraps = true;
        cost.height += height;
    }
    if (body_wraps and cells.len > 2) cost.height += cells.len - 2;
    return cost;
}

/// Pisos de columna con la palabra más larga recortada a `cap` (nunca por
/// debajo de `min_column_width` ni por encima del ancho natural). Devuelve
/// su suma.
fn setFloors(floors: []usize, natural: []const usize, longest_word: []const usize, cap: usize) usize {
    var total: usize = 0;
    for (floors, natural, longest_word) |*f, n, word| {
        f.* = @min(n, @max(min_column_width, @min(word, cap)));
        total += f.*;
    }
    return total;
}

/// Estilos activos en un punto de un texto con SGR: los atributos y los
/// colores vigentes y el enlace OSC 8 abierto. Un renglón envuelto reabre
/// solo esto (tamaño acotado), no la historia de aperturas y cierres.
const StyleState = struct {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    inverse: bool = false,
    strike: bool = false,
    fg: Color = .{},
    bg: Color = .{},
    link: ?[]const u8 = null,

    /// Parámetros SGR de un color (`38;5;81`, `91`, `38;2;r;g;b`).
    const Color = struct {
        buf: [24]u8 = undefined,
        len: usize = 0,

        fn set(self: *Color, params: []const u8) void {
            const n = @min(params.len, self.buf.len);
            @memcpy(self.buf[0..n], params[0..n]);
            self.len = n;
        }

        fn get(self: *const Color) ?[]const u8 {
            return if (self.len == 0) null else self.buf[0..self.len];
        }
    };

    fn clear(self: *StyleState) void {
        const link = self.link;
        self.* = .{};
        self.link = link;
    }

    fn absorb(self: *StyleState, text: []const u8) void {
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] != 0x1b) {
                i += 1;
                continue;
            }
            const end = display_width.ansiSequenceEnd(text, i);
            const seq = text[i..end];
            i = end;
            if (seq.len >= 3 and seq[1] == '[' and seq[seq.len - 1] == 'm') {
                self.applySgr(seq[2 .. seq.len - 1]);
            } else if (std.mem.startsWith(u8, seq, "\x1b]8;")) {
                self.link = if (oscLinkTarget(seq).len == 0) null else seq;
            }
        }
    }

    fn applySgr(self: *StyleState, params: []const u8) void {
        if (params.len == 0) return self.clear();
        var codes: [16][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, params, ';');
        while (it.next()) |code| {
            if (n == codes.len) break;
            codes[n] = code;
            n += 1;
        }
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const tok = codes[k];
            if (std.mem.indexOfScalar(u8, tok, ':') != null) {
                if (std.mem.startsWith(u8, tok, "38:")) self.fg.set(tok) else if (std.mem.startsWith(u8, tok, "48:")) self.bg.set(tok) else if (std.mem.startsWith(u8, tok, "4:")) self.underline = !std.mem.eql(u8, tok, "4:0");
                continue;
            }
            const code = std.fmt.parseInt(u16, tok, 10) catch 0;
            switch (code) {
                0 => self.clear(),
                1 => self.bold = true,
                2 => self.dim = true,
                3 => self.italic = true,
                4 => self.underline = true,
                7 => self.inverse = true,
                9 => self.strike = true,
                22 => {
                    self.bold = false;
                    self.dim = false;
                },
                23 => self.italic = false,
                24 => self.underline = false,
                27 => self.inverse = false,
                29 => self.strike = false,
                30...37, 90...97 => self.fg.set(tok),
                39 => self.fg.len = 0,
                40...47, 100...107 => self.bg.set(tok),
                49 => self.bg.len = 0,
                38, 48 => {
                    // 38;5;N o 38;2;r;g;b: el color ocupa varios parámetros.
                    const extra: usize = if (k + 1 < n and std.mem.eql(u8, codes[k + 1], "5"))
                        2
                    else if (k + 1 < n and std.mem.eql(u8, codes[k + 1], "2"))
                        4
                    else
                        0;
                    if (extra == 0 or k + extra >= n) return;
                    const from = @intFromPtr(codes[k].ptr) - @intFromPtr(params.ptr);
                    const to = @intFromPtr(codes[k + extra].ptr) - @intFromPtr(params.ptr) + codes[k + extra].len;
                    if (code == 38) self.fg.set(params[from..to]) else self.bg.set(params[from..to]);
                    k += extra;
                },
                else => {},
            }
        }
    }

    /// Reabre en `line` lo que está activo.
    fn writeOpen(self: *const StyleState, arena: Allocator, line: *std.ArrayList(u8)) !void {
        if (self.bold) try line.appendSlice(arena, "\x1b[1m");
        if (self.dim) try line.appendSlice(arena, "\x1b[2m");
        if (self.italic) try line.appendSlice(arena, "\x1b[3m");
        if (self.underline) try line.appendSlice(arena, "\x1b[4m");
        if (self.inverse) try line.appendSlice(arena, "\x1b[7m");
        if (self.strike) try line.appendSlice(arena, "\x1b[9m");
        inline for (.{ self.fg, self.bg }) |color| {
            if (color.get()) |p| {
                try line.appendSlice(arena, "\x1b[");
                try line.appendSlice(arena, p);
                try line.append(arena, 'm');
            }
        }
        if (self.link) |open| try line.appendSlice(arena, open);
    }
};

/// URI de una secuencia OSC 8 (`ESC ] 8 ; params ; URI ST`).
fn oscLinkTarget(seq: []const u8) []const u8 {
    const body_start = 4;
    const sep = std.mem.indexOfScalarPos(u8, seq, body_start, ';') orelse return "";
    var end = seq.len;
    if (end > 0 and seq[end - 1] == 0x07) end -= 1 else if (end >= 2 and seq[end - 2] == 0x1b) end -= 2;
    if (sep + 1 > end) return "";
    return seq[sep + 1 .. end];
}

/// Renglones de `text` envueltos a `width` columnas, por palabras (una
/// palabra más larga que la columna se corta). Cada renglón reabre los
/// estilos que venían activos y cierra los suyos al final; `state` sigue de
/// una llamada a la siguiente (las partes de una celda separadas por `<br>`).
fn wrapStyled(arena: Allocator, text: []const u8, width: usize, state: *StyleState) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var rest = text;
    while (true) {
        const piece = cutPiece(rest, width);
        try out.append(arena, try styledLine(arena, state, std.mem.trimEnd(u8, piece, " \t"), piece));
        rest = rest[piece.len..];
        while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) rest = rest[1..];
        if (!hasContent(rest)) {
            // Los cierres que quedan después del último texto también cuentan.
            state.absorb(rest);
            break;
        }
    }
    return out.items;
}

/// Un renglón: lo que venía activo, `shown` y los cierres; `piece` (lo que
/// se consumió del texto, quizá con espacios finales) actualiza `state`.
fn styledLine(arena: Allocator, state: *StyleState, shown: []const u8, piece: []const u8) ![]const u8 {
    var line: std.ArrayList(u8) = .empty;
    try state.writeOpen(arena, &line);
    try line.appendSlice(arena, shown);
    state.absorb(piece);
    if (state.link != null) try line.appendSlice(arena, link_close);
    if (std.mem.indexOfScalar(u8, line.items, 0x1b) != null) try line.appendSlice(arena, reset);
    return line.items;
}

/// Renglones de `text` cortados a `width` columnas sin recortar espacios
/// (código: la sangría cuenta). El corte cae en el último espacio si está
/// en el último 30 % del renglón; si no, justo en el ancho. Igual que
/// `wrapStyled`, cada renglón reabre los estilos activos y cierra los suyos.
pub fn hardWrapStyled(arena: Allocator, text: []const u8, width: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var state: StyleState = .{};
    var rest = text;
    while (true) {
        var piece = display_width.prefixByWidthIgnoringAnsi(rest, @max(width, 1));
        if (!hasContent(piece)) piece = firstUnit(rest);
        if (piece.len < rest.len and hasContent(rest[piece.len..])) {
            if (std.mem.lastIndexOfScalar(u8, piece, ' ')) |space| {
                if (space > 0 and display_width.visibleWidthIgnoringAnsi(piece[0 .. space + 1]) * 10 >= width * 7 and
                    !insideEscape(piece, space)) piece = piece[0 .. space + 1];
            }
        }
        // Los escapes que siguen pegados al corte van con este renglón.
        var end = piece.len;
        while (end < rest.len and rest[end] == 0x1b) end = display_width.ansiSequenceEnd(rest, end);
        piece = rest[0..end];
        try out.append(arena, try styledLine(arena, &state, piece, piece));
        rest = rest[piece.len..];
        if (!hasContent(rest)) break;
    }
    return out.items;
}

/// Como `hardWrapStyled`, para una línea de COMANDO: el corte cae en el
/// último espacio que cabe, esté donde esté (un argumento o una URL no se
/// parten si podían pasar enteros al renglón siguiente). El espacio se queda
/// al final del renglón que termina: no se pierde ni se agrega ningún
/// carácter. Sin espacios donde cortar, justo después del último separador
/// (`/ _ - . :`) de la segunda mitad; y si tampoco, en el ancho.
pub fn commandWrapStyled(arena: Allocator, text: []const u8, width: usize) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var state: StyleState = .{};
    var rest = text;
    while (true) {
        var piece = display_width.prefixByWidthIgnoringAnsi(rest, @max(width, 1));
        if (!hasContent(piece)) piece = firstUnit(rest);
        if (piece.len < rest.len and hasContent(rest[piece.len..])) {
            if (lastBreakableSpace(piece)) |space| {
                piece = piece[0 .. space + 1];
            } else if (lastSeparatorEnd(piece)) |end| {
                if (display_width.visibleWidthIgnoringAnsi(piece[0..end]) * 2 >= width) piece = piece[0..end];
            }
        }
        // Los escapes que siguen pegados al corte van con este renglón.
        var end = piece.len;
        while (end < rest.len and rest[end] == 0x1b) end = display_width.ansiSequenceEnd(rest, end);
        piece = rest[0..end];
        try out.append(arena, try styledLine(arena, &state, piece, piece));
        rest = rest[piece.len..];
        if (!hasContent(rest)) break;
    }
    return out.items;
}

/// Posición del último espacio de `text` que tiene una palabra delante (la
/// sangría del principio no es lugar de corte) y no cae dentro de un escape.
fn lastBreakableSpace(text: []const u8) ?usize {
    var found: ?usize = null;
    var seen_word = false;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = @max(display_width.ansiSequenceEnd(text, i), i + 1);
            continue;
        }
        if (text[i] == ' ') {
            if (seen_word) found = i;
        } else {
            seen_word = true;
        }
        i += 1;
    }
    return found;
}

/// Si a `text` le queda algo que no sea una secuencia de escape (se mira
/// solo hasta el primer byte de texto).
fn hasContent(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != 0x1b) return true;
        i = display_width.ansiSequenceEnd(text, i);
    }
    return false;
}

/// Si `text` tiene algo visible además de espacios.
fn hasWord(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(text, i);
            continue;
        }
        if (text[i] != ' ' and text[i] != '\t') return true;
        i += 1;
    }
    return false;
}

/// Si `text` cabe en `width` columnas (deja de medir al pasarse).
fn fitsIn(text: []const u8, width: usize) bool {
    var used: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(text, i);
            continue;
        }
        const unit = display_width.displayUnitAt(text, i);
        used += unit.cell_width;
        if (used > width) return false;
        i += unit.byte_len;
    }
    return true;
}

/// Los escapes del principio y la primera unidad visible (para avanzar
/// siempre, aunque esa unidad no quepa).
fn firstUnit(text: []const u8) []const u8 {
    var i: usize = 0;
    while (i < text.len and text[i] == 0x1b) i = display_width.ansiSequenceEnd(text, i);
    if (i >= text.len) return text;
    return text[0 .. i + display_width.displayUnitAt(text, i).byte_len];
}

/// Lo que va en el próximo renglón de `width` columnas: todo si cabe; si
/// no, hasta el último espacio que cabe con texto antes; si ni la primera
/// palabra cabe, su prefijo (de preferencia tras un separador).
fn cutPiece(text: []const u8, width: usize) []const u8 {
    if (fitsIn(text, width)) return text;
    const cut = display_width.wrapCutIgnoringAnsi(text, width);
    if (hasWord(cut) and cut.len < text.len and (text[cut.len] == ' ' or text[cut.len] == '\t')) return cut;
    // La primera palabra no cabe: se parte, de preferencia justo después de
    // un separador (`/`, `_`, `-`, `.`, `:`) para que una ruta o un
    // identificador se lean por pedazos.
    const hard = display_width.prefixByWidthIgnoringAnsi(text, width);
    if (hasWord(hard)) {
        if (lastSeparatorEnd(hard)) |end| {
            if (display_width.visibleWidthIgnoringAnsi(hard[0..end]) * 2 >= width) return hard[0..end];
        }
        return hard;
    }
    return firstUnit(text);
}

/// Si el byte `at` de `text` cae dentro de una secuencia de escape (un
/// espacio dentro de la URL de un OSC 8, por ejemplo).
fn insideEscape(text: []const u8, at: usize) bool {
    var i: usize = 0;
    while (i < text.len and i <= at) {
        if (text[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(text, i);
            if (at < end) return true;
            i = end;
            continue;
        }
        i += 1;
    }
    return false;
}

/// Posición justo después del último `/ _ - . :` de `text` (sin contar los
/// que están dentro de escapes).
fn lastSeparatorEnd(text: []const u8) ?usize {
    var found: ?usize = null;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(text, i);
            continue;
        }
        switch (text[i]) {
            '/', '_', '-', '.', ':' => found = i + 1,
            else => {},
        }
        i += 1;
    }
    return found;
}

/// Renglones físicos de una celda (sus `<br>` envueltos a `width`). Un
/// estilo abierto antes de un `<br>` sigue en la parte siguiente.
fn cellLines(arena: Allocator, parts: []const []const u8, width: usize) ![]const []const u8 {
    var state: StyleState = .{};
    if (parts.len == 1) return wrapStyled(arena, parts[0], width, &state);
    var all: std.ArrayList([]const u8) = .empty;
    for (parts) |part| try all.appendSlice(arena, try wrapStyled(arena, part, width, &state));
    return all.items;
}

fn renderGrid(
    alloc: Allocator,
    arena: Allocator,
    out: *std.ArrayList(u8),
    cells: []const []const []const []const u8,
    widths: []const usize,
    alignments: []const payload.TableColumnAlign,
    style: Style,
) !void {
    const wrapped = try arena.alloc([]const []const []const u8, cells.len);
    var body_wraps = false;
    for (cells, wrapped, 0..) |row, *dst, r| {
        const physical = try arena.alloc([]const []const u8, widths.len);
        for (physical, row, widths) |*cell, parts, w| {
            cell.* = try cellLines(arena, parts, w);
            if (r > 0 and cell.*.len > 1) body_wraps = true;
        }
        dst.* = physical;
    }
    try writeRule(alloc, out, widths, style, "╭", "┬", "╮");
    for (wrapped, 0..) |row, r| {
        if (r == 1) try writeRule(alloc, out, widths, style, "├", "┼", "┤");
        if (r > 1 and body_wraps) try writeRule(alloc, out, widths, style, "├", "┼", "┤");
        try writeRow(alloc, out, row, widths, alignments, style, if (r == 0) .all else .none);
    }
    try writeRule(alloc, out, widths, style, "╰", "┴", "╯");
}

const HeaderCells = enum { none, all, first };

fn writeRule(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    widths: []const usize,
    style: Style,
    left: []const u8,
    mid: []const u8,
    right: []const u8,
) !void {
    try out.appendSlice(alloc, style.border);
    try out.appendSlice(alloc, left);
    for (widths, 0..) |w, i| {
        if (i > 0) try out.appendSlice(alloc, mid);
        for (0..w + 2) |_| try out.appendSlice(alloc, "─");
    }
    try out.appendSlice(alloc, right);
    try out.appendSlice(alloc, reset);
    try out.append(alloc, '\n');
}

/// Una fila lógica: tantos renglones como su celda más alta.
fn writeRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    row: []const []const []const u8,
    widths: []const usize,
    alignments: []const payload.TableColumnAlign,
    style: Style,
    header: HeaderCells,
) !void {
    var height: usize = 1;
    for (row) |cell| height = @max(height, cell.len);
    for (0..height) |k| {
        try writeBorder(alloc, out, style);
        for (row, widths, 0..) |cell, w, col| {
            const text: []const u8 = if (k < cell.len) cell[k] else "";
            const pad = w -| display_width.visibleWidthIgnoringAnsi(text);
            const col_align: payload.TableColumnAlign = if (col < alignments.len) alignments[col] else .left;
            const left_pad: usize = switch (col_align) {
                .left => 0,
                .right => pad,
                .center => pad / 2,
            };
            try out.append(alloc, ' ');
            try out.appendNTimes(alloc, ' ', left_pad);
            const styled = header == .all or (header == .first and col == 0);
            if (styled and text.len > 0) {
                try writeReasserting(alloc, out, style.header, text);
                try out.appendSlice(alloc, reset);
            } else {
                try out.appendSlice(alloc, text);
            }
            try out.appendNTimes(alloc, ' ', pad - left_pad + 1);
            try writeBorder(alloc, out, style);
        }
        try out.append(alloc, '\n');
    }
}

fn writeBorder(alloc: Allocator, out: *std.ArrayList(u8), style: Style) !void {
    try out.appendSlice(alloc, style.border);
    try out.appendSlice(alloc, "│");
    try out.appendSlice(alloc, reset);
}

/// `text` con `open` delante, reabierto después de cada cierre que lo
/// apagaría (reset, fin de negrita o de color): una negrita o un código en
/// línea dentro del encabezado no le quitan el estilo al resto.
fn writeReasserting(alloc: Allocator, out: *std.ArrayList(u8), open: []const u8, text: []const u8) !void {
    try out.appendSlice(alloc, open);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != 0x1b) {
            try out.append(alloc, text[i]);
            i += 1;
            continue;
        }
        const end = display_width.ansiSequenceEnd(text, i);
        const seq = text[i..end];
        try out.appendSlice(alloc, seq);
        i = end;
        if (seq.len >= 3 and seq[1] == '[' and seq[seq.len - 1] == 'm') {
            const params = seq[2 .. seq.len - 1];
            if (params.len == 0 or std.mem.eql(u8, params, "0") or
                std.mem.eql(u8, params, "22") or std.mem.eql(u8, params, "39"))
            {
                try out.appendSlice(alloc, open);
            }
        }
    }
}

/// Cada fila del cuerpo como ficha: una columna con los encabezados y otra
/// con los valores. false si ni así cabe. Los encabezados se envuelven una
/// sola vez: enteros en la primera ficha y, en las demás, hasta
/// `max_record_key_lines` renglones (el tamaño crece con las filas, no con
/// filas × encabezado).
fn renderRecords(
    alloc: Allocator,
    arena: Allocator,
    out: *std.ArrayList(u8),
    cells: []const []const []const []const u8,
    max_width: usize,
    style: Style,
) !bool {
    const overhead = 7; // "│ " + " │ " + " │"
    if (max_width <= overhead + min_record_value_width) return false;
    const room = max_width - overhead;
    const header = cells[0];
    var key_natural: usize = 1;
    for (header) |parts| for (parts) |line| {
        key_natural = @max(key_natural, display_width.visibleWidthIgnoringAnsi(line));
    };
    var value_natural: usize = 1;
    for (cells[1..]) |row| for (row) |parts| for (parts) |line| {
        value_natural = @max(value_natural, display_width.visibleWidthIgnoringAnsi(line));
    };
    const key_w = @min(key_natural, @max(min_column_width, room / 3));
    if (room < key_w + min_record_value_width) return false;
    const value_w = @min(room - key_w, value_natural);
    const widths = [_]usize{ key_w, @max(value_w, min_record_value_width) };
    const left = [_]payload.TableColumnAlign{ .left, .left };

    const full_keys = try arena.alloc([]const []const u8, header.len);
    const short_keys = try arena.alloc([]const []const u8, header.len);
    for (header, full_keys, short_keys) |parts, *full, *short| {
        full.* = try cellLines(arena, parts, widths[0]);
        short.* = try capLines(arena, full.*, max_record_key_lines, widths[0]);
    }

    try writeRule(alloc, out, &widths, style, "╭", "┬", "╮");
    const body = if (cells.len > 1) cells[1..] else cells[0..0];
    if (body.len == 0) {
        for (full_keys) |key| {
            const pair = [_][]const []const u8{ key, &.{""} };
            try writeRow(alloc, out, &pair, &widths, &left, style, .first);
        }
    }
    for (body, 0..) |row, r| {
        if (r > 0) try writeRule(alloc, out, &widths, style, "├", "┼", "┤");
        const keys = if (r == 0) full_keys else short_keys;
        for (keys, row) |key, value| {
            const pair = [_][]const []const u8{ key, try cellLines(arena, value, widths[1]) };
            try writeRow(alloc, out, &pair, &widths, &left, style, .first);
        }
    }
    try writeRule(alloc, out, &widths, style, "╰", "┴", "╯");
    return true;
}

/// Los primeros `max` renglones de `rows`; si había más, el último termina
/// en «…» (dentro de `width` y con sus estilos cerrados).
fn capLines(arena: Allocator, rows: []const []const u8, max: usize, width: usize) ![]const []const u8 {
    if (rows.len <= max) return rows;
    const kept = try arena.dupe([]const u8, rows[0..max]);
    const last = kept[max - 1];
    const shown = std.mem.trimEnd(u8, display_width.prefixByWidthIgnoringAnsi(last, width -| 1), " ");
    var state: StyleState = .{};
    state.absorb(shown);
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, shown);
    try line.appendSlice(arena, "…");
    if (state.link != null) try line.appendSlice(arena, link_close);
    if (std.mem.indexOfScalar(u8, line.items, 0x1b) != null) try line.appendSlice(arena, reset);
    kept[max - 1] = line.items;
    return kept;
}
