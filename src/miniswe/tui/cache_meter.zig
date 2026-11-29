//! Medidor de cache de la TUI, portado del de DSH (PLAN_PARIDAD_CACHE_DSH §7
//! fase B). Funciones puras: no consultan al modelo ni tocan el prefijo.
//!
//! - `hitPercentText` es `formatCacheHitPercent` de DSH
//!   (`ui-chat/src/client/chat/token-format.ts:59-98`): half-up, un hit
//!   parcial nunca se publica como 100, decimales solo cuando el entero
//!   llegaría a 100 y null sin entrada. Un solo formateador para el badge,
//!   `/usage` y la línea del turno: antes el badge truncaba y `/usage`
//!   redondeaba, y 788 de 2 579 lecturas reales decían 100% sin serlo.
//! - `coldCalls` señala las llamadas que pagaron casi todo su prompt y el
//!   motivo probable (en `knbh6yfv` cuatro llamadas eran el 67.6% del
//!   uncached y la serie no las mostraba).
//! - `effortChangeBreaksCache` usa las particiones medidas en vivo en z.ai.
const std = @import("std");

pub const Decimals = enum { whole, tenths };

/// Porcentaje de hit redondeado half-up a `scale` unidades por 100%:
/// `round(cached * scale / total)` con empate hacia arriba. u128 deja el
/// cálculo en rango con contadores saturados.
fn roundedUnits(cached: u64, total: u64, scale: u128) u128 {
    const c: u128 = cached;
    const t: u128 = total;
    return (2 * c * scale + t) / (2 * t);
}

/// Texto del porcentaje de hit SIN el signo `%`: "75", "99.6", "99.97",
/// "100". null si no hubo entrada (una tasa sobre nada es desconocida, no 0).
/// `cached` mayor que `total` (proveedor que itemiza el cache sin total) se
/// publica como 100.
pub fn hitPercentText(buf: []u8, cached: u64, total: u64, decimals: Decimals) ?[]const u8 {
    if (total == 0) return null;
    if (cached >= total) return std.fmt.bufPrint(buf, "100", .{}) catch null;
    const scale: u128 = if (decimals == .whole) 100 else 1000;
    const units = roundedUnits(cached, total, scale);
    if (units < scale) {
        if (decimals == .whole) return std.fmt.bufPrint(buf, "{d}", .{units}) catch null;
        const whole = units / 10;
        const tenths = units % 10;
        if (tenths == 0) return std.fmt.bufPrint(buf, "{d}", .{whole}) catch null;
        return std.fmt.bufPrint(buf, "{d}.{d}", .{ whole, tenths }) catch null;
    }
    // El redondeo llegaría a 100 con un hit parcial: se buscan los decimales
    // que distinguen la pérdida (DSH: `99.` + nueves + el último dígito).
    const missed: u128 = @as(u128, total) - cached;
    var places: usize = 1;
    var scaled_double_gap: u128 = missed * 200;
    const tens: u128 = @as(u128, total) / 10;
    while (scaled_double_gap <= tens) {
        scaled_double_gap *= 10;
        places += 1;
    }
    const ones: u128 = @as(u128, total) % 10;
    var rounded_loss: u128 = 5;
    var loss: u128 = 1;
    while (loss < 5) : (loss += 1) {
        const factor = loss * 2 + 1;
        const threshold = factor * tens + (factor * ones) / 10;
        if (scaled_double_gap <= threshold) {
            rounded_loss = loss;
            break;
        }
    }
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("99.") catch return null;
    w.splatByteAll('9', places - 1) catch return null;
    w.print("{d}", .{10 - rounded_loss}) catch return null;
    return w.buffered();
}

/// Entero de la tasa para series y contratos: half-up, y un hit parcial
/// queda en 99 (nunca 100). null sin entrada.
pub fn hitPercentWhole(cached: u64, total: u64) ?u8 {
    if (total == 0) return null;
    if (cached >= total) return 100;
    const units = roundedUnits(cached, total, 100);
    return @intCast(@min(units, 99));
}

/// Una llamada facturada vista por el medidor.
pub const Call = struct {
    prompt: u64 = 0,
    cached: u64 = 0,
    /// Entrada que el proveedor no sirvió del cache (incluye escrituras).
    uncached: ?u64 = null,
    /// Segundos epoch de la respuesta; null si el registro no lo trae.
    timestamp: ?f64 = null,
    model: []const u8 = "",
    effort: []const u8 = "",
    /// La llamada sigue a una compactación (el prefijo se reescribió a
    /// propósito).
    after_compaction: bool = false,
    /// Llamada auxiliar (resumen de compactación).
    summary: bool = false,

    pub fn missed(self: Call) u64 {
        return self.uncached orelse (self.prompt -| self.cached);
    }
};

pub const ColdReason = enum {
    /// Primera llamada de la sesión: no había nada que reusar.
    cold_start,
    /// Idle largo antes de la llamada: el proveedor desalojó el prefijo.
    expired,
    model_change,
    effort_change,
    /// La compactación reescribió el prefijo a propósito.
    compaction,
    /// Poco idle y la misma config: el proveedor no sirvió el cache.
    provider,
    /// Sin timestamp no se puede separar expiración de falla del proveedor.
    unknown_gap,
};

pub fn reasonLabel(reason: ColdReason) []const u8 {
    return switch (reason) {
        .cold_start => "arranque en frío",
        .expired => "expirado",
        .model_change => "cambio de modelo",
        .effort_change => "cambio de effort",
        .compaction => "compactación",
        .provider => "proveedor",
        .unknown_gap => "sin timestamp",
    };
}

pub const Cold = struct {
    /// Posición de la llamada en la sesión (0 = la primera).
    index: usize,
    call: Call,
    /// Segundos desde la llamada anterior; null si alguna no trae timestamp.
    idle_s: ?f64,
    reason: ColdReason,
};

pub const ColdOptions = struct {
    /// Prompts menores no se listan: su miss pesa poco en la cuenta.
    min_prompt: u64 = 10_000,
    /// Proporción mínima del prompt pagada sin cache (en %).
    min_miss_pct: u64 = 50,
    /// Idle a partir del cual el miss se atribuye a la expiración. En z.ai
    /// los hits llegan hasta ~989 s y casi todo se pierde desde ~1 225 s;
    /// 15 min es la regla práctica del análisis.
    expiry_s: f64 = 900,
};

/// Llamadas frías en orden cronológico, con el motivo probable.
pub fn coldCalls(alloc: std.mem.Allocator, calls: []const Call, opts: ColdOptions) ![]Cold {
    var out: std.ArrayList(Cold) = .empty;
    errdefer out.deinit(alloc);
    for (calls, 0..) |call, i| {
        if (call.prompt < opts.min_prompt) continue;
        const miss = call.missed();
        if (@as(u128, miss) * 100 <= @as(u128, call.prompt) * opts.min_miss_pct) continue;
        var idle: ?f64 = null;
        const reason: ColdReason = blk: {
            if (i == 0) break :blk .cold_start;
            const prev = calls[i - 1];
            if (call.timestamp != null and prev.timestamp != null) idle = call.timestamp.? - prev.timestamp.?;
            if (call.after_compaction) break :blk .compaction;
            if (!std.mem.eql(u8, call.model, prev.model)) break :blk .model_change;
            if (!std.mem.eql(u8, call.effort, prev.effort)) break :blk .effort_change;
            if (idle) |s| {
                break :blk if (s >= opts.expiry_s) .expired else .provider;
            }
            break :blk .unknown_gap;
        };
        try out.append(alloc, .{ .index = i, .call = call, .idle_s = idle, .reason = reason });
    }
    return out.toOwnedSlice(alloc);
}

/// Partición del cache de z.ai según el effort del request. Medido en vivo
/// (PLAN_PARIDAD_CACHE_DSH §3): sin effort, `high`, `max` y `thinking:
/// enabled` comparten; `low`, `medium` y `thinking: disabled` tienen cada
/// uno la suya.
fn zaiPartition(effort: []const u8) []const u8 {
    if (std.mem.eql(u8, effort, "low")) return "low";
    if (std.mem.eql(u8, effort, "medium")) return "medium";
    if (std.mem.eql(u8, effort, "off") or std.mem.eql(u8, effort, "none") or std.mem.eql(u8, effort, "disabled")) return "off";
    return "main";
}

fn containsGeminiIgnoreCase(name: []const u8) bool {
    const needle = "gemini";
    if (name.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= name.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(name[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// ¿Pasar de `from` a `to` deja el próximo request sin cache? null si el
/// proveedor no tiene particiones medidas (el llamador avisa por las dudas).
pub fn effortChangeBreaksCache(model_name: []const u8, from: []const u8, to: []const u8) ?bool {
    if (std.mem.eql(u8, from, to)) return false;
    if (std.mem.startsWith(u8, model_name, "zai/")) {
        return !std.mem.eql(u8, zaiPartition(from), zaiPartition(to));
    }
    // Google Gemini: `thinking_level` (`generationConfig.thinkingConfig`) es
    // configuración del decodificador y queda fuera de `CachedContent` y del
    // prefijo de prompt.
    if (containsGeminiIgnoreCase(model_name)) return false;
    return null;
}
