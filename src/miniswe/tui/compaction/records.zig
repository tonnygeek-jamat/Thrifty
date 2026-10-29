//! Búsqueda sobre la evidencia de la última compactación (handles M/T).
//!
//! `state.records` guarda el ledger renderizado de la pasada: una línea por
//! turno (`M1 U: …`), por tool call (`T3 bash …`) y por resultado. `/records`
//! busca ahí para responder "¿qué se resumió?" sin releer la conversación.
const std = @import("std");

pub const max_lines_default: usize = 20;

fn lineIterator(text: []const u8) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, text, '\n');
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        var matched = true;
        for (needle, 0..) |ch, offset| {
            if (std.ascii.toLower(haystack[start + offset]) != std.ascii.toLower(ch)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

pub const Match = struct {
    lines: []const []const u8 = &.{},
    /// Líneas totales del ledger.
    total: usize = 0,
    truncated: bool = false,
};

/// Líneas del ledger que contienen `query` (sin distinguir mayúsculas).
pub fn search(
    alloc: std.mem.Allocator,
    records: []const u8,
    query: []const u8,
    limit: usize,
) !Match {
    const capped = if (limit == 0) max_lines_default else limit;
    var matches: std.ArrayList([]const u8) = .empty;
    errdefer matches.deinit(alloc);
    var total: usize = 0;
    var matching_count: usize = 0;
    var iterator = lineIterator(records);
    while (iterator.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        total += 1;
        if (!containsIgnoreCase(trimmed, query)) continue;
        matching_count += 1;
        if (matches.items.len < capped) try matches.append(alloc, trimmed);
    }
    // `toOwnedSlice` vacía la lista: la cuenta hay que tomarla ANTES o el flag
    // de truncado se queda siempre en falso.
    const written = matches.items.len;
    return .{
        .lines = try matches.toOwnedSlice(alloc),
        .total = total,
        .truncated = matching_count > written,
    };
}

/// Recuento por clase de handle: `3 turnos, 5 tool calls`.
pub fn summarize(alloc: std.mem.Allocator, records: []const u8) ![]const u8 {
    var turns: usize = 0;
    var calls: usize = 0;
    var replies: usize = 0;
    var results: usize = 0;
    var iterator = lineIterator(records);
    while (iterator.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (std.mem.startsWith(u8, trimmed, "M")) {
            turns += 1;
        } else if (std.mem.startsWith(u8, trimmed, "T")) {
            calls += 1;
        } else if (std.mem.startsWith(u8, trimmed, "A:")) {
            replies += 1;
        } else if (std.mem.startsWith(u8, trimmed, "->")) {
            results += 1;
        }
    }
    return std.fmt.allocPrint(
        alloc,
        "{d} turnos · {d} tool calls · {d} respuestas · {d} salidas",
        .{ turns, calls, replies, results },
    );
}

test "records: busca líneas por texto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ledger = "M1 U: arregla el footer\nT1 bash {\"command\":\"ls\"}\n  -> salida\nM2 U: revisa el cache";
    const match = try search(a, ledger, "cache", 10);
    try std.testing.expectEqual(@as(usize, 1), match.lines.len);
    try std.testing.expect(std.mem.indexOf(u8, match.lines[0], "M2") != null);
    try std.testing.expectEqual(@as(usize, 4), match.total);
}

test "records: consulta vacía devuelve las primeras líneas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const match = try search(a, "M1 U: a\nT1 bash b\n", "", 1);
    try std.testing.expectEqual(@as(usize, 1), match.lines.len);
    try std.testing.expect(match.truncated);
}

test "records: sin coincidencias no hay líneas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const match = try search(a, "M1 U: a\n", "zzz", 10);
    try std.testing.expectEqual(@as(usize, 0), match.lines.len);
    try std.testing.expectEqual(@as(usize, 1), match.total);
}

test "records: el resumen cuenta por clase de handle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "M1 U: uno\nA: respuesta\nT1 bash ls\n  -> salida\nM2 U: dos\n";
    const summary = try summarize(a, text);
    try std.testing.expect(std.mem.indexOf(u8, summary, "2 turnos") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "1 tool calls") != null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "1 respuestas") != null);
}
