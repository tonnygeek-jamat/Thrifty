//! CONTRATO unit:cache-control — clon de minisweagent/models/utils/cache_control.py
//! (set_cache_control mode default_end: limpiar todas las marcas y poner la de
//! la cola en el último mensaje, con el workaround para role=tool y contenido
//! null). Desviación deliberada del clon: si el primer mensaje es el system
//! prompt del arnés, también lleva un punto de cache — es el prefijo estable
//! que sobrevive cuando la cola se reescribe (poda de imágenes, compactación).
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

// Breakpoint de cabeza: el system prompt del arnés es política estable, así
// que merece su propio punto de cache. Con sólo el breakpoint de la cola, la
// poda de imágenes o una compactación reescriben la cola y el proveedor vuelve
// a escribir el prefijo completo; con la cabeza marcada, ese tramo sobrevive.

test "default_end: la cabeza (system) lleva su breakpoint y el último mensaje el suyo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a, "[{\"role\":\"system\",\"content\":\"reglas del arnés\"}," ++
        "{\"role\":\"user\",\"content\":\"u1\"}," ++
        "{\"role\":\"assistant\",\"content\":\"a1\"}," ++
        "{\"role\":\"user\",\"content\":\"u2\"}]");
    const out = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    try std.testing.expectEqual(@as(usize, 4), out.len);
    // Cabeza: string -> lista con su propia marca.
    try helpers.expectJsonEq(try helpers.parseJson(a, "[{\"type\":\"text\",\"text\":\"reglas del arnés\",\"cache_control\":{\"type\":\"ephemeral\"}}]"), out[0].object.get("content").?);
    // Medio: intacto.
    try std.testing.expectEqualStrings("u1", helpers.str(out[1].object.get("content").?));
    try std.testing.expectEqualStrings("a1", helpers.str(out[2].object.get("content").?));
    try std.testing.expect(out[1].object.get("cache_control") == null);
    try std.testing.expect(out[2].object.get("cache_control") == null);
    // Cola: como siempre.
    try helpers.expectJsonEq(try helpers.parseJson(a, "[{\"type\":\"text\",\"text\":\"u2\",\"cache_control\":{\"type\":\"ephemeral\"}}]"), out[3].object.get("content").?);
}

test "default_end: un system solo recibe UNA marca (cabeza y cola coinciden)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a, "[{\"role\":\"system\",\"content\":\"reglas\"}]");
    const out = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try helpers.expectJsonEq(try helpers.parseJson(a, "[{\"type\":\"text\",\"text\":\"reglas\",\"cache_control\":{\"type\":\"ephemeral\"}}]"), out[0].object.get("content").?);
}

test "default_end: aplicar dos veces no acumula marcas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a, "[{\"role\":\"system\",\"content\":\"reglas\"},{\"role\":\"user\",\"content\":\"u1\"}]");
    const once = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    const twice = try cache_control.setCacheControl(a, once, .default_end, 0);
    try helpers.expectJsonEq(try helpers.arrayOf(a, once), try helpers.arrayOf(a, twice));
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

// ---------- Peticiones que no deben dejar nada escrito en el cache ----------
//
// El resumen de una compactación que va como transcripción es un request de
// un solo uso: su prefijo no vuelve a pedirse. Marcarlo hacía que el
// proveedor lo ESCRIBIERA en cache (25% más caro) para nada.

test "marcadores apagados: default_end no marca nada; encendidos de nuevo, marca como siempre" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[{"role":"system","content":"reglas"},{"role":"user","content":"u1"},{"role":"assistant","content":"a1"},{"role":"user","content":"resume esto"}]
    );

    cache_control.setMarkersOff(true);
    const off = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    cache_control.setMarkersOff(false);
    try std.testing.expectEqual(@as(usize, 4), off.len);
    const off_json = try std.json.Stringify.valueAlloc(a, try helpers.arrayOf(a, off), .{});
    try std.testing.expect(std.mem.indexOf(u8, off_json, "cache_control") == null);
    // El contenido viaja tal cual (sin promoverlo a bloques).
    try std.testing.expectEqualStrings("resume esto", helpers.str(off[3].object.get("content").?));
    try std.testing.expectEqualStrings("reglas", helpers.str(off[0].object.get("content").?));

    const on = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    const on_json = try std.json.Stringify.valueAlloc(a, try helpers.arrayOf(a, on), .{});
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, on_json, "cache_control"));
}

test "marcadores apagados: una marca que ya traía el mensaje también se quita" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[{"role":"user","content":[{"type":"text","text":"viejo","cache_control":{"type":"ephemeral"}}]},{"role":"user","content":"nuevo"}]
    );
    cache_control.setMarkersOff(true);
    defer cache_control.setMarkersOff(false);
    const out = try cache_control.setCacheControl(a, src.array.items, .default_end, 0);
    const json = try std.json.Stringify.valueAlloc(a, try helpers.arrayOf(a, out), .{});
    try std.testing.expect(std.mem.indexOf(u8, json, "cache_control") == null);
}
