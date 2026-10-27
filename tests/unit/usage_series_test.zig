//! CONTRATO unit:usage-series — la serie historica de hit por llamada.
//!
//! El badge del footer y la banda de sesion promedian; `last call` mide solo
//! la ultima peticion. Lo que faltaba era ver la EVOLUCION: cuando empezo a
//! pegar el cache y si se sostuvo. La serie se deriva del historial (cada
//! mensaje facturado trae su `extra`) y es pura: no toca el prefijo, no
//! inventa datos y es determinista byte a byte.
const std = @import("std");
const miniswe = @import("miniswe");
const series = miniswe.tui.usage_series;

fn shown(alloc: std.mem.Allocator, pcts: []const u8, max: usize) ![]const u8 {
    const s = try series.sparkline(alloc, pcts, max);
    return s;
}

test "un glifo por llamada cuando caben todas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\u{2581}\u{2585}\u{2588}", try shown(a, &.{ 0, 50, 100 }, 24));
}

test "los extremos tocan los glifos de borde" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\u{2581}", try shown(a, &.{0}, 24));
    try std.testing.expectEqualStrings("\u{2588}", try shown(a, &.{100}, 24));
}

test "mas muestras que glifos: agrupa en cubetas promediando" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pcts: [30]u8 = undefined;
    for (0..30) |i| pcts[i] = if (i % 2 == 0) 0 else 100;
    const s = try shown(a, &pcts, 10);
    // Cada cubeta son 3 muestras 0/100/0 o 100/0/100 -> media 33 o 67:
    // lo que importa es que la serie ocupa EXACTAMENTE 10 glifos de 3 bytes.
    try std.testing.expectEqual(@as(usize, 30), s.len);
}

test "la ultima cubeta promedia solo sus muestras" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 8 muestras en 4 cubetas de 2: la ultima es [0,100] -> media 50 -> medio glifo.
    const s = try shown(a, &.{ 0, 0, 0, 0, 0, 0, 0, 100 }, 4);
    try std.testing.expectEqual(@as(usize, 4), s.len / 3);
    try std.testing.expectEqualStrings("\u{2585}", s[s.len - 3 ..]);
}

test "determinista: misma entrada, mismos bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try shown(a, &.{ 0, 10, 40, 90, 100 }, 24);
    const two = try shown(a, &.{ 0, 10, 40, 90, 100 }, 24);
    try std.testing.expectEqualStrings(one, two);
}

test "sin muestras la serie es vacia, no una banda inventada" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", try shown(a, &.{}, 24));
}

test "porcentajes fuera de rango se clampean al glifo de borde" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\u{2588}", try shown(a, &.{200}, 24));
}

test "una serie constante no cambia de glifo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try shown(a, &.{ 50, 50, 50, 50 }, 24);
    try std.testing.expectEqual(@as(usize, 12), s.len);
    var i: usize = 3;
    while (i < s.len) : (i += 3) try std.testing.expectEqualStrings(s[0..3], s[i .. i + 3]);
}
