//! CONTRATO unit:cache-control — clon exacto de minisweagent/models/utils/cache_control.py
//! (set_cache_control mode default_end: limpiar todas las marcas y ponerla solo
//! en el último mensaje, con el workaround para role=tool y contenido null).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const cache_control = miniswe.models.cache_control;

test "parseMode: null -> null, default_end ok, otro -> InvalidCacheControlMode" {
    try std.testing.expect((try cache_control.parseMode(null)) == null);
    try std.testing.expectEqual(cache_control.Mode.default_end, (try cache_control.parseMode("default_end")).?);
    try std.testing.expectError(error.InvalidCacheControlMode, cache_control.parseMode("bogus"));
}

test "mode null devuelve los mensajes sin cambios" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = [_]std.json.Value{try helpers.parseJson(a,
        \\[{"role":"user","content":"a"},{"role":"user","content":"b"}]
    )};
    const src = msgs[0];
    const out = try cache_control.setCacheControl(a, src.array.items, null, 0);
    try helpers.expectJsonEq(src, try helpers.arrayOf(a, out));
}

test "default_end: marca solo el último mensaje (string -> lista con cache_control)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[{"role":"user","content":"u1"},{"role":"assistant","content":"a1"},{"role":"user","content":"u2"}]
    );
    const out = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    try std.testing.expectEqual(@as(usize, 3), out.len);
    // los primeros quedan igual (content string, sin cache_control)
    try std.testing.expectEqualStrings("u1", helpers.str(out[0].object.get("content").?));
    try std.testing.expectEqualStrings("a1", helpers.str(out[1].object.get("content").?));
    try std.testing.expect(out[0].object.get("cache_control") == null);
    try std.testing.expect(out[1].object.get("cache_control") == null);
    // el último: content string -> lista [{"type":"text","text":...,"cache_control":{"type":"ephemeral"}}]
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\[{"type":"text","text":"u2","cache_control":{"type":"ephemeral"}}]
    ), out[2].object.get("content").?);
}

test "default_end: limpia marcas previas de mensajes anteriores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[
        \\  {"role":"user","content":[{"type":"text","text":"u1","cache_control":{"type":"ephemeral"}}]},
        \\  {"role":"user","content":[{"type":"text","text":"u2"}]}
        \\]
    );
    const out = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\[{"type":"text","text":"u1"}]
    ), out[0].object.get("content").?);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\[{"type":"text","text":"u2","cache_control":{"type":"ephemeral"}}]
    ), out[1].object.get("content").?);
}

test "default_end: contenido lista -> cache_control en content[0]" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[{"role":"assistant","content":[{"type":"text","text":"hola"}]}]
    );
    const out = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\[{"type":"text","text":"hola","cache_control":{"type":"ephemeral"}}]
    ), out[0].object.get("content").?);
}

test "default_end workaround: role tool quita content[0] y marca a nivel mensaje" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[{"role":"tool","content":[{"type":"text","text":"resultado"}]}]
    );
    const out = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    // content[0] SIN cache_control ...
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\[{"type":"text","text":"resultado"}]
    ), out[0].object.get("content").?);
    // ... y cache_control en el mensaje
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"type":"ephemeral"}
    ), out[0].object.get("cache_control").?);
}

test "default_end: content null (assistant solo tool_use) -> marca a nivel mensaje" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a, "[{\"role\":\"assistant\",\"content\":null}]");
    const out = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    try std.testing.expect(out[0].object.get("content").? == .null);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"type":"ephemeral"}
    ), out[0].object.get("cache_control").?);
}

test "last_n_messages_offset está deprecado: no tiene efecto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[{"role":"user","content":"a"},{"role":"user","content":"b"}]
    );
    const with_offset = try cache_control.setCacheControl(a, src.array.items, .default_end, 5);
    const without = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    try helpers.expectJsonEq(try helpers.arrayOf(a, without), try helpers.arrayOf(a, with_offset));
}
