//! Espaciado entre bloques del markdown del assistant.
//!
//! El modelo suele emitir los bloques PEGADOS:
//!
//!     ## Características
//!     - **Tamaño**: 3.474 km.
//!     - **Gravedad**: 6 veces menor.
//!     ### Datos
//!     Texto pegado al título.
//!
//! El procesador de fx respeta la fuente, así que eso se pinta como un bloque
//! amontonado (título, lista y párrafo sin una sola línea en blanco). Aquí se
//! normaliza ANTES de renderizar: se inserta una línea en blanco entre
//! título/lista/párrafo/código, se colapsan los blancos repetidos y **no se
//! toca nada dentro de un bloque de código**.
const std = @import("std");
const bp = @import("../agent/presentation/block_parse.zig");
const table_layout = @import("table_layout.zig");

pub const LineKind = enum { blank, fence, heading, list_item, table, other };

fn trimLeft(line: []const u8) []const u8 {
    var index: usize = 0;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    return line[index..];
}

pub fn classify(line: []const u8) LineKind {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0) return .blank;
    if (bp.parseCodeFence(line) != null) return .fence;
    const left = trimLeft(line);
    if (left[0] == '#') {
        var hashes: usize = 0;
        while (hashes < left.len and left[hashes] == '#') hashes += 1;
        if (hashes <= 6 and (hashes == left.len or left[hashes] == ' ')) return .heading;
    }
    if (left.len >= 2 and (left[0] == '-' or left[0] == '*' or left[0] == '+') and left[1] == ' ') return .list_item;
    // Una fila con espacios (o \r) al final sigue siendo fila: si no, la
    // tabla se partía en dos con una línea en blanco en medio.
    const row = std.mem.trimEnd(u8, left, " \t\r");
    if (row.len >= 2 and row[0] == '|' and row[row.len - 1] == '|') return .table;
    // Lista ordenada: "1. texto".
    var digits: usize = 0;
    while (digits < left.len and left[digits] >= '0' and left[digits] <= '9') digits += 1;
    if (digits > 0 and digits + 1 < left.len and left[digits] == '.' and left[digits + 1] == ' ') return .list_item;
    return .other;
}

fn isIndentedContinuation(line: []const u8) bool {
    var sp: usize = 0;
    while (sp < line.len and (line[sp] == ' ' or line[sp] == '\t')) : (sp += 1) {}
    return sp >= 2 and sp < line.len;
}

fn needsBlankBetween(previous: LineKind, current: LineKind, current_line: []const u8) bool {
    if (previous == .heading or current == .heading) return true;
    if (previous == .list_item and current == .other) {
        if (isIndentedContinuation(current_line)) return false;
        return true;
    }
    if (previous == .other and current == .list_item) return true;
    if ((previous == .table) != (current == .table)) return true;
    if (previous == .fence) return true;
    // Un bloque de código SIEMPRE va separado del texto que lo precede:
    // pegado se lee como parte del párrafo.
    if (current == .fence) return true;
    return false;
}

const QuoteRun = struct { start: usize, end: usize, depth: usize };

/// Una corrida de `>` pegados se reescribe como citas anidadas solo hasta
/// esta profundidad. Más allá queda tal cual, como la leía fx (un párrafo),
/// porque cada nivel repite su riel en cada renglón envuelto y una corrida
/// de cientos de `>` multiplicaba la salida.
const max_nested_quote_depth = 8;

/// Corrida de `>` al inicio de la línea con al menos dos `>` pegados
/// (`>> x`, `> >> x`, `>>  >> x`): GFM la lee como citas anidadas y el
/// presentador de fx solo reconoce `> >`. `end` queda justo después del
/// último `>`; lo que sigue se conserva tal cual (así la reescritura es
/// idempotente). Con 4 espacios o más de sangría no se toca.
fn nestedQuoteRun(line: []const u8) ?QuoteRun {
    const start = line.len - trimLeft(line).len;
    if (start >= 4 or (start > 0 and line[0] == '\t')) return null;
    var i = start;
    var end = start;
    var depth: usize = 0;
    var glued = false;
    while (i < line.len) {
        if (line[i] == '>') {
            if (i > start and line[i - 1] == '>') glued = true;
            depth += 1;
            i += 1;
            end = i;
            continue;
        }
        if (line[i] != ' ' and line[i] != '\t') break;
        var j = i;
        while (j < line.len and (line[j] == ' ' or line[j] == '\t')) j += 1;
        if (j >= line.len or line[j] != '>') break;
        i = j;
    }
    if (!glued or depth > max_nested_quote_depth) return null;
    return .{ .start = start, .end = end, .depth = depth };
}

/// Lo que queda de una línea de cita sin sus marcadores `>` (cada uno con
/// su espacio opcional), o null si no empieza con `>`.
fn quoteContent(line: []const u8) ?[]const u8 {
    var rest = trimLeft(line);
    if (rest.len == 0 or rest[0] != '>') return null;
    while (rest.len > 0 and rest[0] == '>') {
        rest = rest[1..];
        if (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
        const next = trimLeft(rest);
        if (next.len > 0 and next[0] == '>') rest = next;
    }
    return rest;
}

/// Un ítem de lista sangrado (4 espacios o tab) sigue la lista aunque venga
/// tras un blanco; con `+` el presentador lo deja como código (diffs).
fn isIndentedListItem(line: []const u8) bool {
    if (bp.parseUnorderedList(line) == null and bp.parseOrderedList(line) == null) return false;
    return trimLeft(line)[0] != '+';
}

fn endsWithBlankLine(out: []const u8) bool {
    if (out.len < 2) return out.len == 0;
    return out[out.len - 1] == '\n' and out[out.len - 2] == '\n';
}

/// Normaliza el markdown de entrada. Idempotente: pasar dos veces el texto
/// devuelve lo mismo.
///
/// Regla de oro: **los párrafos separados por una línea en blanco se quedan
/// separados**. Esa línea es la que el modelo usa para decir "esto es otro
/// párrafo", y colapsarla convierte la respuesta en un bloque amontonado.
/// Lo que sí se hace es colapsar las repeticiones (tres blancos -> uno) y
/// AÑADIR un blanco donde el modelo pegó dos bloques que deben ir separados
/// (título/lista/párrafo/código).
pub fn normalize(alloc: std.mem.Allocator, markdown: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var in_fence = false;
    var open_fence: ?bp.CodeFence = null;
    // Código que el presentador de fx pinta sin fence: sangrado (tab o 4
    // espacios tras una línea en blanco, y lo que lo continúa) o un fence
    // dentro de una cita. Su texto, como el de un fence, no se toca.
    var in_indented_code = false;
    var quoted_fence: ?bp.CodeFence = null;
    // La línea anterior fue una nota al pie (`[^1]: …`) o su continuación:
    // lo sangrado que sigue sin blanco es texto de la nota para fx.
    var in_footnote = false;
    // La línea anterior fue una fila con `|` (fuera de código): para fx la
    // tabla sigue mientras sigan las filas.
    var prev_pipe = false;
    var prev_kind: ?LineKind = null;
    // Líneas en blanco que el modelo dejó entre lo anterior y lo que viene:
    // fuera del código se reinserta exactamente una; dentro del código
    // sangrado van todas (son código).
    var pending_blanks: usize = 0;
    var iterator = std.mem.splitScalar(u8, markdown, '\n');
    while (iterator.next()) |line| {
        if (in_fence) {
            try out.appendSlice(alloc, line);
            try out.append(alloc, '\n');
            if (open_fence != null and bp.closesCodeFence(line, open_fence.?)) {
                in_fence = false;
                open_fence = null;
                prev_kind = .fence;
            }
            continue;
        }

        const kind = classify(line);
        if (kind == .blank) {
            if (prev_kind != null) pending_blanks += 1;
            continue;
        }
        // Qué es código sangrado se decide como en el presentador
        // (assistant_presentation.zig handleLine): lo abre una línea sangrada
        // tras un blanco —un ítem de lista sangrado no, salvo `+`— y lo
        // continúa toda línea sangrada. Dentro de él no se inserta ni se
        // colapsa nada.
        const indented = bp.hasIndentedCodePrefix(line);
        const continues_indented = in_indented_code and indented;
        var separated = false;
        if (prev_kind) |previous| {
            if (continues_indented) {
                try out.appendNTimes(alloc, '\n', pending_blanks);
            } else {
                // Un blanco insertado nunca cambia qué bloque es la línea
                // para el presentador:
                // - una línea sangrada (4 espacios o tab) tras un blanco
                //   sería código sangrado: un fence dentro de una lista
                //   mostraría los ``` como texto;
                // - una fila con `|` tras otra sigue la misma tabla;
                // - lo sangrado bajo una nota al pie es texto de la nota.
                const forced = needsBlankBetween(previous, kind, line) and
                    !indented and
                    !(prev_pipe and bp.isPipeLine(line)) and
                    !(in_footnote and bp.footnoteContinuationBody(line) != null);
                separated = pending_blanks > 0 or forced;
                if (separated and !endsWithBlankLine(out.items)) try out.append(alloc, '\n');
            }
        }
        // Continuación de una nota al pie (tab o 2 espacios, sin blanco
        // antes): el presentador la mira antes que el código y los fences.
        const footnote_body = in_footnote and !separated and bp.footnoteContinuationBody(line) != null;
        const after_blank = out.items.len == 0 or endsWithBlankLine(out.items);
        in_indented_code = !footnote_body and
            (continues_indented or (indented and after_blank and !isIndentedListItem(line)));
        const in_quoted_fence = quoted_fence != null;
        if (quoteContent(line)) |content| {
            if (quoted_fence) |open| {
                if (bp.closesCodeFence(content, open)) quoted_fence = null;
            } else if (bp.parseCodeFence(content)) |fence| {
                quoted_fence = fence;
            }
        } else quoted_fence = null;
        const code = footnote_body or in_indented_code or in_quoted_fence or quoted_fence != null;
        if (code) {
            try out.appendSlice(alloc, line);
        } else if (kind == .table) {
            // Sin el blanco final (una fila con espacios o \r al final
            // seguía siendo texto y partía la tabla) y con sus `<br>`
            // marcados para que la tabla los haga renglones de la celda.
            try table_layout.appendMarkingBreaks(alloc, &out, std.mem.trimEnd(u8, line, " \t\r"));
        } else if (bp.isPipeLine(line)) {
            // Fila de una tabla sin bordes (`a | b`), mismos `<br>`. El
            // presentador mira las filas con `|` antes que las citas y los
            // fences: un `>>` al inicio es el texto de la celda (`>>` de
            // shell) y un fence con `|` es una fila, así que no se tocan.
            try table_layout.appendMarkingBreaks(alloc, &out, line);
        } else if (nestedQuoteRun(line)) |run| {
            try out.appendSlice(alloc, line[0..run.start]);
            for (1..run.depth) |_| try out.appendSlice(alloc, "> ");
            try out.append(alloc, '>');
            try out.appendSlice(alloc, line[run.end..]);
        } else {
            try out.appendSlice(alloc, line);
        }
        try out.append(alloc, '\n');
        pending_blanks = 0;
        // El presentador revisa el código sangrado y las filas con `|` ANTES
        // que los fences: esas líneas no abren uno aunque lo parezcan. (No
        // vale `code`: la primera línea fuera de una cita con fence abierto
        // sí puede abrir uno.)
        if (kind == .fence and !in_indented_code and !footnote_body and !bp.isPipeLine(line)) {
            in_fence = true;
            open_fence = bp.parseCodeFence(line);
            prev_kind = .fence;
        } else if (in_indented_code or footnote_body) {
            prev_kind = .other;
        } else {
            prev_kind = kind;
        }
        const footnote_definition = !code and bp.parseFootnoteDefinition(line) != null;
        in_footnote = footnote_body or footnote_definition;
        prev_pipe = !code and !footnote_definition and bp.isPipeLine(line);
    }
    // Un bloque de código sin cerrar consume el resto: no se inventa nada.
    while (out.items.len > 0 and out.items[out.items.len - 1] == '\n' and
        out.items.len >= 2 and out.items[out.items.len - 2] == '\n')
    {
        _ = out.pop();
    }
    return out.toOwnedSlice(alloc);
}

test "espaciado: separa título, lista y párrafo aunque vengan pegados" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dense = "## Características\n- **Tamaño**: 3.474 km.\n- **Gravedad**: 6 veces menor.\n### Datos\nTexto pegado al título.\n";
    const out = try normalize(a, dense);
    try std.testing.expectEqualStrings(
        "## Características\n\n- **Tamaño**: 3.474 km.\n- **Gravedad**: 6 veces menor.\n\n### Datos\n\nTexto pegado al título.\n",
        out,
    );
}

test "espaciado: es idempotente" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dense = "## T\n- uno\n- dos\nparrafo\n";
    const once = try normalize(a, dense);
    const twice = try normalize(a, once);
    try std.testing.expectEqualStrings(once, twice);
}

test "espaciado: no toca el interior de un bloque de código" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const source = "texto\n```\n## no es título\n- no es lista\n\nlinea\n```\ndespues\n";
    const out = try normalize(a, source);
    try std.testing.expect(std.mem.indexOf(u8, out, "## no es título\n- no es lista\n\nlinea") != null);
    // El bloque queda separado del texto por una línea en blanco.
    try std.testing.expect(std.mem.indexOf(u8, out, "texto\n\n```") != null);
}

test "espaciado: colapsa blancos repetidos a UNO" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try normalize(a, "uno\n\n\n\ndos\n");
    // El párrafo sigue separado (la línea en blanco es información del
    // modelo), pero no se repite.
    try std.testing.expectEqualStrings("uno\n\ndos\n", out);
}

test "espaciado: dos párrafos separados NO se pegan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try normalize(a, "Primer párrafo.\n\nSegundo párrafo.\n");
    try std.testing.expectEqualStrings("Primer párrafo.\n\nSegundo párrafo.\n", out);
}

test "espaciado: un párrafo normal no se toca" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try normalize(a, "Hello! How can I help you today?\n");
    try std.testing.expectEqualStrings("Hello! How can I help you today?\n", out);
}

test "espaciado: lista ordenada cuenta como lista" {
    try std.testing.expectEqual(LineKind.list_item, classify("1. primero"));
    try std.testing.expectEqual(LineKind.list_item, classify("- guion"));
    try std.testing.expectEqual(LineKind.heading, classify("### Datos"));
    try std.testing.expectEqual(LineKind.other, classify("texto normal"));
    try std.testing.expectEqual(LineKind.table, classify("| a | b |"));
    try std.testing.expectEqual(LineKind.fence, classify("```zig"));
}

test "espaciado: las tablas son un bloque continuo, separado del texto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try normalize(a, "Texto previo\n| a | b |\n| 1 | 2 |\nTexto siguiente\n");
    try std.testing.expectEqualStrings(
        "Texto previo\n\n| a | b |\n| 1 | 2 |\n\nTexto siguiente\n",
        out,
    );
}
