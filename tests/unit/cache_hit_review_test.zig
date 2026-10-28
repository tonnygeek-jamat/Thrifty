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
