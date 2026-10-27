//! CONTRATO unit:búsqueda — dos superficies que el usuario toca a diario:
//!
//! - `@` (índice de archivos): ranking por escalones y subsecuencia.
//! - `/records`: búsqueda en la evidencia de la última compactación.
const std = @import("std");
const testing = std.testing;
const tui = @import("miniswe").tui;
const file_search = tui.file_search;
const records = tui.compaction.records;

test "@: el prefijo del basename gana a la ruta y a la subsecuencia" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = file_search.Index{};
    defer index.deinit(a);
    try index.append(a, "src/miniswe/tui/app.zig");
    try index.append(a, "src/app_config.zig");
    try index.append(a, "docs/app/notas.md");

    const found = try file_search.search(a, &index, "app", 10);
    try testing.expectEqual(@as(usize, 3), found.items.len);
    try testing.expectEqual(@as(u8, 0), found.items[0].rank);
    try testing.expectEqualStrings("src/miniswe/tui/app.zig", found.items[0].path);
    try testing.expectEqual(@as(u8, 2), found.items[2].rank);
}

test "@: la subsecuencia encuentra rutas partidas (appz → app.zig)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = file_search.Index{};
    defer index.deinit(a);
    try index.append(a, "src/miniswe/tui/app.zig");
    const found = try file_search.search(a, &index, "appz", 10);
    try testing.expectEqual(@as(usize, 1), found.items.len);
    try testing.expectEqual(@as(u8, 3), found.items[0].rank);
}

test "@: respeta el límite y lo declara" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = file_search.Index{};
    defer index.deinit(a);
    var buf: [32]u8 = undefined;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        try index.append(a, try std.fmt.bufPrint(&buf, "f{d}.zig", .{i}));
    }
    const found = try file_search.search(a, &index, "f", 2);
    try testing.expectEqual(@as(usize, 2), found.items.len);
    try testing.expect(found.truncated);
}

test "@: el índice se puede reconstruir y cuenta generaciones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = file_search.Index{};
    defer index.deinit(a);
    try testing.expect(!index.ready());
    try index.append(a, "uno.zig");
    index.markBuilt(1000, false);
    try testing.expect(index.ready());
    try testing.expectEqual(@as(u64, 1), index.generation);
    index.clear(a);
    try testing.expectEqual(@as(usize, 0), index.len());
    try index.append(a, "dos.zig");
    index.markBuilt(2000, false);
    try testing.expectEqual(@as(u64, 2), index.generation);
}

test "/records: busca por texto y por handle" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ledger = "M1 U: arregla el footer\nT1 bash {\"command\":\"ls\"}\n  -> salida\nM2 U: revisa el cache";
    const by_handle = try records.search(a, ledger, "T1", 10);
    try testing.expectEqual(@as(usize, 1), by_handle.lines.len);
    const by_text = try records.search(a, ledger, "cache", 10);
    try testing.expectEqual(@as(usize, 1), by_text.lines.len);
    try testing.expect(std.mem.indexOf(u8, by_text.lines[0], "M2") != null);
}

test "/records: consulta vacía lista y declara truncado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const match = try records.search(a, "M1 U: a\nT1 bash b\n", "", 1);
    try testing.expectEqual(@as(usize, 1), match.lines.len);
    try testing.expect(match.truncated);
}

test "/records: sin coincidencias no inventa líneas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const match = try records.search(a, "M1 U: a\n", "zzz", 10);
    try testing.expectEqual(@as(usize, 0), match.lines.len);
    try testing.expectEqual(@as(usize, 1), match.total);
}

test "/records: el resumen clasifica por tipo de línea" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const summary = try records.summarize(a, "M1 U: uno\nA: respuesta\nT1 bash ls\n  -> salida\nM2 U: dos\n");
    try testing.expect(std.mem.indexOf(u8, summary, "2 turnos") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "1 tool calls") != null);
}
