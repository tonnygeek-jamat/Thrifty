//! CONTRATO unit:usage-tokens — normalización del `usage` del proveedor a
//! (prompt total, cached, cache_write, completion) con los invariantes I1–I4
//! de CONTRATO_CACHE_TOKENS.md.
//!
//! Espejo EXACTO del fork tx de fx (fuente de verdad):
//!   - `src/gateway/chat_completions_protocol.zig` `cachedPromptTokens`:
//!     `prompt_tokens_details.cached_tokens` y, si no, `prompt_cache_hit_tokens`
//!     (test in-file "cachedPromptTokens reads OpenAI and DeepSeek cache
//!     fields").
//!   - `src/gateway/responses_protocol.zig` `parseUsage`:
//!     `input_tokens_details.cached_tokens` / `cache_write_tokens`.
//!
//! Hallazgo que este contrato corrige: Thrifty sólo leía
//! `prompt_tokens`/`completion_tokens`, así que el badge del footer publicaba
//! `cached 0 0%` en toda sesión aunque el proveedor reportara cache.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");

const usage_tokens = miniswe.models.usage_tokens;
const Tokens = usage_tokens.Tokens;

fn norm(a: std.mem.Allocator, json: []const u8) !Tokens {
    const v = try helpers.parseJson(a, json);
    return usage_tokens.normalize(v);
}

/// Regla de Maka: la banda fresca es `max(input - cacheRead, cacheMiss, 0)`.
/// `cached` NO se clampea al prompt: un proveedor que itemiza el cache sin
/// total de prompt lo deja legítimamente por encima de `input`.
fn expectInvariants(t: Tokens) !void {
    try std.testing.expectEqual(@max(t.prompt -| t.cached, t.cache_miss), t.uncached());
    try std.testing.expect(t.uncached() >= t.cache_miss);
}

test "chat-completions: prompt_tokens es el total y cached viene de prompt_tokens_details" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const t = try norm(a,
        \\{"prompt_tokens":16384,"completion_tokens":800,
        \\ "prompt_tokens_details":{"cached_tokens":12288}}
    );

    try std.testing.expectEqual(@as(u64, 16384), t.prompt);
    try std.testing.expectEqual(@as(u64, 12288), t.cached);
    try std.testing.expectEqual(@as(u64, 0), t.cache_write);
    try std.testing.expectEqual(@as(u64, 800), t.completion);
    try std.testing.expectEqual(@as(u64, 4096), t.uncached());
    try expectInvariants(t);
}

test "chat-completions sin campos de cache: cached queda en 0 (banda uncached entera)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const t = try norm(a,
        \\{"prompt_tokens":37100,"completion_tokens":1700}
    );

    try std.testing.expectEqual(@as(u64, 37100), t.prompt);
    try std.testing.expectEqual(@as(u64, 0), t.cached);
    try std.testing.expectEqual(@as(u64, 1700), t.completion);
    try std.testing.expectEqual(@as(u64, 37100), t.uncached());
    try expectInvariants(t);
}

test "chat-completions: DeepSeek reporta el hit en prompt_cache_hit_tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // fx: cachedPromptTokens cae a `prompt_cache_hit_tokens` cuando el
    // proveedor no manda `prompt_tokens_details`; el total sigue siendo
    // `prompt_tokens` (incluye el hit).
    const t = try norm(a,
        \\{"prompt_tokens":16384,"completion_tokens":800,
        \\ "prompt_cache_hit_tokens":12000,"prompt_cache_miss_tokens":4384}
    );

    try std.testing.expectEqual(@as(u64, 16384), t.prompt);
    try std.testing.expectEqual(@as(u64, 12000), t.cached);
    try std.testing.expectEqual(@as(u64, 4384), t.uncached());
    try std.testing.expectEqual(@as(u64, 800), t.completion);
    try expectInvariants(t);
}

test "chat-completions: prompt_tokens_details gana sobre prompt_cache_hit_tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const t = try norm(a,
        \\{"prompt_tokens":1000,"completion_tokens":10,
        \\ "prompt_tokens_details":{"cached_tokens":750},
        \\ "prompt_cache_hit_tokens":600}
    );

    try std.testing.expectEqual(@as(u64, 750), t.cached);
    try std.testing.expectEqual(@as(u64, 250), t.uncached());
    try expectInvariants(t);
}

test "responses: input_tokens es el total y details trae cached + cache_write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const t = try norm(a,
        \\{"input_tokens":16384,"output_tokens":800,
        \\ "input_tokens_details":{"cached_tokens":12288,"cache_write_tokens":384}}
    );

    try std.testing.expectEqual(@as(u64, 16384), t.prompt);
    try std.testing.expectEqual(@as(u64, 12288), t.cached);
    try std.testing.expectEqual(@as(u64, 384), t.cache_write);
    try std.testing.expectEqual(@as(u64, 800), t.completion);
    try std.testing.expectEqual(@as(u64, 4096), t.uncached());
    try expectInvariants(t);
}

test "sin clamp (Maka): cached se publica tal cual aunque exceda el prompt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const t = try norm(a,
        \\{"prompt_tokens":100,"completion_tokens":1,
        \\ "prompt_tokens_details":{"cached_tokens":250}}
    );

    try std.testing.expectEqual(@as(u64, 100), t.prompt);
    // Maka: "clamping it here would erase exactly the sessions the split
    // exists to describe".
    try std.testing.expectEqual(@as(u64, 250), t.cached);
    try std.testing.expectEqual(@as(u64, 0), t.uncached());
    try expectInvariants(t);
}

test "piso de cacheMiss: el miss declarado sobrevive sin total de prompt (Maka)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Caso del test de Maka "keeps the ledger cacheMiss as a floor for records
    // that reported no prompt total": input=0, cacheMiss=500 ⇒ banda 500.
    const t = try norm(a, "{\"prompt_cache_miss_tokens\":500,\"completion_tokens\":100}");

    try std.testing.expectEqual(@as(u64, 0), t.prompt);
    try std.testing.expectEqual(@as(u64, 500), t.cache_miss);
    try std.testing.expectEqual(@as(u64, 500), t.uncached());
    try std.testing.expectEqual(@as(u64, 100), t.completion);
    try expectInvariants(t);
}

test "chat-completions: prompt_cache_miss_tokens se conserva como piso" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Proveedor inconsistente: el residual daría 400 y el miss declarado 500;
    // Maka toma el mayor.
    const t = try norm(a,
        \\{"prompt_tokens":1000,"completion_tokens":10,
        \\ "prompt_cache_hit_tokens":600,"prompt_cache_miss_tokens":500}
    );

    try std.testing.expectEqual(@as(u64, 600), t.cached);
    try std.testing.expectEqual(@as(u64, 500), t.cache_miss);
    try std.testing.expectEqual(@as(u64, 500), t.uncached());
    try expectInvariants(t);
}

test "I4: usage ausente o vacío deja todo en cero" {
    try std.testing.expectEqual(Tokens{}, usage_tokens.normalize(null));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const empty = try norm(a, "{}");
    try std.testing.expectEqual(@as(u64, 0), empty.prompt);
    try std.testing.expectEqual(@as(u64, 0), empty.cached);
    try std.testing.expectEqual(@as(u64, 0), empty.completion);
    try expectInvariants(empty);
}

test "Gemini usageMetadata y cachedContentTokenCount en chat-completions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Formato nativo usageMetadata de Google Gemini.
    const native = try norm(a,
        \\{"promptTokenCount":12000,"cachedContentTokenCount":8192,"candidatesTokenCount":300,"thoughtsTokenCount":200,"totalTokenCount":12500}
    );
    try std.testing.expectEqual(@as(u64, 12000), native.prompt);
    try std.testing.expectEqual(@as(u64, 8192), native.cached);
    try std.testing.expectEqual(@as(u64, 500), native.completion);
    try std.testing.expectEqual(@as(u64, 3808), native.uncached());
    try expectInvariants(native);

    // Dialectos híbridos que reenvían `cachedContentTokenCount` dentro de `usage`.
    const hybrid = try norm(a,
        \\{"prompt_tokens":16384,"completion_tokens":800,"prompt_tokens_details":{"cachedContentTokenCount":12288}}
    );
    try std.testing.expectEqual(@as(u64, 16384), hybrid.prompt);
    try std.testing.expectEqual(@as(u64, 12288), hybrid.cached);
    try std.testing.expectEqual(@as(u64, 4096), hybrid.uncached());
    try expectInvariants(hybrid);
}
