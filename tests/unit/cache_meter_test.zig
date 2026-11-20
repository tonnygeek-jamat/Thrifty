//! CONTRATO unit:cache-meter — el medidor de cache honesto, portado del de
//! DSH (PLAN_PARIDAD_CACHE_DSH §7 fases A y B).
//!
//! - Un solo formateador de hit (`formatCacheHitPercent` de DSH): redondeo
//!   half-up, nunca 100% con un hit parcial, decimales solo cuando el entero
//!   llegaría a 100, y null sin entrada (T1, T2).
//! - El badge usa ese formateador, separa las escrituras de cache y en filas
//!   angostas conserva el hit antes que el detalle (T4, T9).
//! - Los conteos compactos no imprimen `1000k` ni `12115k` (T3, T10).
//! - `usage_tokens` lee las escrituras del dialecto chat y el uso nativo de
//!   Anthropic Messages (T4, fase D).
//! - El SSE toma `choices[].usage` cuando no hay `usage` arriba (T8).
//! - Las llamadas frías se listan con su motivo probable (T11).
//! - El aviso de `/effort` solo sale si el cambio cruza de partición en z.ai
//!   (T15).
const std = @import("std");
const miniswe = @import("miniswe");
const cache_meter = miniswe.tui.cache_meter;
const render = miniswe.tui.render;
const activity_status = miniswe.tui.activity_status;
const usage_tokens = miniswe.models.usage_tokens;
const sse_stream = miniswe.models.sse_stream;
const usage_series = miniswe.tui.usage_series;
const app_mod = miniswe.tui.app;
const testing = std.testing;

fn pct(cached: u64, total: u64, decimals: cache_meter.Decimals) ?[]const u8 {
    const S = struct {
        var buf: [32]u8 = undefined;
    };
    return cache_meter.hitPercentText(&S.buf, cached, total, decimals);
}

// ---------------------------------------------------------------------------
// Formateador (DSH token-format.ts formatCacheHitPercent)
// ---------------------------------------------------------------------------

test "sin entrada no hay tasa" {
    try testing.expect(pct(0, 0, .whole) == null);
}

test "todo cacheado es 100 y nada cacheado es 0" {
    try testing.expectEqualStrings("100", pct(5000, 5000, .whole).?);
    try testing.expectEqualStrings("0", pct(0, 5000, .whole).?);
}

test "redondeo half-up como DSH" {
    try testing.expectEqualStrings("75", pct(12288, 16384, .whole).?);
    try testing.expectEqualStrings("67", pct(16_000, 24_000, .whole).?);
    try testing.expectEqualStrings("99", pct(985, 1000, .whole).?);
    try testing.expectEqualStrings("98", pct(984, 1000, .whole).?);
}

test "un hit parcial nunca se publica como 100" {
    try testing.expectEqualStrings("99.5", pct(995, 1000, .whole).?);
    try testing.expectEqualStrings("99.97", pct(99_970, 100_000, .whole).?);
    try testing.expectEqualStrings("99.99", pct(9_999, 10_000, .whole).?);
    try testing.expectEqualStrings("99.999999", pct(99_999_999, 100_000_000, .whole).?);
}

test "con un decimal: 99.6 y el decimal cero se omite" {
    try testing.expectEqualStrings("99.6", pct(996, 1000, .tenths).?);
    try testing.expectEqualStrings("98", pct(980, 1000, .tenths).?);
    try testing.expectEqualStrings("99.96", pct(9_996, 10_000, .tenths).?);
    try testing.expectEqualStrings("100", pct(7, 7, .tenths).?);
}

test "contadores saturados no desbordan" {
    const max = std.math.maxInt(u64);
    try testing.expectEqualStrings("50", pct(max / 2, max, .whole).?);
    try testing.expectEqualStrings("100", pct(max, max, .whole).?);
}

test "el entero de las series tampoco dice 100 con un hit parcial" {
    try testing.expectEqual(@as(?u8, 99), cache_meter.hitPercentWhole(999_999, 1_000_000));
    try testing.expectEqual(@as(?u8, 100), cache_meter.hitPercentWhole(10, 10));
    try testing.expectEqual(@as(?u8, null), cache_meter.hitPercentWhole(0, 0));
    const totals = app_mod.ThriftyApp.TokenTotals{ .prompt = 1_000_000, .cached = 999_999 };
    try testing.expectEqual(@as(?u8, 99), totals.hitPercent());
}

// ---------------------------------------------------------------------------
// Badge del footer
// ---------------------------------------------------------------------------

test "el badge redondea como /usage y no dice 100% con un hit parcial" {
    var buf: [160]u8 = undefined;
    try testing.expectEqualStrings(
        "cached 16k 67% · uncached 8k · out 10",
        render.buildUsageBadge(.{ .cached_tokens = 16_000, .uncached_tokens = 8_000, .output_tokens = 10 }, 120, &buf),
    );
    try testing.expectEqualStrings(
        "cached 100k 99.96% · uncached 40 · out 10",
        render.buildUsageBadge(.{ .cached_tokens = 99_960, .uncached_tokens = 40, .output_tokens = 10 }, 120, &buf),
    );
}

test "las escrituras de cache van en su propia banda y cuentan en el denominador" {
    var buf: [160]u8 = undefined;
    try testing.expectEqualStrings(
        "cached 0 0% · uncached 4 · write 32.3k · out 1",
        render.buildUsageBadge(.{ .cached_tokens = 0, .uncached_tokens = 4, .cache_write_tokens = 32_344, .output_tokens = 1 }, 120, &buf),
    );
    try testing.expectEqualStrings(
        "cached 9k 90% · uncached 500 · write 500 · out 1",
        render.buildUsageBadge(.{ .cached_tokens = 9_000, .uncached_tokens = 500, .cache_write_tokens = 500, .output_tokens = 1 }, 120, &buf),
    );
}

test "en una fila angosta el badge conserva el hit antes que el detalle" {
    var buf: [160]u8 = undefined;
    const items: render.StatuslineItems = .{
        .cached_tokens = 12_288,
        .uncached_tokens = 4_096,
        .output_tokens = 171_000,
        .context_used = 58_000,
        .context_total = 200_000,
    };
    const badge = render.buildUsageBadge(items, 66, &buf);
    try testing.expectEqualStrings("hit 75% · out 171k · ctx 29%", badge);
}

test "conteos compactos: 999 950 es 1M, no 1000k" {
    var buf: [24]u8 = undefined;
    try testing.expectEqualStrings("1M", render.compactTokenCount(999_950, &buf));
    try testing.expectEqualStrings("999.9k", render.compactTokenCount(999_949, &buf));
    try testing.expectEqualStrings("12.1M", render.compactTokenCount(12_115_000, &buf));
}

test "la etiqueta del turno usa M en vez de 12115k" {
    var buf: [24]u8 = undefined;
    try testing.expectEqualStrings("12.1M", activity_status.formatTokenCountCompact(&buf, 12_115_000));
    try testing.expectEqualStrings("1M", activity_status.formatTokenCountCompact(&buf, 1_000_000));
    // Por debajo del millón la gramática de fx no cambia.
    try testing.expectEqualStrings("999k", activity_status.formatTokenCountCompact(&buf, 999_999));
    try testing.expectEqualStrings("1.2k", activity_status.formatTokenCountCompact(&buf, 1_250));
}

// ---------------------------------------------------------------------------
// usage_tokens: escrituras y Anthropic Messages
// ---------------------------------------------------------------------------

fn norm(a: std.mem.Allocator, json: []const u8) !usage_tokens.Tokens {
    return usage_tokens.normalize(try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}));
}

test "chat: prompt_tokens_details.cache_write_tokens es una escritura (cliproxy/Claude)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try norm(arena.allocator(),
        \\{"prompt_tokens":32348,"completion_tokens":12,
        \\ "prompt_tokens_details":{"cached_tokens":0,"cache_write_tokens":32344}}
    );
    try testing.expectEqual(@as(u64, 32_348), t.prompt);
    try testing.expectEqual(@as(u64, 0), t.cached);
    try testing.expectEqual(@as(u64, 32_344), t.cache_write);
    try testing.expectEqual(@as(u64, 32_348), t.uncached());
    try testing.expectEqual(@as(u64, 4), t.fresh());
}

test "chat: cache_creation_input_tokens arriba también es una escritura" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try norm(arena.allocator(),
        \\{"prompt_tokens":2000,"completion_tokens":1,"cache_creation_input_tokens":1500,
        \\ "prompt_tokens_details":{"cached_tokens":100}}
    );
    try testing.expectEqual(@as(u64, 1500), t.cache_write);
    try testing.expectEqual(@as(u64, 400), t.fresh());
}

test "Anthropic Messages: input + cache_read + cache_creation es la entrada total" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try norm(arena.allocator(),
        \\{"input_tokens":10,"cache_read_input_tokens":9000,"cache_creation_input_tokens":500,"output_tokens":7}
    );
    try testing.expectEqual(@as(u64, 9_510), t.prompt);
    try testing.expectEqual(@as(u64, 9_000), t.cached);
    try testing.expectEqual(@as(u64, 500), t.cache_write);
    try testing.expectEqual(@as(u64, 7), t.completion);
    try testing.expectEqual(@as(u64, 10), t.fresh());
}

test "Responses API sigue igual: input_tokens ya incluye el cache" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try norm(arena.allocator(),
        \\{"input_tokens":16384,"output_tokens":800,
        \\ "input_tokens_details":{"cached_tokens":12288,"cache_write_tokens":384}}
    );
    try testing.expectEqual(@as(u64, 16_384), t.prompt);
    try testing.expectEqual(@as(u64, 12_288), t.cached);
    try testing.expectEqual(@as(u64, 384), t.cache_write);
}

// ---------------------------------------------------------------------------
// SSE: uso dentro de choices[] (Moonshot/Kimi)
// ---------------------------------------------------------------------------

test "el SSE toma choices[].usage cuando no hay usage arriba" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wire =
        "data: {\"id\":\"k\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hola\"}}]}\n\n" ++
        "data: {\"id\":\"k\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\",\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":3,\"cached_tokens\":64}}]}\n\n" ++
        "data: [DONE]\n\n";
    const body = try sse_stream.assembleBody(a, wire);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const usage = parsed.object.get("usage") orelse return error.NoUsage;
    try testing.expectEqual(@as(i64, 120), usage.object.get("prompt_tokens").?.integer);
    try testing.expectEqual(@as(i64, 64), usage.object.get("cached_tokens").?.integer);
}

test "el usage de arriba gana al de choices[]" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wire =
        "data: {\"id\":\"k\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\"},\"finish_reason\":\"stop\",\"usage\":{\"prompt_tokens\":1}}]}\n\n" ++
        "data: {\"id\":\"k\",\"choices\":[],\"usage\":{\"prompt_tokens\":99,\"completion_tokens\":1}}\n\n" ++
        "data: [DONE]\n\n";
    const body = try sse_stream.assembleBody(a, wire);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    try testing.expectEqual(@as(i64, 99), parsed.object.get("usage").?.object.get("prompt_tokens").?.integer);
}

// ---------------------------------------------------------------------------
// Llamadas frías
// ---------------------------------------------------------------------------

test "las llamadas frías salen con su motivo probable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = "zai/glm-5.3-flash";
    const calls = [_]cache_meter.Call{
        // 0: arranque en frío
        .{ .prompt = 20_000, .cached = 0, .timestamp = 1000, .model = m, .effort = "auto" },
        // 1: caliente
        .{ .prompt = 21_000, .cached = 19_968, .timestamp = 1010, .model = m, .effort = "auto" },
        // 2: 40 min de idle → expirado
        .{ .prompt = 22_000, .cached = 0, .timestamp = 1010 + 2400, .model = m, .effort = "auto" },
        // 3: caliente
        .{ .prompt = 23_000, .cached = 21_952, .timestamp = 3420, .model = m, .effort = "auto" },
        // 4: cambio de effort
        .{ .prompt = 24_000, .cached = 0, .timestamp = 3430, .model = m, .effort = "low" },
        // 5: cambio de modelo
        .{ .prompt = 25_000, .cached = 0, .timestamp = 3440, .model = "anthropic/claude", .effort = "low" },
        // 6: falla del proveedor (poco idle, misma config)
        .{ .prompt = 26_000, .cached = 1_000, .timestamp = 3450, .model = "anthropic/claude", .effort = "low" },
        // 7: chica, no cuenta aunque falle
        .{ .prompt = 5_000, .cached = 0, .timestamp = 3460, .model = "anthropic/claude", .effort = "low" },
        // 8: después de compactar
        .{ .prompt = 12_000, .cached = 0, .timestamp = 3470, .model = "anthropic/claude", .effort = "low", .after_compaction = true },
    };
    const cold = try cache_meter.coldCalls(a, &calls, .{});
    try testing.expectEqual(@as(usize, 6), cold.len);
    try testing.expectEqual(cache_meter.ColdReason.cold_start, cold[0].reason);
    try testing.expectEqual(@as(usize, 2), cold[1].index);
    try testing.expectEqual(cache_meter.ColdReason.expired, cold[1].reason);
    try testing.expectEqual(@as(f64, 2400), cold[1].idle_s.?);
    try testing.expectEqual(cache_meter.ColdReason.effort_change, cold[2].reason);
    try testing.expectEqual(cache_meter.ColdReason.model_change, cold[3].reason);
    try testing.expectEqual(cache_meter.ColdReason.provider, cold[4].reason);
    try testing.expectEqual(@as(usize, 6), cold[4].index);
    try testing.expectEqual(cache_meter.ColdReason.compaction, cold[5].reason);
    try testing.expectEqualStrings("expirado", cache_meter.reasonLabel(.expired));
    // Sin timestamp no se inventa idle.
    try testing.expectEqual(@as(?f64, null), cold[0].idle_s);
}

test "sin timestamp la expiración no se puede afirmar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const calls = [_]cache_meter.Call{
        .{ .prompt = 20_000, .cached = 19_000, .timestamp = 10 },
        .{ .prompt = 21_000, .cached = 0 },
    };
    const cold = try cache_meter.coldCalls(arena.allocator(), &calls, .{});
    try testing.expectEqual(@as(usize, 1), cold.len);
    try testing.expectEqual(cache_meter.ColdReason.unknown_gap, cold[0].reason);
}

// ---------------------------------------------------------------------------
// Serie ponderada por tokens
// ---------------------------------------------------------------------------

test "la serie ponderada no deja que una llamada chica tape a una grande" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Una cubeta: 2k al 0% y 200k al 99%. Sin ponderar sería ~50% (medio
    // glifo); ponderada es ~98% (glifo lleno).
    const samples = [_]usage_series.Sample{
        .{ .cached = 0, .total = 2_000 },
        .{ .cached = 198_000, .total = 200_000 },
    };
    try testing.expectEqualStrings("\u{2588}", try usage_series.sparklineWeighted(a, &samples, 1));
    // Una muestra por glifo: igual que la serie de siempre.
    try testing.expectEqualStrings(
        try usage_series.sparkline(a, &.{ 0, 99 }, 24),
        try usage_series.sparklineWeighted(a, &samples, 24),
    );
}

// ---------------------------------------------------------------------------
// /effort: particiones del cache de z.ai (medidas en vivo)
// ---------------------------------------------------------------------------

test "en z.ai auto, high y max comparten cache; low y medium no" {
    const z = "zai/glm-5.3-flash";
    try testing.expectEqual(@as(?bool, false), cache_meter.effortChangeBreaksCache(z, "high", "max"));
    try testing.expectEqual(@as(?bool, false), cache_meter.effortChangeBreaksCache(z, "auto", "high"));
    try testing.expectEqual(@as(?bool, true), cache_meter.effortChangeBreaksCache(z, "high", "low"));
    try testing.expectEqual(@as(?bool, true), cache_meter.effortChangeBreaksCache(z, "low", "medium"));
    try testing.expectEqual(@as(?bool, true), cache_meter.effortChangeBreaksCache(z, "medium", "max"));
    // Otro proveedor: sin medición no se promete nada.
    try testing.expectEqual(@as(?bool, null), cache_meter.effortChangeBreaksCache("deepseek/deepseek-v4-flash", "high", "max"));
}

// ---------------------------------------------------------------------------
// App: /effort (T15), entrega sin doble conteo (T16), mojibake solo en z.ai
// ---------------------------------------------------------------------------

const FakeModelFactory = struct {
    fn make(_: *anyopaque, alloc: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!miniswe.models.Model {
        var outputs = [_]std.json.Value{try miniswe.models.test_models.makeOutput(alloc, "ok", .{ .array = std.json.Array.init(alloc) }, 0.0)};
        const det = try miniswe.models.test_models.DeterministicModel.init(alloc, .{ .outputs = try alloc.dupe(std.json.Value, &outputs) });
        return det.interface();
    }
};

fn submit(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
    try app.ingestByte('\r');
}

test "/effort en z.ai: high→max no promete un miss; high→low sí" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: u8 = 0;
    const app = try app_mod.ThriftyApp.init(a, .{
        .replies = &.{ "uno", "dos", "tres" },
        .model_name = "zai/glm-5.3-flash",
        .model_label = "zai/glm-5.3-flash",
        .model_factory = .{ .ctx = &ctx, .make = FakeModelFactory.make },
    });
    defer app.deinit();
    const miss = "el próximo request se cobra sin cache";
    try submit(app, "/effort high");
    try submit(app, "hola");
    try submit(app, "/effort max");
    var t = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, t, "effort max · " ++ miss) == null);
    try testing.expect(std.mem.indexOf(u8, t, "effort max · mismo cache que el anterior") != null);
    try submit(app, "/effort low");
    t = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, t, "effort low · " ++ miss) != null);
}

/// Paso con una tool call y su uso (como lo deja litellm).
fn toolcallReply(alloc: std.mem.Allocator, cmd: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    try function.put(alloc, "arguments", .{ .string = try std.fmt.allocPrint(alloc, "{{\"command\":\"{s}\"}}", .{cmd}) });
    var call: std.json.ObjectMap = .empty;
    try call.put(alloc, "id", .{ .string = "call_1" });
    try call.put(alloc, "type", .{ .string = "function" });
    try call.put(alloc, "function", .{ .object = function });
    var calls = std.json.Array.init(alloc);
    try calls.append(.{ .object = call });
    var act: std.json.ObjectMap = .empty;
    try act.put(alloc, "command", .{ .string = cmd });
    try act.put(alloc, "tool_call_id", .{ .string = "call_1" });
    var actions = std.json.Array.init(alloc);
    try actions.append(.{ .object = act });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    try extra.put(alloc, "cost", .{ .float = 0.01 });
    try extra.put(alloc, "prompt_tokens", .{ .integer = 100 });
    try extra.put(alloc, "completion_tokens", .{ .integer = 20 });
    try extra.put(alloc, "cached_tokens", .{ .integer = 64 });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "tool_calls", .{ .array = calls });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

test "la entrega por COMPLETE_TASK no cuenta dos veces el uso del paso" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var app = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{try toolcallReply(a, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT listo el informe")},
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(a, .{}) },
    });
    defer app.deinit();
    try submit(app, "entrega");
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(a), "listo el informe") != null);
    try testing.expectEqual(@as(u64, 100), app.cumulativeTokens().prompt);
    try testing.expectEqual(@as(u64, 64), app.cumulativeTokens().cached);
    try testing.expectEqual(@as(usize, 1), app.billedCallCount());
}

fn assistantContents(app: *app_mod.ThriftyApp) []const u8 {
    var i = app.messages.items.len;
    while (i > 0) {
        i -= 1;
        const m = app.messages.items[i];
        if (m != .object) continue;
        const role = m.object.get("role") orelse continue;
        if (role != .string or !std.mem.eql(u8, role.string, "assistant")) continue;
        const c = m.object.get("content") orelse continue;
        if (c == .string) return c.string;
    }
    return "";
}

test "el historial guarda los bytes del proveedor fuera de z.ai (la pantalla sí repara)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const broken = "Ya verifiquÃ© el entorno.";
    var ds = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{try finalWithContent(a, broken)},
        .model_name = "deepseek/deepseek-v4-flash",
        .model_label = "deepseek/deepseek-v4-flash",
    });
    defer ds.deinit();
    try submit(ds, "hola");
    try testing.expectEqualStrings(broken, assistantContents(ds));
    try testing.expect(std.mem.indexOf(u8, try ds.transcriptTextForTesting(a), "Ya verifiqué el entorno.") != null);

    var z = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{try finalWithContent(a, broken)},
        .model_name = "zai/glm-5.3-flash",
        .model_label = "zai/glm-5.3-flash",
    });
    defer z.deinit();
    try submit(z, "hola");
    try testing.expectEqualStrings("Ya verifiqué el entorno.", assistantContents(z));
}

fn finalWithContent(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = text });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "prompt_tokens", .{ .integer = 50 });
    try extra.put(alloc, "completion_tokens", .{ .integer = 10 });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

// ---------------------------------------------------------------------------
// F2: ventana real desde el error de overflow; muse-wonder observado
// ---------------------------------------------------------------------------

const context_windows = miniswe.models.context_windows;

test "el límite real sale del texto del error de overflow" {
    try testing.expectEqual(@as(?u32, 131_072), context_windows.limitFromOverflowText("This model's maximum context length is 131072 tokens. However, you requested 140000 tokens"));
    try testing.expectEqual(@as(?u32, 200_000), context_windows.limitFromOverflowText("prompt is too long: 210000 tokens > 200000 maximum"));
    try testing.expectEqual(@as(?u32, 262_144), context_windows.limitFromOverflowText("{\"error\":{\"message\":\"Input exceeds the limit of 262144 tokens\"}}"));
    try testing.expectEqual(@as(?u32, null), context_windows.limitFromOverflowText("Prompt too long"));
    try testing.expectEqual(@as(?u32, null), context_windows.limitFromOverflowText(""));
}

test "muse-wonder queda con la ventana observada, no la inferida" {
    try testing.expectEqual(@as(?u32, 262_144), context_windows.lookup("muse-wonder-1.0"));
    try testing.expectEqual(@as(?u32, 262_144), context_windows.lookup("muse-wonder-full-1.0-contributor"));
}

// ---------------------------------------------------------------------------
// E1/E2: TTL de 1h opt-in y punto intermedio tras muchas tools paralelas
// ---------------------------------------------------------------------------

const cache_control = miniswe.models.cache_control;

fn markerCount(v: std.json.Value) usize {
    var n: usize = 0;
    switch (v) {
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "cache_control")) n += 1 else n += markerCount(e.value_ptr.*);
            }
        },
        .array => |arr| for (arr.items) |x| {
            n += markerCount(x);
        },
        else => {},
    }
    return n;
}

fn stepMessages(a: std.mem.Allocator, parallel: usize) ![]std.json.Value {
    var out: std.ArrayList(std.json.Value) = .empty;
    try out.append(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"role\":\"system\",\"content\":\"reglas\"}", .{}));
    try out.append(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"role\":\"user\",\"content\":\"hazlo\"}", .{}));
    var calls = std.json.Array.init(a);
    for (0..parallel) |i| {
        try calls.append(try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fmt.allocPrint(a, "{{\"id\":\"c{d}\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":\"{{}}\"}}}}", .{i}), .{}));
    }
    var asst: std.json.ObjectMap = .empty;
    try asst.put(a, "role", .{ .string = "assistant" });
    try asst.put(a, "content", .{ .string = "" });
    try asst.put(a, "tool_calls", .{ .array = calls });
    try out.append(a, .{ .object = asst });
    for (0..parallel) |i| {
        try out.append(a, try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fmt.allocPrint(a, "{{\"role\":\"tool\",\"tool_call_id\":\"c{d}\",\"content\":\"ok\"}}", .{i}), .{}));
    }
    return out.items;
}

test "TTL de 1h: cada marcador lo lleva; sin TTL, el de siempre" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try stepMessages(a, 1);
    const with = try cache_control.setCacheControlTtl(a, msgs, .default_end, "1h");
    const out = try std.json.Stringify.valueAlloc(a, with, .{});
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "\"ttl\":\"1h\""));
    const without = try cache_control.setCacheControlTtl(a, msgs, .default_end, null);
    const out2 = try std.json.Stringify.valueAlloc(a, without, .{});
    try testing.expect(std.mem.indexOf(u8, out2, "ttl") == null);
}

test "con 10 tools paralelas se agrega un punto en la cola del request anterior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 5 tools: 11 bloques en el paso, bajo el lookback → system + cola.
    const few = try cache_control.setCacheControl(a, try stepMessages(a, 5), .default_end, 0);
    var total: usize = 0;
    for (few) |m| total += markerCount(m);
    try testing.expectEqual(@as(usize, 2), total);
    // 10 tools: 20 bloques → tercer punto en el «hazlo» del usuario.
    const many = try cache_control.setCacheControl(a, try stepMessages(a, 10), .default_end, 0);
    total = 0;
    for (many) |m| total += markerCount(m);
    try testing.expectEqual(@as(usize, 3), total);
    try testing.expectEqual(@as(usize, 1), markerCount(many[1]));
}

// ---------------------------------------------------------------------------
// C1: replay_reasoning=false no reenvía el razonamiento
// ---------------------------------------------------------------------------

test "replay_reasoning=false saca reasoning_content del request; el default lo deja" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const litellm = miniswe.models.litellm;
    const msg = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"role":"assistant","content":"x","reasoning_content":"PIENSO","extra":{"prompt_tokens":1}}
    , .{});
    const keep = try litellm.LitellmModel.init(a, .{ .model_name = "zai/glm-5.3-flash", .cost_tracking = "ignore_errors" }, null, litellm.defaultRuntime());
    const kept = try keep.prepareMessagesForApi(a, &.{msg});
    try testing.expectEqualStrings("PIENSO", kept[0].object.get("reasoning_content").?.string);
    try testing.expect(kept[0].object.get("extra") == null);
    const drop = try litellm.LitellmModel.init(a, .{ .model_name = "zai/glm-5.3-flash", .cost_tracking = "ignore_errors", .replay_reasoning = false }, null, litellm.defaultRuntime());
    const dropped = try drop.prepareMessagesForApi(a, &.{msg});
    try testing.expect(dropped[0].object.get("reasoning_content") == null);
    try testing.expectEqualStrings("x", dropped[0].object.get("content").?.string);
}

// ---------------------------------------------------------------------------
// C4: aviso de cache probablemente expirado tras un idle largo
// ---------------------------------------------------------------------------

fn oldReply(alloc: std.mem.Allocator, text: []const u8, age_s: f64, prompt: i64) !std.json.Value {
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = text });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "prompt_tokens", .{ .integer = prompt });
    try extra.put(alloc, "completion_tokens", .{ .integer = 10 });
    try extra.put(alloc, "timestamp", .{ .float = miniswe.fsutil.nowF64() - age_s });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

test "en z.ai, tras 40 min sin llamadas el próximo request avisa que el cache expiró" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{ try oldReply(a, "uno", 2400, 30_000), try oldReply(a, "dos", 0, 31_000) },
        .model_name = "zai/glm-5.3-flash",
        .model_label = "zai/glm-5.3-flash",
    });
    defer app.deinit();
    try submit(app, "hola");
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(a), "probablemente expiró") == null);
    try submit(app, "sigo");
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(a), "pasaron 40m desde la última llamada: el cache del proveedor probablemente expiró") != null);
}

test "sin expiración medida (DeepSeek) o con prompt chico no se avisa" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ds = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{ try oldReply(a, "uno", 2400, 30_000), try oldReply(a, "dos", 0, 31_000) },
        .model_name = "deepseek/deepseek-v4-flash",
        .model_label = "deepseek/deepseek-v4-flash",
    });
    defer ds.deinit();
    try submit(ds, "hola");
    try submit(ds, "sigo");
    try testing.expect(std.mem.indexOf(u8, try ds.transcriptTextForTesting(a), "probablemente expiró") == null);
    const small = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{ try oldReply(a, "uno", 2400, 3_000), try oldReply(a, "dos", 0, 3_100) },
        .model_name = "zai/glm-5.3-flash",
        .model_label = "zai/glm-5.3-flash",
    });
    defer small.deinit();
    try submit(small, "hola");
    try submit(small, "sigo");
    try testing.expect(std.mem.indexOf(u8, try small.transcriptTextForTesting(a), "probablemente expiró") == null);
}

// ---------- /effort dice cuánto cuesta y cómo deshacerlo ----------
//
// Auditoría 2026-11-12: cinco cambios de effort a media sesión reescribieron
// 1.59M tokens de cache (596K en una sola llamada). El aviso salía, pero sin
// la cifra y sin decir que volver al nivel anterior antes de enviar no cuesta
// nada.

fn measuredReply(a: std.mem.Allocator, prompt_tokens: i64) !std.json.Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(a, "prompt_tokens", .{ .integer = prompt_tokens });
    try extra.put(a, "completion_tokens", .{ .integer = 10 });
    try extra.put(a, "cached_tokens", .{ .integer = prompt_tokens - 100 });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "role", .{ .string = "assistant" });
    try obj.put(a, "content", .{ .string = "hecho" });
    try obj.put(a, "extra", .{ .object = extra });
    return .{ .object = obj };
}

test "/effort a media sesión: el aviso trae cuánto se reescribe y cómo conservar el cache" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: u8 = 0;
    const app = try app_mod.ThriftyApp.init(a, .{
        .replies = &.{ "uno", "dos" },
        .model_name = "claude-opus-5-5",
        .model_label = "claude-opus-5-5",
        .model_factory = .{ .ctx = &ctx, .make = FakeModelFactory.make },
    });
    defer app.deinit();
    try submit(app, "/effort xhigh");
    try submit(app, "hola");
    // El proveedor midió 603 381 tokens en la última llamada (fvq5rr77, seq 462).
    try app.messages.append(a, try measuredReply(a, 603_381));

    try submit(app, "/effort high");
    const t = try app.transcriptTextForTesting(a);
    // El texto de siempre, entero…
    try testing.expect(std.mem.indexOf(u8, t, "effort high · el próximo request se cobra sin cache (cambió la config de la llamada)") != null);
    // …más la cifra y la salida.
    try testing.expect(std.mem.indexOf(u8, t, "se reescriben ~603k") != null);
    try testing.expect(std.mem.indexOf(u8, t, "vuelve a xhigh antes de enviar para conservarlo") != null);
}

test "/effort a media sesión con un contexto chico no inventa cifras" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: u8 = 0;
    const app = try app_mod.ThriftyApp.init(a, .{
        .replies = &.{ "uno", "dos" },
        .model_name = "claude-opus-5-5",
        .model_label = "claude-opus-5-5",
        .model_factory = .{ .ctx = &ctx, .make = FakeModelFactory.make },
    });
    defer app.deinit();
    try submit(app, "/effort xhigh");
    try submit(app, "hola");
    try submit(app, "/effort high");
    const t = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, t, "effort high · el próximo request se cobra sin cache") != null);
    try testing.expect(std.mem.indexOf(u8, t, "se reescriben") == null);
    try testing.expect(std.mem.indexOf(u8, t, "vuelve a xhigh antes de enviar para conservarlo") != null);
}

test "OpenAI/Codex (gpt-6.1-sol): cache implícito, TTL de 5 min y aviso al cambiar effort (openai/fake no)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const gpt = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{ try oldReply(a, "uno", 400, 30_000), try oldReply(a, "dos", 0, 31_000) },
        .model_name = "gpt-6.1-sol",
        .model_label = "gpt-6.1-sol",
    });
    defer gpt.deinit();
    try testing.expect(gpt.resolvedModelCapabilities("gpt-6.1-sol").supports_implicit_caching);
    try submit(gpt, "hola");
    try submit(gpt, "sigo");
    try testing.expect(std.mem.indexOf(u8, try gpt.transcriptTextForTesting(a), "probablemente expiró") != null);

    var ctx: u8 = 0;
    const gpt_effort = try app_mod.ThriftyApp.init(a, .{
        .replies = &.{ "uno", "dos" },
        .model_name = "gpt-6.1-sol",
        .model_label = "gpt-6.1-sol",
        .model_factory = .{ .ctx = &ctx, .make = FakeModelFactory.make },
    });
    defer gpt_effort.deinit();
    try submit(gpt_effort, "/effort xhigh");
    try submit(gpt_effort, "hola");
    try submit(gpt_effort, "/effort high");
    try testing.expect(std.mem.indexOf(u8, try gpt_effort.transcriptTextForTesting(a), "effort high · el próximo request se cobra sin cache") != null);

    const fake = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{ try oldReply(a, "uno", 2400, 30_000), try oldReply(a, "dos", 0, 31_000) },
        .model_name = "openai/fake",
        .model_label = "openai/fake",
    });
    defer fake.deinit();
    try testing.expect(!fake.resolvedModelCapabilities("openai/fake").supports_implicit_caching);
    try submit(fake, "hola");
    try submit(fake, "sigo");
    try testing.expect(std.mem.indexOf(u8, try fake.transcriptTextForTesting(a), "probablemente expiró") == null);
}
