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
    if (left.len >= 2 and left[0] == '|' and left[left.len - 1] == '|') return .table;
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
    var prev_kind: ?LineKind = null;
    // El modelo dejó (al menos) una línea en blanco entre lo anterior y lo
    // que viene: se recuerda para reinsertarla exactamente una vez.
    var pending_blank = false;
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
            if (prev_kind != null) pending_blank = true;
            continue;
        }
        if (prev_kind) |previous| {
            const separated = pending_blank or needsBlankBetween(previous, kind, line);
            if (separated and !endsWithBlankLine(out.items)) try out.append(alloc, '\n');
        }
        try out.appendSlice(alloc, line);
        try out.append(alloc, '\n');
        pending_blank = false;
        if (kind == .fence) {
            in_fence = true;
            open_fence = bp.parseCodeFence(line);
            prev_kind = .fence;
        } else {
            prev_kind = kind;
        }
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
