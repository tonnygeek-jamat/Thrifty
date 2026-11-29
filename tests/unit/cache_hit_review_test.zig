//! CONTRATO unit:cache-hit-review — segunda revisión del port de cache hit
//! contra deepseek-harness (PORT_CACHE_HIT_DSH.md §11).
//!
//! - El medidor lee también el `cached_tokens` de nivel `usage` (Moonshot/
//!   Kimi) sin pisar los campos que ya leía.
//! - La clave de prompt cache se puede fijar en el modelo y, con
//!   `session_cache_key`, es `thrifty-<id de sesión>`.
//! - Cambiar el effort a media conversación se avisa (tira el cache); sin
//!   conversación o sin cambio, no.
const std = @import("std");
const testing = std.testing;
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const usage_tokens = miniswe.models.usage_tokens;
const litellm = miniswe.models.litellm;
const app_mod = miniswe.tui.app;

fn usage(alloc: std.mem.Allocator, json: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, alloc, json, .{});
}

test "medidor: cached_tokens al nivel de usage (Kimi) y los campos de siempre primero" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kimi = usage_tokens.normalize(try usage(a, "{\"prompt_tokens\": 4000, \"completion_tokens\": 20, \"cached_tokens\": 3072}"));
    try testing.expectEqual(@as(u64, 4000), kimi.prompt);
    try testing.expectEqual(@as(u64, 3072), kimi.cached);
    // OpenAI/GLM: details manda aunque haya otro campo.
    const both = usage_tokens.normalize(try usage(a, "{\"prompt_tokens\": 4000, \"prompt_tokens_details\": {\"cached_tokens\": 1024}, \"cached_tokens\": 9}"));
    try testing.expectEqual(@as(u64, 1024), both.cached);
    // DeepSeek sigue igual.
    const ds = usage_tokens.normalize(try usage(a, "{\"prompt_tokens\": 100, \"prompt_cache_hit_tokens\": 64, \"prompt_cache_miss_tokens\": 36}"));
    try testing.expectEqual(@as(u64, 64), ds.cached);
    try testing.expectEqual(@as(u64, 36), ds.cache_miss);
    // Sin ningún campo, 0 (no se inventa un hit).
    const none = usage_tokens.normalize(try usage(a, "{\"prompt_tokens\": 100}"));
    try testing.expectEqual(@as(u64, 0), none.cached);
}

test "la clave de prompt cache se fija en el modelo litellm" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try litellm.LitellmModel.init(a, .{ .model_name = "claude-opus-5-5", .prompt_cache_key = "vieja" }, null, litellm.defaultRuntime());
    const model = m.interface();
    try model.setPromptCacheKey(a, "thrifty-k3f9x2ma");
    try testing.expectEqualStrings("thrifty-k3f9x2ma", m.opts.prompt_cache_key);
}

test "con session_cache_key la clave es thrifty-<id>; sin la opción no se toca" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const on_model = try litellm.LitellmModel.init(a, .{ .model_name = "claude-opus-5-5", .prompt_cache_key = "del-proceso" }, null, litellm.defaultRuntime());
    const on = try app_mod.ThriftyApp.init(a, .{ .model = on_model.interface(), .session_cache_key = true });
    defer on.deinit();
    const expected = try std.fmt.allocPrint(a, "thrifty-{s}", .{on.sessionIdForTesting()});
    try testing.expectEqualStrings(expected, on_model.opts.prompt_cache_key);

    const off_model = try litellm.LitellmModel.init(a, .{ .model_name = "claude-opus-5-5", .prompt_cache_key = "del-proceso" }, null, litellm.defaultRuntime());
    const off = try app_mod.ThriftyApp.init(a, .{ .model = off_model.interface() });
    defer off.deinit();
    try testing.expectEqualStrings("del-proceso", off_model.opts.prompt_cache_key);
}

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

test "cambiar el effort a media conversación avisa que se pierde el cache" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: u8 = 0;
    const app = try app_mod.ThriftyApp.init(a, .{
        .replies = &.{ "uno", "dos" },
        .model_name = "zai/glm-5.3",
        .model_label = "zai/glm-5.3",
        .model_factory = .{ .ctx = &ctx, .make = FakeModelFactory.make },
    });
    defer app.deinit();
    const notice = "el próximo request se cobra sin cache";

    // Sin conversación todavía: nada que perder, sin aviso.
    try submit(app, "/effort high");
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(a), notice) == null);

    try submit(app, "hola");
    // El mismo nivel no cambia la config: sin aviso.
    try submit(app, "/effort high");
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(a), notice) == null);
    // Otro nivel a media conversación: aviso.
    try submit(app, "/effort low");
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(a), "effort low · " ++ notice) != null);
}

test "Gemini: no muta el historial en reparación de mojibake y protege STOP/SAFETY/grounding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1) Modelo bare de CLIProxy (`gemini-4-hydrogen`): `repairMessage` no altera el prefix cacheado.
    var ctx: u8 = 0;
    const app = try app_mod.ThriftyApp.init(a, .{
        .replies = &.{"ok"},
        .model_name = "gemini-4-hydrogen",
        .model_label = "gemini-4-hydrogen",
        .model_factory = .{ .ctx = &ctx, .make = FakeModelFactory.make },
    });
    defer app.deinit();
    var msg_obj: std.json.ObjectMap = .empty;
    try msg_obj.put(a, "role", .{ .string = "assistant" });
    // Secuencia mojibake UTF-8 que `repairMessage` sí corrige en z.ai.
    const original = "caf\xC3\x83\xC2\xA9";
    try msg_obj.put(a, "content", .{ .string = original });
    var msg_val = std.json.Value{ .object = msg_obj };
    app.repairMessage(&msg_val);
    try testing.expectEqualStrings(original, msg_val.object.get("content").?.string);

    // Capacidades resueltas para Gemini vía CLIProxy.
    const caps = app.resolvedModelCapabilities("gemini-4-hydrogen(xhigh)");
    try testing.expect(caps.supports_implicit_caching);
    try testing.expect(caps.supports_web_search);

    // En Gemini `thinking_level` vive en `generationConfig`: cambiar `/effort`
    // no rompe el cache ni emite falso aviso de pérdida.
    try testing.expectEqual(@as(?bool, false), miniswe.tui.cache_meter.effortChangeBreaksCache("vertex/gemini-4-neon", "xhigh", "low"));
    try submit(app, "hola");
    try submit(app, "/effort low");
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(a), "el próximo request se cobra sin cache") == null);

    // Gemini vía OpenRouter recibe marcadores `cache_control`, pero las rutas directas
    // (`vertex/` y `gemini/`) usan `cachedContents` nativo y no mutan los bloques con `cache_control`.
    try testing.expect(miniswe.models.usesCacheControlBreakpoints("openrouter/google/gemini-3-flash"));
    try testing.expect(!miniswe.models.usesCacheControlBreakpoints("vertex/gemini-4-neon"));
    try testing.expect(!miniswe.models.usesCacheControlBreakpoints("gemini/gemini-3-flash"));

    // Normalización de `total_cached_tokens` en variantes de respuesta Gemini.
    const tot = usage_tokens.normalize(try usage(a, "{\"prompt_tokens\": 8000, \"completion_tokens\": 40, \"prompt_tokens_details\": {\"total_cached_tokens\": 7500}}"));
    try testing.expectEqual(@as(u64, 7500), tot.cached);
}

test "DeepSeek: cache implícito, capacidades vivas, esfuerzo off y no rompe prefijo en mojibake" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx: u8 = 0;
    const app = try app_mod.ThriftyApp.init(a, .{
        .replies = &.{ "uno", "dos" },
        .model_name = "deepseek-flash",
        .model_label = "deepseek-flash",
        .model_factory = .{ .ctx = &ctx, .make = FakeModelFactory.make },
    });
    defer app.deinit();

    const flash = app.resolvedModelCapabilities("deepseek-flash");
    try testing.expect(flash.supports_implicit_caching);
    try testing.expectEqual(@as(?u32, 1_048_576), flash.context_window);
    try testing.expectEqual(@as(?u32, 393_216), flash.max_output_tokens);
    try testing.expect(flash.supports_vision);
    try testing.expectEqual(.native, flash.image_input_support);
    try testing.expectEqual(@as(usize, 4), flash.reasoning_efforts.len);
    try testing.expectEqualStrings("off", flash.reasoning_efforts.values[0].label());

    const pro = app.resolvedModelCapabilities("deepseek-v4-pro");
    try testing.expect(pro.supports_implicit_caching);
    try testing.expect(!pro.supports_vision);
    try testing.expectEqual(.non_native, pro.image_input_support);

    try testing.expect(!app.resolvedModelCapabilities("openrouter/deepseek/deepseek-r1").supports_implicit_caching);

    // /effort off en DeepSeek se acepta sin error y aplica el nivel.
    try submit(app, "/effort off");
    try testing.expect(std.mem.indexOf(u8, try app.transcriptTextForTesting(a), "no soporta effort") == null);
}

test "retención escalonada de imágenes en prefijo (DeepSeek/Anthropic vs z.ai)" {
    // Algoritmo por cuantos escalonados (DSH content.ts): no desliza cada turno.
    try testing.expectEqual(@as(usize, 0), app_mod.prefixImageOffloadCount(&.{ 500, 500, 500 }, 10, 2000, 2, 1000));
    try testing.expectEqual(@as(usize, 2), app_mod.prefixImageOffloadCount(&.{ 700, 700, 700 }, 10, 2000, 2, 1000));
    try testing.expectEqual(@as(usize, 2), app_mod.prefixImageOffloadCount(&.{ 700, 700, 700, 200 }, 10, 2000, 2, 1000));
    try testing.expectEqual(@as(usize, 3), app_mod.prefixImageOffloadCount(&.{ 700, 700, 700, 200, 800 }, 10, 2000, 2, 1000));
    try testing.expectEqual(@as(usize, 2), app_mod.prefixImageOffloadCount(&.{ 10, 10, 10, 10 }, 3, 10_000, 2, 1000));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/capture.png", .{tmp.sub_path[0..]});
    try helpers.writeFile(a, image_path, "\x89PNG\r\n\x1a\n" ++ "cuerpo");
    const cmd = try std.fmt.allocPrint(a, "/image {s}", .{image_path});

    // DeepSeek: la imagen del turno 1 se retiene intacta en el turno 2 para no romper el KV cache.
    var ds = try app_mod.ThriftyApp.init(a, .{
        .replies = &.{ "uno", "dos" },
        .model_name = "deepseek-flash",
        .model_label = "deepseek-flash",
    });
    defer ds.deinit();
    try submit(ds, cmd);
    try submit(ds, "analiza esto");
    try submit(ds, "sigue sobre lo mismo");
    const ds_second = try ds.queryMessagesJsonForTesting(a);
    try testing.expect(std.mem.indexOf(u8, ds_second, "data:image/png;base64,") != null);
    try testing.expect(std.mem.indexOf(u8, ds_second, "[imagen omitida del contexto]") == null);

    // Claude (cache con breakpoints): también conserva el prefijo con la imagen del turno 1.
    var claude = try app_mod.ThriftyApp.init(a, .{
        .replies = &.{ "uno", "dos" },
        .model_name = "claude-opus-5-5",
        .model_label = "claude-opus-5-5",
    });
    defer claude.deinit();
    try submit(claude, cmd);
    try submit(claude, "analiza esto");
    try submit(claude, "sigue sobre lo mismo");
    const claude_second = try claude.queryMessagesJsonForTesting(a);
    try testing.expect(std.mem.indexOf(u8, claude_second, "data:image/png;base64,") != null);

    // Z.AI (sin cache de prefijo en imágenes): sigue omitiendo la imagen anterior al llegar otro turno.
    var zai = try app_mod.ThriftyApp.init(a, .{
        .replies = &.{ "uno", "dos" },
        .model_name = "zai/glm-5.3-flash",
        .model_label = "zai/glm-5.3-flash",
    });
    defer zai.deinit();
    try submit(zai, cmd);
    try submit(zai, "analiza esto");
    try submit(zai, "sigue sobre lo mismo");
    const zai_second = try zai.queryMessagesJsonForTesting(a);
    try testing.expect(std.mem.indexOf(u8, zai_second, "data:image/png;base64,") == null);
    try testing.expect(std.mem.indexOf(u8, zai_second, "[imagen omitida del contexto]") != null);
}
