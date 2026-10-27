//! CONTRATO unit:grepy — construccion de comandos del buscador unificado.
//!
//! Modulo PURO: convierte los argumentos validados de Grepy en el comando
//! de shell que ejecuta el environment. Nada de interpolacion cruda: cada
//! valor del modelo se cita, asi que un query con comillas o con $(...) es
//! inerte (mismo espiritu que el `--` de DSH frente a patrones hostiles).
const std = @import("std");
const miniswe = @import("miniswe");
const grepy = miniswe.grepy;

fn cmd(alloc: std.mem.Allocator, a: grepy.Args) ![]const u8 {
    return grepy.buildCommand(alloc, a);
}

test "mode: solo exact, concept, graph y auto" {
    try std.testing.expect(grepy.parseMode("exact") != null);
    try std.testing.expect(grepy.parseMode("concept") != null);
    try std.testing.expect(grepy.parseMode("graph") != null);
    try std.testing.expect(grepy.parseMode("auto") != null);
    try std.testing.expect(grepy.parseMode("gr") == null);
    try std.testing.expect(grepy.parseMode("rg") == null);
}

test "exact usa ripgrep con -n y el patron citado" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try cmd(a, .{ .query = "usageOf", .mode = .exact, .path = "src" });
    try std.testing.expect(std.mem.indexOf(u8, out, "rg -n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "'usageOf'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "'src'") != null);
}

test "exact: cada flag mapea a su bandera de rg" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try cmd(a, .{ .query = "x", .mode = .exact, .ignore_case = true, .word = true, .fixed = true, .context = 3, .file_type = "zig" });
    for ([_][]const u8{ "-i", "-w", "-F", "-C 3", "-t 'zig'" }) |flag| {
        try std.testing.expect(std.mem.indexOf(u8, c, flag) != null);
    }
}

test "exact: count, files y only_match son excluyentes con -n" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try cmd(a, .{ .query = "x", .mode = .exact, .count = true });
    try std.testing.expect(std.mem.indexOf(u8, c, "-c") != null);
    const f = try cmd(a, .{ .query = "x", .mode = .exact, .files = true });
    try std.testing.expect(std.mem.indexOf(u8, f, "-l") != null);
    const o = try cmd(a, .{ .query = "x", .mode = .exact, .only_match = true });
    try std.testing.expect(std.mem.indexOf(u8, o, "-o") != null);
}

test "un query hostil queda citado e inerte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try cmd(a, .{ .query = "'; rm -rf / #$(whoami)", .mode = .exact });
    try std.testing.expect(std.mem.indexOf(u8, c, "'\\''") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "$(whoami)") != null);
}

test "concept llama a zg y graph a codegraph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zg = try cmd(a, .{ .query = "where the cache split is computed", .mode = .concept });
    try std.testing.expect(std.mem.startsWith(u8, zg, "zg query "));
    const cg = try cmd(a, .{ .query = "summarizeWithModel", .mode = .graph, .graph_op = .impact });
    try std.testing.expect(std.mem.startsWith(u8, cg, "codegraph impact "));
}

test "query vacio y modo desconocido son errores de argumento" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidArgs, cmd(a, .{ .query = "", .mode = .exact }));
    try std.testing.expectError(error.InvalidMode, cmd(a, .{ .query = "x", .mode = .unknown }));
}
