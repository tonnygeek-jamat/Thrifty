//! Índice y búsqueda del picker `@`.
//!
//! Dos problemas del índice anterior:
//!
//! 1. Se construía UNA vez al arrancar: un archivo creado durante la sesión no
//!    aparecía nunca en el picker.
//! 2. Cada tecla hacía DOS pasadas completas sobre todas las rutas y corría
//!    `indexOfIgnoreCase` por ruta. Con 4000 archivos eso es trabajo de más por
//!    pulsación, y sin cachear las minúsculas.
//!
//! Aquí: las formas en minúsculas se calculan una vez por entrada, la búsqueda
//! es una sola pasada, y el ranking va por escalones — prefijo del basename,
//! basename, ruta, y por último subsecuencia (difusa) — para que escribir
//! `appz` encuentre `src/miniswe/tui/app.zig`.
const std = @import("std");

pub const Entry = struct {
    /// Ruta tal cual se inserta en el composer (dueña: el allocator del índice).
    path: []u8,
    /// Formas en minúsculas precalculadas: sin esto cada tecla re-lowercasea.
    lower_path: []u8,
    lower_base: []u8,
    /// Máscara de presencia de caracteres ASCII (64 bits) sobre `lower_path`
    /// para descartar en 1 ciclo entradas que ni siquiera contienen las letras
    /// de la consulta.
    char_mask: u64 = 0,
};

fn asciiCharBit(byte: u8) u64 {
    return switch (byte) {
        'a'...'z' => @as(u64, 1) << @intCast(byte - 'a'),
        '0'...'9' => @as(u64, 1) << @intCast(26 + (byte - '0')),
        '/' => @as(u64, 1) << 36,
        '.' => @as(u64, 1) << 37,
        '_' => @as(u64, 1) << 38,
        '-' => @as(u64, 1) << 39,
        else => @as(u64, 1) << @intCast(40 + (byte % 24)),
    };
}

pub fn computeCharMask(lower_text: []const u8) u64 {
    var mask: u64 = 0;
    for (lower_text) |b| mask |= asciiCharBit(b);
    return mask;
}

pub const Hit = struct {
    path: []const u8,
    /// 0 = prefijo del basename, 1 = basename, 2 = ruta, 3 = subsecuencia.
    rank: u8,
};

/// Resultado acotado; el caller no libera cada hit, sólo la lista.
pub const Results = struct {
    items: []Hit = &.{},
    /// Hubo más coincidencias de las devueltas.
    truncated: bool = false,
};

pub const max_result_limit: usize = 200;

pub const Index = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// Sube en cada reconstrucción; 0 = nunca construido.
    generation: u64 = 0,
    /// Instante (ms) de la última construcción, para el refresco perezoso.
    built_ms: i64 = 0,
    /// El walk tocó el tope de archivos y dejó cosas fuera.
    truncated: bool = false,

    pub fn deinit(self: *Index, alloc: std.mem.Allocator) void {
        for (self.entries.items) |entry| {
            alloc.free(entry.path);
            alloc.free(entry.lower_path);
            alloc.free(entry.lower_base);
        }
        self.entries.deinit(alloc);
        self.* = .{};
    }

    pub fn len(self: *const Index) usize {
        return self.entries.items.len;
    }

    pub fn ready(self: *const Index) bool {
        return self.generation > 0;
    }

    pub fn clear(self: *Index, alloc: std.mem.Allocator) void {
        for (self.entries.items) |entry| {
            alloc.free(entry.path);
            alloc.free(entry.lower_path);
            alloc.free(entry.lower_base);
        }
        self.entries.clearRetainingCapacity();
        self.truncated = false;
    }

    /// Añade una ruta. `path` se copia; el caller conserva el suyo.
    pub fn append(self: *Index, alloc: std.mem.Allocator, path: []const u8) !void {
        const owned = try alloc.dupe(u8, path);
        errdefer alloc.free(owned);
        const lower_path = try lowerDupe(alloc, owned);
        errdefer alloc.free(lower_path);
        const base = std.fs.path.basename(owned);
        const lower_base = try lowerDupe(alloc, base);
        errdefer alloc.free(lower_base);
        try self.entries.append(alloc, .{
            .path = owned,
            .lower_path = lower_path,
            .lower_base = lower_base,
            .char_mask = computeCharMask(lower_path),
        });
    }

    pub fn markBuilt(self: *Index, now_ms: i64, truncated: bool) void {
        self.generation += 1;
        self.built_ms = now_ms;
        self.truncated = truncated;
    }
};

fn lowerDupe(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, text.len);
    for (text, 0..) |byte, index| out[index] = std.ascii.toLower(byte);
    return out;
}

/// ¿`needle` aparece como subsecuencia en `haystack`? Ambos en minúsculas.
pub fn isSubsequence(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var needle_index: usize = 0;
    for (haystack) |byte| {
        if (byte == needle[needle_index]) {
            needle_index += 1;
            if (needle_index == needle.len) return true;
        }
    }
    return false;
}

fn containsLower(haystack_lower: []const u8, needle_lower: []const u8) bool {
    if (needle_lower.len == 0) return true;
    return std.mem.indexOf(u8, haystack_lower, needle_lower) != null;
}

/// Una sola pasada. Escalones en orden: prefijo del basename, basename, ruta y
/// subsecuencia. Se corta al llenar el límite de TODOS los escalones útiles.
pub fn search(
    alloc: std.mem.Allocator,
    index: *const Index,
    query: []const u8,
    limit: usize,
) !Results {
    const capped = @min(if (limit == 0) max_result_limit else limit, max_result_limit);
    if (query.len == 0) {
        const out = try alloc.alloc(Hit, @min(capped, index.entries.items.len));
        for (index.entries.items[0..out.len], 0..) |entry, position| {
            out[position] = .{ .path = entry.path, .rank = 0 };
        }
        return .{ .items = out, .truncated = index.entries.items.len > out.len };
    }

    const lower_query = try lowerDupe(alloc, query);
    defer alloc.free(lower_query);
    const query_mask = computeCharMask(lower_query);

    var buckets: [4]std.ArrayList(Hit) = .{
        .empty, .empty, .empty, .empty,
    };
    defer for (&buckets) |*bucket| bucket.deinit(alloc);

    var total: usize = 0;
    for (index.entries.items) |entry| {
        if ((entry.char_mask & query_mask) != query_mask) continue;
        const rank: u8 = if (std.mem.startsWith(u8, entry.lower_base, lower_query))
            0
        else if (containsLower(entry.lower_base, lower_query))
            1
        else if (containsLower(entry.lower_path, lower_query))
            2
        else if (isSubsequence(entry.lower_path, lower_query))
            3
        else
            continue;
        if (buckets[rank].items.len < capped) {
            try buckets[rank].append(alloc, .{ .path = entry.path, .rank = rank });
            total += 1;
        }
        // Con los tres escalones altos llenos no hace falta seguir buscando
        // subsecuencias: ya no cabría ninguna en el resultado.
        if (buckets[0].items.len >= capped and buckets[1].items.len >= capped and buckets[2].items.len >= capped) break;
    }

    const out = try alloc.alloc(Hit, @min(total, capped));
    var written: usize = 0;
    for (buckets) |bucket| {
        for (bucket.items) |hit| {
            if (written >= out.len) break;
            out[written] = hit;
            written += 1;
        }
    }
    return .{ .items = out, .truncated = total >= capped and written >= out.len and out.len < index.entries.items.len };
}

test "búsqueda: prefijo del basename gana a la ruta y a la subsecuencia" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = Index{};
    defer index.deinit(a);
    try index.append(a, "src/miniswe/tui/app.zig");
    try index.append(a, "src/app_config.zig");
    try index.append(a, "app/docs/notes.md");

    const found = try search(a, &index, "app", 10);
    try std.testing.expectEqual(@as(usize, 3), found.items.len);
    // `app.zig` y `app_config.zig` empiezan por "app" en el basename.
    try std.testing.expectEqual(@as(u8, 0), found.items[0].rank);
    try std.testing.expectEqualStrings("src/miniswe/tui/app.zig", found.items[0].path);
    try std.testing.expectEqual(@as(u8, 0), found.items[1].rank);
    // `aperitivo.md` sólo coincide por ruta.
    try std.testing.expectEqual(@as(u8, 2), found.items[2].rank);
}

test "búsqueda: la subsecuencia encuentra rutas partidas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = Index{};
    defer index.deinit(a);
    try index.append(a, "src/miniswe/tui/app.zig");
    const found = try search(a, &index, "appz", 10);
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expectEqual(@as(u8, 3), found.items[0].rank);
}

test "búsqueda: respeta el límite y marca truncado" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = Index{};
    defer index.deinit(a);
    var buffer: [32]u8 = undefined;
    var position: usize = 0;
    while (position < 10) : (position += 1) {
        try index.append(a, try std.fmt.bufPrint(&buffer, "file_{d}.zig", .{position}));
    }
    const found = try search(a, &index, "file", 3);
    try std.testing.expectEqual(@as(usize, 3), found.items.len);
    try std.testing.expect(found.truncated);
}

test "búsqueda: consulta vacía devuelve el índice en orden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = Index{};
    defer index.deinit(a);
    try index.append(a, "uno.zig");
    try index.append(a, "dos.zig");
    const found = try search(a, &index, "", 10);
    try std.testing.expectEqual(@as(usize, 2), found.items.len);
    try std.testing.expectEqualStrings("uno.zig", found.items[0].path);
}

test "búsqueda: sin coincidencias no devuelve nada" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = Index{};
    defer index.deinit(a);
    try index.append(a, "uno.zig");
    const found = try search(a, &index, "zzzz", 10);
    try std.testing.expectEqual(@as(usize, 0), found.items.len);
    try std.testing.expect(!found.truncated);
}

test "búsqueda: ignora mayúsculas del usuario y del disco" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var index = Index{};
    defer index.deinit(a);
    try index.append(a, "Docs/README.md");
    const found = try search(a, &index, "readme", 10);
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
}
