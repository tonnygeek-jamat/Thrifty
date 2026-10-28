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

// ---------------------------------------------------------------------------
// Preflight: o funciona o no se arranca. Sin modo degradado.
// ---------------------------------------------------------------------------

test "codegraph: se reconoce inactivo, sin inicializar y listo" {
    try std.testing.expectEqual(grepy.CodegraphState.inactive, grepy.parseCodegraphStatus(
        "●  CodeGraph is inactive for this workspace — searches will return nothing. Use your own file tools here.",
    ));
    try std.testing.expectEqual(grepy.CodegraphState.not_initialized, grepy.parseCodegraphStatus(
        "ℹ Project: /tmp/x\n⚠ Not initialized\nℹ Run \"codegraph init\" to initialize",
    ));
    try std.testing.expectEqual(grepy.CodegraphState.ready, grepy.parseCodegraphStatus(
        "Index Statistics:\n  Files:     42\n  Nodes: 100\n  Edges: 87",
    ));
    // Sin ninguna marca reconocible no se asume nada: desconocido.
    try std.testing.expectEqual(grepy.CodegraphState.unknown, grepy.parseCodegraphStatus(""));
}

test "codegraph: el conteo de archivos decide si sirve" {
    try std.testing.expectEqual(@as(?u64, 0), grepy.parseFileCount("  Files:     0"));
    try std.testing.expectEqual(@as(?u64, 353), grepy.parseFileCount("Files: 353"));
    try std.testing.expectEqual(@as(?u64, null), grepy.parseFileCount("sin numeros"));
}

test "codegraph: los simbolos se cuentan, con separador de miles" {
    try std.testing.expectEqual(@as(?u64, 0), grepy.parseNodeCount("  Files:     8\n  Nodes:     0\n"));
    try std.testing.expectEqual(@as(?u64, 785), grepy.parseNodeCount("  Nodes:     785\n  Edges:     1,889"));
    try std.testing.expectEqual(@as(?u64, 12345), grepy.parseNodeCount("Nodes: 12,345"));
    try std.testing.expectEqual(@as(?u64, null), grepy.parseNodeCount("Files: 3"));
}

test "veredicto: archivos sin simbolos (solo YAML en un repo Zig) no pasa" {
    // Caso real: codegraph init en Thrifty indexa 8 .yaml y 0 nodos.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .ready, .files = 8, .nodes = 0, .zg_indexed = true, .rg_present = true, .zg_present = true, .codegraph_present = true }) == .codegraph_inactive);
}

test "veredicto: solo ready con archivos y zg indexado pasa" {
    try std.testing.expect(grepy.verdict(.{ .codegraph = .ready, .files = 353, .nodes = 100, .zg_indexed = true, .rg_present = true, .zg_present = true, .codegraph_present = true }) == .ok);
    // Inactivo: no pasa, aunque exista el binario.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .inactive, .files = 0, .nodes = 0, .zg_indexed = true, .rg_present = true, .zg_present = true, .codegraph_present = true }) == .codegraph_inactive);
    // Ready pero cero archivos: tampoco.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .ready, .files = 0, .nodes = 0, .zg_indexed = true, .rg_present = true, .zg_present = true, .codegraph_present = true }) == .codegraph_inactive);
    // Sin indice de zg: no pasa.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .ready, .files = 10, .nodes = 100, .zg_indexed = false, .rg_present = true, .zg_present = true, .codegraph_present = true }) == .zg_not_indexed);
    // Sin binario: no pasa.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .ready, .files = 10, .nodes = 100, .zg_indexed = true, .rg_present = true, .zg_present = false, .codegraph_present = true }) == .zg_missing);
}

test "veredicto: sin inicializar se construye, sin gramatica es definitivo" {
    // Repo nunca indexado (p. ej. Rust/TS recien clonado): codegraph dice
    // "Not initialized" y no hay linea Files. NO es lenguaje no soportado.
    const fresh: grepy.Facts = .{ .codegraph = .not_initialized, .files = 0, .nodes = 0, .zg_indexed = false, .rg_present = true, .zg_present = true, .codegraph_present = true };
    try std.testing.expect(grepy.verdict(fresh) == .codegraph_not_indexed);
    try std.testing.expect(grepy.needsBuild(grepy.verdict(fresh)));
    // El grafo ya existe pero falta zg: tambien se construye.
    try std.testing.expect(grepy.needsBuild(.zg_not_indexed));
    // Inactivo o cero archivos tras indexar: definitivo, no se reintenta.
    try std.testing.expect(!grepy.needsBuild(.codegraph_inactive));
    try std.testing.expect(!grepy.needsBuild(.codegraph_missing));
    try std.testing.expect(!grepy.needsBuild(.ok));
    // Sin binario manda sobre el estado: primero se instala.
    try std.testing.expect(grepy.verdict(.{ .codegraph = .not_initialized, .files = 0, .nodes = 0, .zg_indexed = false, .rg_present = true, .zg_present = true, .codegraph_present = false }) == .codegraph_missing);
}

test "mini.yaml trae el bloque de Grepy, sin variables de plantilla" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try miniswe.config.getConfigFromSpec(a, "mini", null);
    const agent = try miniswe.agents.default.AgentConfig.fromValue(a, full.object.get("agent").?);
    const block = agent.search_template orelse return error.TestExpectedSearchTemplate;
    // El veto y los cuatro modos son el contrato visible del bloque.
    try std.testing.expect(std.mem.indexOf(u8, block, "ONLY way to search") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "forbidden in bash") != null);
    for ([_][]const u8{ "exact", "concept", "graph", "auto" }) |mode| {
        try std.testing.expect(std.mem.indexOf(u8, block, mode) != null);
    }
    // Sin variables: el prefijo del cache tiene que quedar estable.
    try std.testing.expect(std.mem.indexOf(u8, block, "{{") == null);
}
