//! Tarjeta con la que se pide aprobar un comando.
//!
//!     ╭─ Approve command? ──────────────────────────────
//!     │ cd /tmp/rvfx && (curl -sS -m 20 -L 'https://…' -o yt.html
//!     │ ↳ 2>&1 | tail -1) && python3 - <<'EOF'
//!     │ import re,html
//!     │ EOF
//!     ╰─────────────────────────────────────────────────
//!       [Enter/y] Yes   [Esc/n] No
//!
//! Antes era «Approve command?» pegado al comando crudo: el terminal lo
//! cortaba a media palabra, un heredoc no se distinguía de la línea que lo
//! abre y todo salía en un solo gris (el tema de fx es monocromo). Aquí:
//!
//! - El comando va enmarcado y resaltado como shell, una línea del comando
//!   por fila. Una línea que no cabe sigue en filas con la marca `↳`, así un
//!   corte de la tarjeta no se confunde con un salto de línea del comando.
//! - El cuerpo de un heredoc se resalta con el lenguaje de quien lo recibe
//!   (`python3 - <<'EOF'` es Python, `cat > x.json <<EOF` es JSON); si no se
//!   sabe, va llano: mejor sin color que con los colores de otro lenguaje.
//! - Ninguna fila pasa del ancho de la terminal (el terminal ya no corta
//!   nada). Por debajo de `min_frame_width` cae a un formato sin marco.
//! - Lo que se aprueba es lo que se ve: no se recorta nada del comando, y los
//!   bytes de control llegan como texto (`\x1b`), nunca crudos — un comando no
//!   puede borrar la pantalla ni esconder su cola mientras pide permiso.
//! - Los textos que esperan los contratos del flujo («Approve command?»,
//!   «[Enter/y] Yes», «✖ Rejected by user») siguen contiguos en los bytes.
const std = @import("std");
const code_highlight = @import("../agent/presentation/code_highlight.zig");
const languages = @import("../agent/presentation/code_highlight_languages.zig");
const table_layout = @import("../assistant/table_layout.zig");
const display_width = @import("../shared/display_width.zig");
const shared_theme = @import("../shared/theme.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const title = "Approve command?";
pub const approve_hint = "[Enter/y] Yes";
pub const reject_hint = "[Esc/n] No";
pub const approved_text = "✔ Approved";
pub const rejected_text = "✖ Rejected by user";
/// Abre cada fila que continúa una línea del comando que no cupo.
pub const continuation_mark = "↳ ";

/// Por debajo de este ancho el marco no deja lugar ni al título.
pub const min_frame_width: usize = 24;
/// Ancho mínimo de la caja cuando hay lugar: el de la fila de opciones, para
/// que un comando corto no deje las opciones asomando fuera del marco.
const preferred_frame_width: usize = 30;

const reset = "\x1b[0m";
const rail = "│";
/// Paradas de tabulación del comando (las del terminal, como `cat`).
const tab_stop: usize = 8;

/// Colores propios de la tarjeta (256 colores, un escape por atributo). El
/// tema de fx no trae ámbar, verde ni rojo: sus `warning`, `green` y `red`
/// son el mismo gris.
pub const Palette = struct {
    /// Marco y riel: ámbar, para que se lea como «esto espera tu respuesta».
    frame: []const u8,
    title: []const u8,
    approve: []const u8,
    reject: []const u8,
    /// Marca de continuación.
    muted: []const u8,
    /// Opción que ni acepta ni cancela («enviar tal cual»).
    neutral: []const u8,
};

pub const dark: Palette = .{
    .frame = "\x1b[38;5;179m",
    .title = "\x1b[1m\x1b[38;5;179m",
    .approve = "\x1b[38;5;114m",
    .reject = "\x1b[38;5;203m",
    .muted = "\x1b[38;5;240m",
    .neutral = "\x1b[38;5;250m",
};

pub const light: Palette = .{
    .frame = "\x1b[38;5;136m",
    .title = "\x1b[1m\x1b[38;5;136m",
    .approve = "\x1b[38;5;28m",
    .reject = "\x1b[38;5;160m",
    .muted = "\x1b[38;5;250m",
    .neutral = "\x1b[38;5;240m",
};

/// Una opción de la fila de respuestas: `[Enter/y] Yes`.
pub const Tone = enum { approve, reject, muted };
pub const Option = struct {
    keys: []const u8,
    label: []const u8,
    tone: Tone,
};

/// Una pregunta con el mismo marco que la aprobación de un comando: título,
/// unas líneas de texto llano y las opciones debajo.
pub const Question = struct {
    title: []const u8,
    lines: []const []const u8,
    options: []const Option,
};

const command_options = [_]Option{
    .{ .keys = "[Enter/y]", .label = "Yes", .tone = .approve },
    .{ .keys = "[Esc/n]", .label = "No", .tone = .reject },
};

pub fn forTheme(is_light: bool) *const Palette {
    return if (is_light) &light else &dark;
}

/// La tarjeta con el tema activo.
pub fn renderCurrent(alloc: Allocator, command: []const u8, cols: u16) ![]u8 {
    return render(alloc, command, cols, shared_theme.current().light);
}

/// El resultado con el tema activo.
pub fn renderOutcomeCurrent(alloc: Allocator, approved: bool) ![]u8 {
    return renderOutcome(alloc, approved, shared_theme.current().light);
}

/// Filas de la tarjeta para una terminal de `cols` columnas, cada una
/// terminada en '\n'. El llamador es dueño del resultado.
pub fn render(alloc: Allocator, command: []const u8, cols: u16, is_light: bool) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const palette = forTheme(is_light);
    const shape = Shape.of(cols);

    const safe = try terminalSafe(arena, command);
    const theme: code_highlight.Theme = if (is_light) .light else .dark;
    const highlighted = try highlightCommand(arena, safe, theme);
    const rows = try codeRows(arena, palette, highlighted, shape.inner);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try writeCard(alloc, &out, palette, title, rows, shape);
    try writeOptions(alloc, &out, palette, &command_options, shape.width);
    return out.toOwnedSlice(alloc);
}

/// La pregunta con el tema activo.
pub fn renderQuestionCurrent(alloc: Allocator, question: Question, cols: u16) ![]u8 {
    return renderQuestion(alloc, question, cols, shared_theme.current().light);
}

/// Una pregunta enmarcada como la aprobación. El texto es prosa: se parte
/// por palabras y sin marca de continuación; los bytes de control llegan
/// como texto, igual que en el comando.
pub fn renderQuestion(alloc: Allocator, question: Question, cols: u16, is_light: bool) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const palette = forTheme(is_light);
    const shape = Shape.of(cols);

    var rows: std.ArrayList([]const u8) = .empty;
    for (question.lines) |line| {
        const safe = try terminalSafe(arena, line);
        var logical = std.mem.splitScalar(u8, safe, '\n');
        while (logical.next()) |piece| {
            try rows.appendSlice(arena, try table_layout.commandWrapStyled(arena, piece, @max(shape.inner, 1)));
        }
    }

    const safe_title = try terminalSafe(arena, question.title);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try writeCard(alloc, &out, palette, safe_title, rows.items, shape);
    try writeOptions(alloc, &out, palette, question.options, shape.width);
    return out.toOwnedSlice(alloc);
}

/// Cómo se arma la tarjeta a un ancho: con marco, sólo con riel o sin nada.
const Shape = struct {
    width: usize,
    framed: bool,
    with_rail: bool,
    /// Columnas para el contenido de cada fila.
    inner: usize,

    fn of(cols: u16) Shape {
        const width: usize = @max(cols, 1);
        const framed = width >= min_frame_width;
        const with_rail = framed or width >= 4;
        return .{ .width = width, .framed = framed, .with_rail = with_rail, .inner = if (with_rail) width - 2 else width };
    }
};

fn writeCard(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    palette: *const Palette,
    title_text: []const u8,
    rows: []const []const u8,
    shape: Shape,
) !void {
    if (shape.framed) {
        try writeFramed(alloc, out, palette, title_text, rows, shape.width);
    } else {
        try writeUnframed(alloc, out, palette, title_text, rows, shape);
    }
}

/// La fila que queda debajo de la tarjeta cuando el usuario contesta.
pub fn renderOutcome(alloc: Allocator, approved: bool, is_light: bool) ![]u8 {
    const palette = forTheme(is_light);
    return std.fmt.allocPrint(alloc, "{s}{s}{s}\n", .{
        if (approved) palette.approve else palette.reject,
        if (approved) approved_text else rejected_text,
        reset,
    });
}

/// El comando listo para mostrarse: sin líneas en blanco en los bordes, con
/// los tabs en su parada y con todo byte de control o no imprimible escrito
/// como texto. El salto de línea es lo único que se conserva: separa las
/// filas.
fn terminalSafe(arena: Allocator, command: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const trimmed = std.mem.trim(u8, command, "\r\n");
    var first = true;
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |raw_line| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        // CRLF: el retorno pegado al salto no es parte del comando.
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const expanded = try expandTabs(arena, line);
        var encoder = text_utils.IncrementalTerminalSafeEncoder{};
        try encoder.append(&out.writer, expanded);
        try encoder.finish(&out.writer);
    }
    return out.written();
}

/// El comando resaltado: shell, y el cuerpo de cada heredoc con su lenguaje.
/// El texto no cambia; solo se le agregan colores.
fn highlightCommand(arena: Allocator, safe: []const u8, theme: code_highlight.Theme) ![]const u8 {
    const shell = languages.resolve("sh") orelse return safe;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, safe, '\n');
    while (it.next()) |line| try lines.append(arena, line);

    var out: std.ArrayList(u8) = .empty;
    var chunk_start: usize = 0;
    var index: usize = 0;
    while (index < lines.items.len) : (index += 1) {
        const doc = heredocOpener(lines.items[index]) orelse continue;
        // Sin línea de cierre no es un heredoc que se pueda leer como tal
        // (o era un `<<` dentro de comillas): todo sigue siendo shell.
        const close = heredocClose(lines.items, index + 1, doc) orelse continue;
        try appendHighlighted(arena, &out, lines.items[chunk_start .. index + 1], shell, theme);
        const body = lines.items[index + 1 .. close];
        const profile = if (heredocLanguageLabel(lines.items[index])) |label| languages.resolve(label) else null;
        if (profile) |p| {
            try appendHighlighted(arena, &out, body, p, theme);
        } else {
            for (body) |line| {
                try out.appendSlice(arena, line);
                try out.append(arena, '\n');
            }
        }
        // El delimitador de cierre es una marca, no un comando.
        try out.appendSlice(arena, lines.items[close]);
        try out.append(arena, '\n');
        chunk_start = close + 1;
        index = close;
    }
    try appendHighlighted(arena, &out, lines.items[chunk_start..], shell, theme);
    // Cada tramo dejó su salto final: sobra el último.
    if (out.items.len > 0 and out.items[out.items.len - 1] == '\n') out.items.len -= 1;
    return out.items;
}

fn appendHighlighted(
    arena: Allocator,
    out: *std.ArrayList(u8),
    lines: []const []const u8,
    profile: *const languages.Profile,
    theme: code_highlight.Theme,
) !void {
    if (lines.len == 0) return;
    const source = try std.mem.join(arena, "\n", lines);
    try out.appendSlice(arena, try code_highlight.highlight(arena, source, profile, theme, null));
    try out.append(arena, '\n');
}

const Heredoc = struct {
    delimiter: []const u8,
    /// `<<-`: el cierre puede venir sangrado.
    strip_indent: bool,
    /// Posición del `<<` en la línea.
    at: usize,
};

/// El heredoc que abre `line` (`<<EOF`, `<<'EOF'`, `<<"EOF"`, `<<-EOF`), o
/// null. `<<<` es un here-string, no un heredoc.
fn heredocOpener(line: []const u8) ?Heredoc {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, "<<")) |at| {
        from = at + 2;
        if (from < line.len and line[from] == '<') {
            while (from < line.len and line[from] == '<') from += 1;
            continue;
        }
        var i = from;
        const strip = i < line.len and line[i] == '-';
        if (strip) i += 1;
        while (i < line.len and line[i] == ' ') i += 1;
        if (i < line.len and line[i] == '\\') i += 1;
        if (i >= line.len) return null;
        if (line[i] == '\'' or line[i] == '"') {
            const quote = line[i];
            const end = std.mem.indexOfScalarPos(u8, line, i + 1, quote) orelse return null;
            if (end == i + 1) return null;
            return .{ .delimiter = line[i + 1 .. end], .strip_indent = strip, .at = at };
        }
        var end = i;
        while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_')) end += 1;
        if (end == i) continue;
        return .{ .delimiter = line[i..end], .strip_indent = strip, .at = at };
    }
    return null;
}

fn heredocClose(lines: []const []const u8, from: usize, doc: Heredoc) ?usize {
    var index = from;
    while (index < lines.len) : (index += 1) {
        const candidate = if (doc.strip_indent) std.mem.trimStart(u8, lines[index], " ") else lines[index];
        if (std.mem.eql(u8, candidate, doc.delimiter)) return index;
    }
    return null;
}

const Interpreter = struct { prefix: []const u8, label: []const u8 };

/// Quién recibe el heredoc y en qué lenguaje se resalta su cuerpo.
const interpreters = [_]Interpreter{
    .{ .prefix = "python", .label = "python" },
    .{ .prefix = "pypy", .label = "python" },
    .{ .prefix = "node", .label = "js" },
    .{ .prefix = "deno", .label = "ts" },
    .{ .prefix = "bun", .label = "ts" },
    .{ .prefix = "ruby", .label = "ruby" },
    .{ .prefix = "perl", .label = "perl" },
    .{ .prefix = "php", .label = "php" },
    .{ .prefix = "lua", .label = "lua" },
    .{ .prefix = "bash", .label = "sh" },
    .{ .prefix = "zsh", .label = "sh" },
    .{ .prefix = "sh", .label = "sh" },
    .{ .prefix = "psql", .label = "sql" },
    .{ .prefix = "sqlite3", .label = "sql" },
    .{ .prefix = "mysql", .label = "sql" },
};

/// Etiqueta de lenguaje del cuerpo del heredoc que abre `line`, o null si no
/// abre ninguno o no se sabe (entonces el cuerpo va sin resaltar):
/// - el intérprete que lo lee (`python3 - <<'EOF'`, `node <<EOF`, `psql … <<SQL`);
/// - o la extensión del archivo al que se redirige (`cat > cfg.json <<EOF`).
pub fn heredocLanguageLabel(line: []const u8) ?[]const u8 {
    const doc = heredocOpener(line) orelse return null;
    // El comando simple que recibe el heredoc: desde el último separador.
    var start: usize = 0;
    for (line[0..doc.at], 0..) |byte, i| switch (byte) {
        '|', ';', '&', '(', '{', '`' => start = i + 1,
        else => {},
    };
    const segment = line[start..];
    var redirect_target: ?[]const u8 = null;
    var expect_target = false;
    var words = std.mem.tokenizeAny(u8, segment, " ");
    while (words.next()) |raw_word| {
        if (std.mem.startsWith(u8, raw_word, "<<")) break;
        if (std.mem.eql(u8, raw_word, ">") or std.mem.eql(u8, raw_word, ">>")) {
            expect_target = true;
            continue;
        }
        const word = std.mem.trim(u8, raw_word, "'\"");
        if (expect_target) {
            redirect_target = word;
            expect_target = false;
            continue;
        }
        if (std.mem.startsWith(u8, raw_word, ">")) {
            redirect_target = std.mem.trim(u8, std.mem.trimStart(u8, raw_word, ">"), "'\"");
            continue;
        }
        const base = if (std.mem.lastIndexOfScalar(u8, word, '/')) |slash| word[slash + 1 ..] else word;
        for (interpreters) |interpreter| {
            if (!std.ascii.startsWithIgnoreCase(base, interpreter.prefix)) continue;
            // `python3.12`, `node18`: versión pegada, no otra palabra (`shellcheck`).
            const rest = base[interpreter.prefix.len..];
            var version = true;
            for (rest) |c| {
                if (!std.ascii.isDigit(c) and c != '.') version = false;
            }
            // La etiqueta es la del perfil que lo va a resaltar (js → ts).
            if (version) return if (languages.resolve(interpreter.label)) |profile| profile.label else null;
        }
    }
    const target = redirect_target orelse return null;
    const name = if (std.mem.lastIndexOfScalar(u8, target, '/')) |slash| target[slash + 1 ..] else target;
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
        const extension = name[dot + 1 ..];
        if (languages.resolve(extension)) |profile| return profile.label;
        return null;
    }
    if (languages.resolve(name)) |profile| return profile.label;
    return null;
}

/// `line` con cada tab cambiado por los espacios hasta su parada.
fn expandTabs(arena: Allocator, line: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, line, '\t') == null) return line;
    var out: std.ArrayList(u8) = .empty;
    var col: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == '\t') {
            const spaces = tab_stop - col % tab_stop;
            try out.appendNTimes(arena, ' ', spaces);
            col += spaces;
            i += 1;
            continue;
        }
        const unit = display_width.displayUnitAt(line, i);
        try out.appendSlice(arena, line[i .. i + unit.byte_len]);
        col += unit.cell_width;
        i += unit.byte_len;
    }
    return out.items;
}

/// Las filas del comando a `inner` columnas: cada línea en su fila y, si no
/// cabe, partida con la marca de continuación en las que siguen.
fn codeRows(arena: Allocator, palette: *const Palette, highlighted: []const u8, inner: usize) ![]const []const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    const mark_width = display_width.visibleWidth(continuation_mark);
    var lines = std.mem.splitScalar(u8, highlighted, '\n');
    while (lines.next()) |line| {
        if (display_width.visibleWidthIgnoringAnsi(line) <= inner) {
            try rows.append(arena, line);
            continue;
        }
        // La marca solo entra si deja lugar al texto.
        if (inner <= mark_width + 1) {
            try rows.appendSlice(arena, try table_layout.commandWrapStyled(arena, line, @max(inner, 1)));
            continue;
        }
        // Se corta en espacios: un argumento o una URL pasan enteros a la
        // fila siguiente en vez de partirse a media palabra.
        const pieces = try table_layout.commandWrapStyled(arena, line, inner - mark_width);
        for (pieces, 0..) |piece, index| {
            if (index == 0) {
                try rows.append(arena, piece);
            } else {
                try rows.append(arena, try std.fmt.allocPrint(arena, "{s}{s}{s}{s}", .{
                    palette.muted,
                    continuation_mark,
                    reset,
                    piece,
                }));
            }
        }
    }
    return rows.items;
}

fn writeRule(alloc: Allocator, out: *std.ArrayList(u8), count: usize) !void {
    for (0..count) |_| try out.appendSlice(alloc, "─");
}

fn writeFramed(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    palette: *const Palette,
    title_text: []const u8,
    rows: []const []const u8,
    width: usize,
) !void {
    var longest: usize = 0;
    for (rows) |row| longest = @max(longest, display_width.visibleWidthIgnoringAnsi(row));
    // «╭─ » + título + « » + al menos un «─». Un título que no deja lugar a
    // la regla se recorta.
    const max_title = width - 5;
    const shown_title = if (display_width.visibleWidth(title_text) <= max_title)
        title_text
    else
        display_width.prefixByWidth(title_text, max_title);
    const title_width = display_width.visibleWidth(shown_title);
    const frame_width = @min(@max(longest + 2, title_width + 5, preferred_frame_width), width);

    try out.appendSlice(alloc, palette.frame);
    try out.appendSlice(alloc, "╭─ ");
    try out.appendSlice(alloc, reset);
    try out.appendSlice(alloc, palette.title);
    try out.appendSlice(alloc, shown_title);
    try out.appendSlice(alloc, reset);
    try out.append(alloc, ' ');
    try out.appendSlice(alloc, palette.frame);
    try writeRule(alloc, out, frame_width - (title_width + 4));
    try out.appendSlice(alloc, reset);
    try out.append(alloc, '\n');

    for (rows) |row| {
        try out.appendSlice(alloc, palette.frame);
        try out.appendSlice(alloc, rail);
        try out.appendSlice(alloc, reset);
        try out.append(alloc, ' ');
        try out.appendSlice(alloc, row);
        try out.appendSlice(alloc, reset);
        try out.append(alloc, '\n');
    }

    try out.appendSlice(alloc, palette.frame);
    try out.appendSlice(alloc, "╰");
    try writeRule(alloc, out, frame_width - 1);
    try out.appendSlice(alloc, reset);
    try out.append(alloc, '\n');
}

/// Terminal angostísima: título, contenido con su riel (si cabe) y nada de
/// reglas que el terminal tendría que cortar.
fn writeUnframed(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    palette: *const Palette,
    title_text: []const u8,
    rows: []const []const u8,
    shape: Shape,
) !void {
    try writePlainWrapped(alloc, out, palette.title, title_text, shape.width);
    for (rows) |row| {
        if (shape.with_rail) {
            try out.appendSlice(alloc, palette.frame);
            try out.appendSlice(alloc, rail);
            try out.appendSlice(alloc, reset);
            try out.append(alloc, ' ');
        }
        try out.appendSlice(alloc, row);
        try out.appendSlice(alloc, reset);
        try out.append(alloc, '\n');
    }
}

fn toneStyle(palette: *const Palette, tone: Tone) []const u8 {
    return switch (tone) {
        .approve => palette.approve,
        .reject => palette.reject,
        .muted => palette.neutral,
    };
}

fn optionWidth(option: Option) usize {
    return display_width.visibleWidth(option.keys) + 1 + display_width.visibleWidth(option.label);
}

/// Las opciones, en una fila si caben y si no una por renglón. Cada una va
/// entera en un solo color: `[Enter/y] Yes` queda contiguo en los bytes.
fn writeOptions(alloc: Allocator, out: *std.ArrayList(u8), palette: *const Palette, options: []const Option, width: usize) !void {
    const indent = "  ";
    const gap = "   ";
    var one_row: usize = indent.len;
    for (options, 0..) |option, index| {
        if (index > 0) one_row += gap.len;
        one_row += optionWidth(option);
    }
    if (one_row <= width) {
        try out.appendSlice(alloc, indent);
        for (options, 0..) |option, index| {
            if (index > 0) try out.appendSlice(alloc, gap);
            try out.appendSlice(alloc, toneStyle(palette, option.tone));
            try out.appendSlice(alloc, option.keys);
            try out.append(alloc, ' ');
            try out.appendSlice(alloc, option.label);
            try out.appendSlice(alloc, reset);
        }
        try out.append(alloc, '\n');
        return;
    }
    for (options) |option| {
        const style = toneStyle(palette, option.tone);
        if (indent.len + optionWidth(option) <= width) {
            try out.appendSlice(alloc, indent);
            try out.appendSlice(alloc, style);
            try out.appendSlice(alloc, option.keys);
            try out.append(alloc, ' ');
            try out.appendSlice(alloc, option.label);
            try out.appendSlice(alloc, reset);
            try out.append(alloc, '\n');
        } else {
            var text_buf: [160]u8 = undefined;
            const text = std.fmt.bufPrint(&text_buf, "{s} {s}", .{ option.keys, option.label }) catch option.label;
            try writePlainWrapped(alloc, out, style, text, width);
        }
    }
}

/// `text` (sin escapes) en filas de `width` columnas con `style`.
fn writePlainWrapped(alloc: Allocator, out: *std.ArrayList(u8), style: []const u8, text: []const u8, width: usize) !void {
    var rest = text;
    while (rest.len > 0) {
        var piece = display_width.prefixByWidth(rest, width);
        // Siempre avanza, aunque la primera unidad no quepa.
        if (piece.len == 0) piece = rest[0..display_width.displayUnitAt(rest, 0).byte_len];
        try out.appendSlice(alloc, style);
        try out.appendSlice(alloc, piece);
        try out.appendSlice(alloc, reset);
        try out.append(alloc, '\n');
        rest = rest[piece.len..];
    }
}
