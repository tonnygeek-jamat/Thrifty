//! Re-flow de la respuesta del asistente al ancho vigente.
const std = @import("std");
const assistant_presentation = @import("../agent/assistant_presentation.zig");
const code_highlight = @import("../agent/presentation/code_highlight.zig");
const languages = @import("../agent/presentation/code_highlight_languages.zig");
const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
const block_spacing = @import("block_spacing.zig");
const shared_theme = @import("../shared/theme.zig");
const display_width = @import("../shared/display_width.zig");
const block_render = @import("../agent/presentation/block_render.zig");
const answer_palette = @import("answer_palette.zig");
const table_layout = @import("table_layout.zig");
const ui_render = @import("../render.zig");

/// Respuesta viva y su posición en el caché inline por contenido (no por un
/// offset absoluto: el caché puede compactar por delante).
///
/// El ancla son las filas de la RESPUESTA tal como quedan en el caché (todo
/// su envoltorio, no solo el principio: un comienzo que la respuesta repite
/// más abajo no confunde el tramo). Antes se anclaba al inicio del caché
/// entero: `start` devolvía 0 y el reflow cambiaba TODO el documento
/// (welcome, turnos previos, pasos) por la respuesta sola, así que el
/// reconcile del resize ya no tenía qué repintar sobre ella.
pub const State = struct {
    raw: ?[]u8 = null,
    /// Las filas de la respuesta como están escritas en el caché.
    rows: ?[]u8 = null,
    span_len: usize = 0,
    cols: u16 = 0,
    detailed: bool = false,

    /// `rows`: las filas de la respuesta que se van a escribir al caché
    /// (`renderAnswerRows` de `raw` a `cols`).
    pub fn begin(
        self: *State,
        alloc: std.mem.Allocator,
        raw: []const u8,
        rows: []const u8,
        cols: u16,
        detailed: bool,
    ) !void {
        self.clear(alloc);
        self.raw = try alloc.dupe(u8, raw);
        try self.anchorOn(alloc, rows);
        self.span_len = 0;
        self.cols = cols;
        self.detailed = detailed;
    }

    /// Vuelve a anclar en `rows` (las filas que la respuesta ocupa ahora en
    /// el caché, p. ej. tras re-envolverla al ancho nuevo).
    pub fn anchorOn(self: *State, alloc: std.mem.Allocator, rows: []const u8) !void {
        const copy = try alloc.dupe(u8, rows);
        if (self.rows) |old| alloc.free(old);
        self.rows = copy;
    }

    pub fn clear(self: *State, alloc: std.mem.Allocator) void {
        if (self.raw) |text| alloc.free(text);
        if (self.rows) |text| alloc.free(text);
        self.raw = null;
        self.rows = null;
        self.span_len = 0;
        self.cols = 0;
    }

    pub fn active(self: *const State) bool {
        return self.raw != null;
    }

    /// Posición actual del inicio (la última aparición de las filas: si la
    /// misma respuesta salió dos veces, la viva es la de abajo); null si el
    /// caché compactó y el ancla se perdió (entonces ya no se puede reflow
    /// sin romper el documento) o la respuesta todavía no está entera.
    pub fn start(self: *const State, doc: []const u8) ?usize {
        if (!self.active()) return null;
        const needle = self.rows orelse return null;
        if (needle.len == 0) return null;
        return std.mem.lastIndexOf(u8, doc, needle);
    }
};

/// Pipeline puro markdown -> spacing -> estilo -> envoltorio. Extraído para
/// que el resize pueda re-renderizar desde el texto original, no desde las
/// filas ya cortadas al ancho anterior.
///
/// Las tablas y los bloques de código salen ya ajustados al ancho (caja y
/// marco propios) y NO pasan por el envoltorio: solo reciben el gutter. El
/// resto de la prosa se envuelve como siempre y después se le da color a
/// viñetas, números, barras de cita y reglas (antes de envolver tienen que
/// llegar con los bytes atenuados de fx: el envoltorio reconoce la sangría
/// colgante por esos bytes exactos).
pub fn renderAnswerRows(
    alloc: std.mem.Allocator,
    content: []const u8,
    cols: u16,
    detailed: bool,
) ![]u8 {
    const active_theme = shared_theme.current();
    const light = active_theme.light;
    const palette = if (!active_theme.syntax.enabled and active_theme.divider_style.len == 0)
        &answer_palette.plain
    else
        answer_palette.forTheme(light);
    const saved_headings = block_render.heading_styles;
    block_render.heading_styles = &palette.heading;
    defer block_render.heading_styles = saved_headings;

    const gutter = assistant_wrap.gutterWidth(cols);
    const width: usize = cols -| gutter;
    var md: assistant_presentation.MarkdownProcessor = .{ .terminal_width = cols };
    defer md.deinit(alloc);
    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(alloc);
    var code_sink = CodeSink{ .alloc = alloc, .light = light, .palette = palette, .width = width, .blocks = &blocks };
    var table_sink = TableSink{ .alloc = alloc, .md = &md, .palette = palette, .width = width, .blocks = &blocks };
    const code_completion: assistant_presentation.CodeBlockCompletion = .{ .ctx = &code_sink, .deliver = CodeSink.deliver };
    const table_completion: assistant_presentation.TableCompletion = .{ .ctx = &table_sink, .deliver = TableSink.deliver };
    const completions: assistant_presentation.MarkdownCompletions = .{ .code = &code_completion, .table = &table_completion };
    const spaced = try block_spacing.normalize(alloc, content);
    defer alloc.free(spaced);
    var styled: std.ArrayList(u8) = .empty;
    defer styled.deinit(alloc);
    try md.pushWithCompletions(alloc, spaced, &styled, completions);
    try md.flushWithCompletions(alloc, &styled, completions);
    if (styled.items.len == 0) return alloc.dupe(u8, "");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var levels: ListLevels = .{};
    var cursor: usize = 0;
    for (blocks.items) |block| {
        try appendProse(alloc, &out, styled.items[cursor..block.start], cols, palette, &levels);
        const prefixed = try assistant_wrap.prefixStructuralRows(alloc, styled.items[block.start..block.end], gutter);
        defer alloc.free(prefixed);
        try out.appendSlice(alloc, prefixed);
        cursor = block.end;
    }
    try appendProse(alloc, &out, styled.items[cursor..], cols, palette, &levels);
    const wrapped = try out.toOwnedSlice(alloc);
    if (!detailed) return wrapped;
    defer alloc.free(wrapped);
    // La respuesta abre con ⏺, como los pasos. Si empieza con una caja o un
    // marco, o su primer renglón ya llena el ancho, la marca va en las dos
    // columnas del gutter para no pasar de `cols`.
    const block_first = blocks.items.len > 0 and !hasVisible(styled.items[0..blocks.items[0].start]);
    const marked = try markAnswerLead(alloc, wrapped, cols, block_first);
    return marked orelse alloc.dupe(u8, wrapped);
}

/// Bytes de `styled` que ya salieron ajustados al ancho (tabla o código).
const Block = struct { start: usize, end: usize };

/// Prosa envuelta al ancho y con color en sus marcadores.
fn appendProse(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    cols: u16,
    palette: *const answer_palette.Palette,
    levels: *ListLevels,
) !void {
    if (text.len == 0) return;
    // Un `<br>` marcado que no terminó dentro de una caja (la tabla no era
    // válida o no cupo) vuelve a ser el texto que escribió el modelo.
    const restored = if (std.mem.indexOfScalar(u8, text, table_layout.break_mark) != null)
        try std.mem.replaceOwned(u8, alloc, text, &.{table_layout.break_mark}, "<br>")
    else
        text;
    defer if (restored.ptr != text.ptr) alloc.free(restored);
    const wrapped = try assistant_wrap.wrapTranscriptAssistantTextInterruptible(alloc, restored, cols, null);
    defer alloc.free(wrapped);
    try recolorMarkers(alloc, out, wrapped, palette, levels);
}

fn hasVisible(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = @max(ansiSequenceEnd(text, i), i + 1);
            continue;
        }
        if (text[i] != '\n' and text[i] != ' ') return true;
        i += 1;
    }
    return false;
}

const dim_open = "\x1b[2m";
const dim_close = "\x1b[22m";

/// Viñetas, números de lista, barras de cita y reglas horizontales salen
/// del presentador (y del envoltorio, en las continuaciones) como bytes
/// atenuados fijos; aquí se les pone su color. Seguro porque todo ESC de la
/// respuesta lo escribe el renderer: el texto del modelo llega saneado.
fn recolorMarkers(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    palette: *const answer_palette.Palette,
    levels: *ListLevels,
) !void {
    var i: usize = 0;
    // Espacios vistos desde el inicio del renglón (sangría del marcador) y
    // si el renglón ya tuvo texto.
    var spaces: usize = 0;
    var row_has_text = false;
    while (i < text.len) {
        const rest = text[i..];
        if (rest[0] == '\n') {
            try out.append(alloc, '\n');
            spaces = 0;
            row_has_text = false;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, rest, dim_open)) {
            const after = rest[dim_open.len..];
            if (std.mem.startsWith(u8, after, "•")) {
                // La viñeta; dentro de una cita el envoltorio puede cortar
                // en su espacio cuando la primera palabra no cabe.
                try out.appendSlice(alloc, palette.marker[@min(levels.depthAt(spaces), palette.marker.len - 1)]);
                try out.appendSlice(alloc, "•\x1b[39m");
                i += dim_open.len + "•".len;
                if (std.mem.startsWith(u8, text[i..], " " ++ dim_close)) {
                    try out.append(alloc, ' ');
                    i += 1 + dim_close.len;
                } else if (std.mem.startsWith(u8, text[i..], dim_close)) {
                    i += dim_close.len;
                }
                row_has_text = true;
                continue;
            }
            if (orderedMarkerLen(after)) |len| {
                if (std.mem.startsWith(u8, after[len..], dim_close)) {
                    try out.appendSlice(alloc, palette.marker[@min(levels.depthAt(spaces), palette.marker.len - 1)]);
                    try out.appendSlice(alloc, after[0..len]);
                    try out.appendSlice(alloc, "\x1b[39m");
                    i += dim_open.len + len + dim_close.len;
                    row_has_text = true;
                    continue;
                }
            }
            if (std.mem.startsWith(u8, after, "│ " ++ dim_close)) {
                try out.appendSlice(alloc, palette.quote_bar);
                try out.appendSlice(alloc, "│\x1b[39m ");
                i += dim_open.len + "│ ".len + dim_close.len;
                spaces += 1;
                continue;
            }
            if (ruleLen(after)) |len| {
                if (std.mem.startsWith(u8, after[len..], dim_close)) {
                    try out.appendSlice(alloc, palette.rule);
                    try out.appendSlice(alloc, after[0..len]);
                    try out.appendSlice(alloc, "\x1b[39m");
                    i += dim_open.len + len + dim_close.len;
                    levels.len = 0;
                    row_has_text = true;
                    continue;
                }
            }
        }
        if (rest[0] == 0x1b) {
            const end = @max(ansiSequenceEnd(text, i), i + 1);
            try out.appendSlice(alloc, text[i..end]);
            i = end;
            continue;
        }
        if (rest[0] == ' ') {
            if (!row_has_text) spaces += 1;
        } else if (!row_has_text) {
            // Texto al ras del gutter: terminó la lista.
            if (spaces <= 2) levels.len = 0;
            row_has_text = true;
        }
        try out.append(alloc, rest[0]);
        i += 1;
    }
}

/// Sangrías de los marcadores de la lista en curso: la profundidad de un
/// marcador es su nivel de anidamiento, no su cantidad de espacios (los
/// modelos anidan con 2, 3 o 4 espacios, o bajo «10. »).
const ListLevels = struct {
    indents: [8]usize = undefined,
    len: usize = 0,

    fn depthAt(self: *ListLevels, indent: usize) usize {
        while (self.len > 0 and self.indents[self.len - 1] > indent) self.len -= 1;
        if (self.len > 0 and self.indents[self.len - 1] == indent) return self.len - 1;
        if (self.len < self.indents.len) {
            self.indents[self.len] = indent;
            self.len += 1;
        }
        return self.len - 1;
    }
};

/// Largo de `12.` / `3)` al inicio de `text`.
fn orderedMarkerLen(text: []const u8) ?usize {
    var n: usize = 0;
    while (n < text.len and n < 9 and std.ascii.isDigit(text[n])) n += 1;
    if (n == 0 or n >= text.len) return null;
    if (text[n] != '.' and text[n] != ')') return null;
    return n + 1;
}

/// Largo de una corrida de `─` (regla horizontal) al inicio de `text`.
fn ruleLen(text: []const u8) ?usize {
    const glyph = "─";
    var n: usize = 0;
    while (std.mem.startsWith(u8, text[n..], glyph)) n += glyph.len;
    return if (n >= 3 * glyph.len) n else null;
}

/// Tablas en caja ajustadas al ancho (table_layout). La sangría de una
/// tabla dentro de una lista sale de las líneas crudas que el presentador
/// todavía guarda en `pipe_buf` mientras entrega la tabla.
const TableSink = struct {
    alloc: std.mem.Allocator,
    md: *const assistant_presentation.MarkdownProcessor,
    palette: *const answer_palette.Palette,
    width: usize,
    blocks: *std.ArrayList(Block),

    fn deliver(
        ctx: *anyopaque,
        table: assistant_presentation.TablePayload,
        out: *std.ArrayList(u8),
    ) anyerror!void {
        const self: *TableSink = @ptrCast(@alignCast(ctx));
        const raw = self.md.pipe_buf.items;
        var indent: usize = 0;
        while (indent < raw.len and raw[indent] == ' ') indent += 1;
        if (indent * 2 > self.width) indent = 0;
        var rows: std.ArrayList(u8) = .empty;
        defer rows.deinit(self.alloc);
        if (try table_layout.render(self.alloc, table, self.width - indent, self.palette.table, &rows) == null) {
            // Ni en fichas cabe (terminal angostísima): la tabla de fx, que
            // pasa por el envoltorio como antes.
            try assistant_presentation.renderTablePayload(self.alloc, table, out);
        } else {
            const start = out.items.len;
            var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rows.items, "\n"), '\n');
            while (it.next()) |row| {
                try out.appendNTimes(self.alloc, ' ', indent);
                try out.appendSlice(self.alloc, row);
                try out.append(self.alloc, '\n');
            }
            try self.blocks.append(self.alloc, .{ .start = start, .end = out.items.len });
        }
        var owned = table;
        owned.deinit(self.alloc);
    }
};

/// Bloque de código en un marco abierto, con la etiqueta del lenguaje
/// arriba y el resaltado del tema:
///
///     ╭─ zig ──────────
///     │ const x = 1;
///     ╰────────────────
///
/// Las líneas largas se cortan al ancho dentro del marco (la sangría y los
/// espacios del código se respetan) en vez de dejarlas al envoltorio. Ningún
/// renglón pasa del ancho: una etiqueta larga se recorta con «…» y en una
/// terminal muy angosta el código sale sin marco, por el envoltorio.
const CodeSink = struct {
    alloc: std.mem.Allocator,
    light: bool,
    palette: *const answer_palette.Palette,
    width: usize,
    blocks: *std.ArrayList(Block),

    /// Paradas de tabulación del código, desde su primera columna: las del
    /// terminal (8), así el código con columnas alineadas por tabs se ve como
    /// con `cat`.
    const tab_stop = 8;
    /// Por debajo de esto el marco no deja lugar al código.
    const min_frame_width = 12;

    fn deliver(
        ctx: *anyopaque,
        block: assistant_presentation.CodeBlockPayload,
        out: *std.ArrayList(u8),
    ) anyerror!void {
        const self: *CodeSink = @ptrCast(@alignCast(ctx));
        const alloc = self.alloc;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // El código es verbatim: un `<br>` que llegó marcado (normalize y el
        // presentador no coincidieron en dónde empieza el bloque) vuelve a
        // ser el texto del modelo, nunca un byte de control en la terminal.
        const code = try restoreBreaks(arena, block.code);
        const language = try restoreBreaks(arena, block.language);
        const profile = languages.resolve(language) orelse languages.infer(arena, code);
        const label = if (language.len > 0)
            language
        else if (profile) |p| p.label else "text";
        // Los tabs se expanden a su parada: fuera del envoltorio, el terminal
        // los llevaría a las suyas y movería el marco.
        const source = try expandTabs(arena, std.mem.trim(u8, code, "\n"), tab_stop);
        const theme: code_highlight.Theme = if (self.light) .light else .dark;
        const highlighted = if (source.len == 0)
            source
        else if (profile) |p|
            if (p.diff_lines)
                try code_highlight.highlightDiff(
                    arena,
                    source,
                    theme,
                    ui_render.diff_added_marker_style,
                    ui_render.diff_removed_marker_style,
                )
            else
                try code_highlight.highlight(arena, source, p, theme, "\x1b[22m")
        else
            source;

        if (self.width < min_frame_width) {
            try writeUnframed(alloc, out, label, highlighted);
        } else {
            try self.writeFramed(arena, out, label, highlighted);
        }
        var owned = block;
        owned.deinit(alloc);
    }

    fn writeFramed(self: *CodeSink, arena: std.mem.Allocator, out: *std.ArrayList(u8), label: []const u8, highlighted: []const u8) !void {
        const alloc = self.alloc;
        const frame = self.palette.code_frame;
        const inner = self.width - 2;
        var rows: std.ArrayList([]const u8) = .empty;
        var longest: usize = 0;
        var it = std.mem.splitScalar(u8, highlighted, '\n');
        while (it.next()) |line| {
            for (try table_layout.hardWrapStyled(arena, line, inner)) |row| {
                longest = @max(longest, display_width.visibleWidthIgnoringAnsi(row));
                try rows.append(arena, row);
            }
        }
        // «╭─ » + etiqueta + « » + al menos un «─».
        const max_label = self.width - 5;
        const shown = if (display_width.visibleWidth(label) <= max_label)
            label
        else
            try std.fmt.allocPrint(arena, "{s}…", .{display_width.prefixByWidth(label, max_label - 1)});
        const label_w = display_width.visibleWidth(shown);
        const frame_w = @min(@max(longest + 2, label_w + 5, 24), self.width);

        const start = out.items.len;
        try out.appendSlice(alloc, frame);
        try out.appendSlice(alloc, "╭─ \x1b[39m");
        try out.appendSlice(alloc, self.palette.code_label);
        try out.appendSlice(alloc, shown);
        try out.appendSlice(alloc, "\x1b[39m ");
        try out.appendSlice(alloc, frame);
        for (0..frame_w - (label_w + 4)) |_| try out.appendSlice(alloc, "─");
        try out.appendSlice(alloc, "\x1b[0m\n");
        for (rows.items) |row| {
            try out.appendSlice(alloc, frame);
            try out.appendSlice(alloc, "│\x1b[39m ");
            try out.appendSlice(alloc, row);
            try out.appendSlice(alloc, "\x1b[0m\n");
        }
        try out.appendSlice(alloc, frame);
        try out.appendSlice(alloc, "╰");
        for (0..frame_w - 1) |_| try out.appendSlice(alloc, "─");
        try out.appendSlice(alloc, "\x1b[0m\n");
        try self.blocks.append(alloc, .{ .start = start, .end = out.items.len });
    }

    /// Sin marco (terminal angostísima): etiqueta atenuada y cada línea con
    /// el riel atenuado, como el código de fx; pasa por el envoltorio, que
    /// la ajusta al ancho.
    fn writeUnframed(alloc: std.mem.Allocator, out: *std.ArrayList(u8), label: []const u8, highlighted: []const u8) !void {
        try out.appendSlice(alloc, "\x1b[2m");
        try out.appendSlice(alloc, label);
        try out.appendSlice(alloc, "\x1b[22m\n");
        var it = std.mem.splitScalar(u8, highlighted, '\n');
        while (it.next()) |line| {
            try out.appendSlice(alloc, "\x1b[2m│ \x1b[22m");
            try out.appendSlice(alloc, line);
            try out.appendSlice(alloc, "\x1b[0m\n");
        }
    }
};

/// `text` con cada `break_mark` devuelto a `<br>`.
fn restoreBreaks(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, table_layout.break_mark) == null) return text;
    return std.mem.replaceOwned(u8, arena, text, &.{table_layout.break_mark}, "<br>");
}

/// `text` con cada tab cambiado por los espacios hasta la siguiente parada
/// (múltiplos de `stop`, contados desde el inicio de su línea).
fn expandTabs(arena: std.mem.Allocator, text: []const u8, stop: usize) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\t') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var col: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        switch (text[i]) {
            '\t' => {
                const spaces = stop - col % stop;
                try out.appendNTimes(arena, ' ', spaces);
                col += spaces;
                i += 1;
            },
            '\n' => {
                try out.append(arena, '\n');
                col = 0;
                i += 1;
            },
            else => {
                const unit = display_width.displayUnitAt(text, i);
                try out.appendSlice(arena, text[i .. i + unit.byte_len]);
                col += unit.cell_width;
                i += unit.byte_len;
            },
        }
    }
    return out.items;
}

/// Pone ⏺ al principio de la respuesta: «  ⏺ texto» si el primer renglón
/// tiene lugar para las dos columnas de la marca; si no (o `in_gutter`, una
/// respuesta que abre con una caja o un marco), la marca ocupa el gutter:
/// «⏺ texto», con el mismo ancho.
fn markAnswerLead(alloc: std.mem.Allocator, wrapped: []const u8, cols: u16, in_gutter: bool) !?[]u8 {
    var i: usize = 0;
    while (i < wrapped.len) {
        if (wrapped[i] == 0x1b) {
            i = @max(ansiSequenceEnd(wrapped, i), i + 1);
            continue;
        }
        if (wrapped[i] == '\n') {
            i += 1;
            continue;
        }
        break;
    }
    if (i + 2 > wrapped.len or !std.mem.eql(u8, wrapped[i .. i + 2], "  ")) return null;
    if (i + 2 < wrapped.len and wrapped[i + 2] == ' ') return null;
    const row_end = std.mem.indexOfScalarPos(u8, wrapped, i, '\n') orelse wrapped.len;
    const full = display_width.visibleWidthIgnoringAnsi(wrapped[i..row_end]) + 2 > cols;
    if (in_gutter or full) return try std.fmt.allocPrint(alloc, "{s}⏺ {s}", .{ wrapped[0..i], wrapped[i + 2 ..] });
    return try std.fmt.allocPrint(alloc, "{s}  ⏺ {s}", .{ wrapped[0..i], wrapped[i + 2 ..] });
}

/// Fin de la secuencia de escape que empieza en `start`: CSI y también OSC
/// (un OSC 8 con su URL de hasta 2 KB se copia entero, no byte a byte).
fn ansiSequenceEnd(text: []const u8, start: usize) usize {
    return display_width.ansiSequenceEnd(text, start);
}
