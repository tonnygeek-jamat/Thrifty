//! Serie historica del hit de cache por llamada facturada.
//!
//! El footer promedia la sesion y `/usage` ya publica la ultima llamada; esta
//! serie responde la tercera pregunta: cuando empezo a pegar el cache y si se
//! sostuvo. Es puro dibujo: no consulta al modelo, no toca el prefijo y es
//! determinista byte a byte (misma entrada -> mismos glifos).
const std = @import("std");

/// Muestras que caben sin agrupar. Con mas llamadas se agrupa en cubetas.
pub const max_samples_default: usize = 24;

/// Glifos de un octavo (U+2581..U+2588): el nivel 0 nunca es un espacio,
/// asi una serie de ceros se ve como ceros y no como un hueco.
const glyphs = [_][]const u8{
    "\u{2581}", "\u{2582}", "\u{2583}", "\u{2584}",
    "\u{2585}", "\u{2586}", "\u{2587}", "\u{2588}",
};

/// Nivel 0..7 de un porcentaje, redondeado al octavo mas cercano.
/// Fuera de rango se clampea: 200% no inventa un glifo nuevo.
pub fn level(pct: u8) u3 {
    const clamped: u16 = @min(@as(u16, pct), 100);
    return @intCast((clamped * 7 + 50) / 100);
}

/// Glifo del nivel dado.
pub fn glyph(lvl: u3) []const u8 {
    return glyphs[lvl];
}

/// Serie en glifos. Con mas muestras que `max_samples` agrupa en cubetas
/// contiguas del mismo tamano y promedia el porcentaje de cada una.
/// Sin muestras devuelve la cadena vacia: una serie sobre nada no se dibuja.
pub fn sparkline(alloc: std.mem.Allocator, pcts: []const u8, max_samples: usize) ![]const u8 {
    if (pcts.len == 0) return "";
    const buckets = if (max_samples == 0 or max_samples >= pcts.len) pcts.len else max_samples;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(alloc, buckets * 3);
    var i: usize = 0;
    while (i < buckets) : (i += 1) {
        const start = i * pcts.len / buckets;
        const end = (i + 1) * pcts.len / buckets;
        const width = end - start;
        var sum: u64 = 0;
        for (pcts[start..end]) |p| sum += p;
        const mean: u8 = @intCast((sum + width / 2) / width);
        try out.appendSlice(alloc, glyph(level(mean)));
    }
    return out.items;
}

/// Una llamada de la serie con su peso: lo cacheado y la entrada total.
pub const Sample = struct {
    cached: u64,
    total: u64,
};

/// Como `sparkline`, pero cada cubeta promedia ponderando por tokens: una
/// llamada de 2k al 0% ya no tapa a una de 200k al 99%
/// (PLAN_PARIDAD_CACHE_DSH T11). Con una muestra por glifo es idéntica a
/// `sparkline` sobre los porcentajes enteros de cada llamada.
pub fn sparklineWeighted(alloc: std.mem.Allocator, samples: []const Sample, max_samples: usize) ![]const u8 {
    if (samples.len == 0) return "";
    const buckets = if (max_samples == 0 or max_samples >= samples.len) samples.len else max_samples;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(alloc, buckets * 3);
    var i: usize = 0;
    while (i < buckets) : (i += 1) {
        const start = i * samples.len / buckets;
        const end = (i + 1) * samples.len / buckets;
        var cached: u128 = 0;
        var total: u128 = 0;
        for (samples[start..end]) |s| {
            cached += @min(s.cached, s.total);
            total += s.total;
        }
        const mean: u8 = if (total == 0) 0 else blk: {
            if (cached >= total) break :blk 100;
            const units = (2 * cached * 100 + total) / (2 * total);
            break :blk @intCast(@min(units, 99));
        };
        try out.appendSlice(alloc, glyph(level(mean)));
    }
    return out.items;
}
