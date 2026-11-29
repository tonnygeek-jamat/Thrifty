//! Normalización del `usage` del proveedor al split que publica el footer:
//! entrada total (incluye cache), lecturas de cache, escrituras de cache y
//! salida. Contrato: CONTRATO_CACHE_TOKENS.md (unit:usage-tokens).
//!
//! Origen del mecanismo: Maka (`session-inspector-overview-model.ts`,
//! `usageTokenSplit`), portado al fork tx de fx. Dialectos de campos: fork tx
//! de fx (`chat_completions_protocol.zig` `cachedPromptTokens` y
//! `responses_protocol.zig` `parseUsage`).
//!
//! Reglas de Maka que este módulo respeta:
//!   - `cacheRead` se publica TAL CUAL: no se clampea al prompt. Un proveedor
//!     que itemiza el cache sin total de prompt dejaría el cache mayor que
//!     `input`, y clampearlo borraría justo las sesiones que el split existe
//!     para describir.
//!   - La entrada fresca es `max(input - cacheRead, cacheMiss, 0)`: el miss
//!     del proveedor queda como PISO cuando el registro no trae total.
//!
//! Motivo (hallazgo): el arnés sólo leía `prompt_tokens`/`completion_tokens`,
//! así que el badge del footer siempre publicaba `cached 0 0%`: fx sí lee el
//! campo de cache, Thrifty no.
const std = @import("std");

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// Tope de cordura para un contador de tokens. Las ventanas reales rondan
/// 10^6, pero 10^12 deja margen a proveedores que reportan contextos
/// agregados o históricos sin acercarse a los límites de i64/u64.
pub const max_sane_tokens: u64 = 1_000_000_000_000;

fn clampSane(v: u64) u64 {
    return @min(v, max_sane_tokens);
}

pub const Tokens = struct {
    /// Entrada total facturada. Siempre incluye lo servido por el cache.
    prompt: u64 = 0,
    /// Entrada servida por el cache (lecturas). Se publica tal cual.
    cached: u64 = 0,
    /// Entrada que el proveedor declaró como miss de cache (piso del residual).
    cache_miss: u64 = 0,
    /// Entrada escrita al cache (Responses/Anthropic); no se cobra como hit.
    cache_write: u64 = 0,
    completion: u64 = 0,

    /// Entrada fresca. Residual `prompt - cached` con el miss declarado como
    /// piso, igual que Maka: `Math.max(input - cacheRead, cacheMiss, 0)`.
    pub fn uncached(self: Tokens) u64 {
        return @max(self.prompt -| self.cached, self.cache_miss);
    }

    /// Entrada fresca SIN las escrituras de cache: lo que se pagó como input
    /// normal. `uncached()` las incluye (el denominador del hit no cambia).
    pub fn fresh(self: Tokens) u64 {
        return self.uncached() -| self.cache_write;
    }
};

fn count(v: ?Value) ?u64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| if (i <= 0) 0 else @min(@as(u64, @intCast(i)), max_sane_tokens),
        .float => |f| if (!(f > 0)) 0 else if (f >= @as(f64, max_sane_tokens)) max_sane_tokens else @intFromFloat(f),
        .number_string => |s| clampSane(std.fmt.parseInt(u64, s, 10) catch |e| switch (e) {
            error.Overflow => max_sane_tokens,
            else => return null,
        }),
        else => null,
    };
}

fn nested(obj: ObjectMap, parent: []const u8, child: []const u8) ?u64 {
    const p = obj.get(parent) orelse return null;
    if (p != .object) return null;
    return count(p.object.get(child));
}

/// Traduce el `usage` del proveedor al split del contrato. Un `usage`
/// ausente o no-objeto devuelve ceros (I4: el badge deja toda la entrada en
/// la banda uncached, como fx).
pub fn normalize(usage: ?Value) Tokens {
    var out: Tokens = .{};
    const u = usage orelse return out;
    if (u != .object) return out;
    const o = u.object;

    if (count(o.get("prompt_tokens"))) |prompt| {
        // Chat completions: `prompt_tokens` es el total e incluye el cache.
        out.prompt = prompt;
        out.cached = nested(o, "prompt_tokens_details", "cached_tokens") orelse
            nested(o, "prompt_tokens_details", "cachedContentTokenCount") orelse
            nested(o, "prompt_tokens_details", "total_cached_tokens") orelse
            count(o.get("prompt_cache_hit_tokens")) orelse
            // Moonshot/Kimi y variantes Gemini publican el hit al nivel de `usage`.
            count(o.get("cached_tokens")) orelse
            count(o.get("cachedContentTokenCount")) orelse
            count(o.get("total_cached_tokens")) orelse
            0;
        out.cache_miss = count(o.get("prompt_cache_miss_tokens")) orelse 0;
        // Escrituras de cache en el dialecto chat (Claude vía cliproxy u
        // OpenRouter): sin esto se publicaban como entrada fresca y en Claude
        // eran entre el 48% y el 99.6% de la banda uncached.
        out.cache_write = nested(o, "prompt_tokens_details", "cache_write_tokens") orelse
            nested(o, "prompt_tokens_details", "cache_creation_tokens") orelse
            count(o.get("cache_creation_input_tokens")) orelse
            0;
        out.completion = count(o.get("completion_tokens")) orelse 0;
    } else if (o.get("cache_read_input_tokens") != null or o.get("cache_creation_input_tokens") != null) {
        // Anthropic Messages (también el endpoint de DeepSeek que usa DSH):
        // `input_tokens` NO incluye el cache; la entrada total es la suma.
        const input = count(o.get("input_tokens")) orelse 0;
        out.cached = count(o.get("cache_read_input_tokens")) orelse 0;
        out.cache_write = count(o.get("cache_creation_input_tokens")) orelse 0;
        out.prompt = clampSane(input +| out.cached +| out.cache_write);
        out.completion = count(o.get("output_tokens")) orelse 0;
    } else if (count(o.get("input_tokens"))) |input| {
        // Responses API: `input_tokens` es el total, el cache va en details.
        out.prompt = input;
        out.cached = nested(o, "input_tokens_details", "cached_tokens") orelse 0;
        out.cache_write = nested(o, "input_tokens_details", "cache_write_tokens") orelse 0;
        out.completion = count(o.get("output_tokens")) orelse 0;
    } else if (count(o.get("promptTokenCount"))) |prompt| {
        // Gemini native `usageMetadata`: `promptTokenCount` incluye
        // `cachedContentTokenCount`; `thoughtsTokenCount` es razonamiento.
        out.prompt = prompt;
        out.cached = count(o.get("cachedContentTokenCount")) orelse 0;
        const candidates = count(o.get("candidatesTokenCount")) orelse 0;
        const thoughts = count(o.get("thoughtsTokenCount")) orelse 0;
        if (count(o.get("totalTokenCount"))) |total| {
            out.completion = if (total > prompt) total - prompt else candidates +| thoughts;
        } else {
            out.completion = candidates +| thoughts;
        }
    } else {
        // Sin total de prompt: el proveedor puede aun así declarar el miss
        // (Maka: "records that reported the miss but no prompt total").
        out.cache_miss = count(o.get("prompt_cache_miss_tokens")) orelse 0;
        out.cached = count(o.get("prompt_cache_hit_tokens")) orelse 0;
        out.completion = count(o.get("completion_tokens")) orelse count(o.get("output_tokens")) orelse 0;
    }

    return out;
}
