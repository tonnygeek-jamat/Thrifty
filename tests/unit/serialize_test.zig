//! CONTRATO unit:serialize — clon exacto de minisweagent/utils/serialize.py
//! (recursive_merge + UNSET). Espejo de tests/utils/test_serialize.py.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const serialize = miniswe.serialize;

fn merge(alloc: std.mem.Allocator, dicts: []const ?std.json.Value) !std.json.Value {
    return serialize.recursiveMerge(alloc, dicts);
}

test "recursiveMerge sin argumentos devuelve objeto vacío" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{});
    try helpers.expectJsonEq(try helpers.parseJson(a, "{}"), result);
}

test "recursiveMerge con un solo diccionario devuelve copia" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{try helpers.parseJson(a, "{\"a\":1,\"b\":2}")});
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":1,\"b\":2}"), result);
}

test "los diccionarios posteriores pisan los anteriores" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":1,\"b\":2}"),
        try helpers.parseJson(a, "{\"b\":3,\"c\":4}"),
    });
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":1,\"b\":3,\"c\":4}"), result);
}

test "merge recursivo de diccionarios anidados" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":{\"x\":1,\"y\":2},\"b\":3}"),
        try helpers.parseJson(a, "{\"a\":{\"y\":3,\"z\":4},\"c\":5}"),
    });
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"a\":{\"x\":1,\"y\":3,\"z\":4},\"b\":3,\"c\":5}"),
        result,
    );
}

test "merge profundo de varios niveles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":{\"b\":{\"c\":1,\"d\":2}}}"),
        try helpers.parseJson(a, "{\"a\":{\"b\":{\"d\":3,\"e\":4}}}"),
    });
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"a\":{\"b\":{\"c\":1,\"d\":3,\"e\":4}}}"),
        result,
    );
}

test "no-dict pisa a dict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":{\"x\":1,\"y\":2}}"),
        try helpers.parseJson(a, "{\"a\":\"string\"}"),
    });
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":\"string\"}"), result);
}

test "dict pisa a no-dict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":\"string\"}"),
        try helpers.parseJson(a, "{\"a\":{\"x\":1,\"y\":2}}"),
    });
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":{\"x\":1,\"y\":2}}"), result);
}

test "múltiples diccionarios en cadena" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":1,\"b\":2}"),
        try helpers.parseJson(a, "{\"b\":3,\"c\":4}"),
        try helpers.parseJson(a, "{\"c\":5,\"d\":6}"),
    });
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":1,\"b\":3,\"c\":5,\"d\":6}"), result);
}

test "múltiples diccionarios anidados: gana el último" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":{\"x\":1,\"y\":2}}"),
        try helpers.parseJson(a, "{\"a\":{\"y\":3,\"z\":4}}"),
        try helpers.parseJson(a, "{\"a\":{\"z\":5,\"w\":6}}"),
    });
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"a\":{\"x\":1,\"y\":3,\"z\":5,\"w\":6}}"),
        result,
    );
}

test "tipos mixtos: null como VALOR se conserva" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"int\":1,\"str\":\"hello\",\"list\":[1,2],\"dict\":{\"a\":1}}"),
        try helpers.parseJson(a, "{\"int\":2,\"bool\":true,\"none\":null,\"dict\":{\"b\":2}}"),
    });
    try helpers.expectJsonEq(
        try helpers.parseJson(a, "{\"int\":2,\"str\":\"hello\",\"list\":[1,2],\"bool\":true,\"none\":null,\"dict\":{\"a\":1,\"b\":2}}"),
        result,
    );
}

test "las listas se pisan, no se fusionan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"list\":[1,2,3]}"),
        try helpers.parseJson(a, "{\"list\":[4,5]}"),
    });
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"list\":[4,5]}"), result);
}

test "diccionarios anidados vacíos en cualquier dirección" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r1 = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":{}}"),
        try helpers.parseJson(a, "{\"a\":{\"x\":1}}"),
    });
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":{\"x\":1}}"), r1);
    const r2 = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":{\"x\":1}}"),
        try helpers.parseJson(a, "{\"a\":{}}"),
    });
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":{\"x\":1}}"), r2);
}

test "estructura compleja anidada" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a,
            \\{"config":{"server":{"host":"localhost","port":8080},"debug":true},"data":[1,2,3]}
        ),
        try helpers.parseJson(a,
            \\{"config":{"server":{"port":9090,"ssl":true},"log_level":"info"},"extra":"value"}
        ),
    });
    try helpers.expectJsonEq(
        try helpers.parseJson(a,
            \\{"config":{"server":{"host":"localhost","port":9090,"ssl":true},"debug":true,"log_level":"info"},"data":[1,2,3],"extra":"value"}
        ),
        result,
    );
}

test "los diccionarios originales no se modifican" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d1 = try helpers.parseJson(a, "{\"a\":{\"x\":1}}");
    var d2 = try helpers.parseJson(a, "{\"a\":{\"y\":2}}");
    const snapshot1 = try helpers.parseJson(a, "{\"a\":{\"x\":1}}");
    const snapshot2 = try helpers.parseJson(a, "{\"a\":{\"y\":2}}");
    _ = try merge(a, &[_]?std.json.Value{ d1, d2 });
    try helpers.expectJsonEq(snapshot1, d1);
    try helpers.expectJsonEq(snapshot2, d2);
    _ = &d1;
    _ = &d2;
}

test "diccionarios null se saltan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r1 = try merge(a, &[_]?std.json.Value{null});
    try helpers.expectJsonEq(try helpers.parseJson(a, "{}"), r1);
    const r2 = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":1}"),
        null,
        try helpers.parseJson(a, "{\"b\":2}"),
    });
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":1,\"b\":2}"), r2);
    const r3 = try merge(a, &[_]?std.json.Value{
        null,
        try helpers.parseJson(a, "{\"a\":1}"),
        null,
        try helpers.parseJson(a, "{\"b\":2}"),
        null,
    });
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":1,\"b\":2}"), r3);
}

test "valores UNSET se descartan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const U = serialize.unset();

    // {"a": 1, "b": UNSET} -> {"a": 1}
    var o1: std.json.ObjectMap = .empty;
    try o1.put(a, "a", std.json.Value{ .integer = 1 });
    try o1.put(a, "b", U);
    const r1 = try merge(a, &[_]?std.json.Value{std.json.Value{ .object = o1 }});
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":1}"), r1);

    // {"a": 1} + {"a": UNSET, "b": 2} -> {"a": 1, "b": 2}
    var o2: std.json.ObjectMap = .empty;
    try o2.put(a, "a", U);
    try o2.put(a, "b", std.json.Value{ .integer = 2 });
    const r2 = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":1}"),
        std.json.Value{ .object = o2 },
    });
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":1,\"b\":2}"), r2);
}

test "UNSET anidados se descartan (caso task=None de mini.py)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const U = serialize.unset();

    // {"run": {"task": UNSET}} -> {"run": {}}
    var t1: std.json.ObjectMap = .empty;
    try t1.put(a, "task", U);
    var r1o: std.json.ObjectMap = .empty;
    try r1o.put(a, "run", std.json.Value{ .object = t1 });
    const r1 = try merge(a, &[_]?std.json.Value{std.json.Value{ .object = r1o }});
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"run\":{}}"), r1);

    // {"a":1} + {"run": {"task": UNSET}} -> {"a":1, "run": {}}
    const r2 = try merge(a, &[_]?std.json.Value{
        try helpers.parseJson(a, "{\"a\":1}"),
        std.json.Value{ .object = r1o },
    });
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":1,\"run\":{}}"), r2);

    // {"a": {"b": {"c": UNSET}}} -> {"a": {"b": {}}}
    var c: std.json.ObjectMap = .empty;
    try c.put(a, "c", U);
    var b: std.json.ObjectMap = .empty;
    try b.put(a, "b", std.json.Value{ .object = c });
    var ao: std.json.ObjectMap = .empty;
    try ao.put(a, "a", std.json.Value{ .object = b });
    const r3 = try merge(a, &[_]?std.json.Value{std.json.Value{ .object = ao }});
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"a\":{\"b\":{}}}"), r3);

    // mezcla: {"run": {"task": UNSET, "other": "value"}} -> {"run": {"other": "value"}}
    var t2: std.json.ObjectMap = .empty;
    try t2.put(a, "task", U);
    try t2.put(a, "other", std.json.Value{ .string = "value" });
    var r4o: std.json.ObjectMap = .empty;
    try r4o.put(a, "run", std.json.Value{ .object = t2 });
    const r4 = try merge(a, &[_]?std.json.Value{std.json.Value{ .object = r4o }});
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"run\":{\"other\":\"value\"}}"), r4);
}

test "isUnset reconoce el centinela y nada más" {
    const U = serialize.unset();
    try std.testing.expect(serialize.isUnset(U));
    try std.testing.expect(!serialize.isUnset(std.json.Value{ .null = {} }));
    try std.testing.expect(!serialize.isUnset(std.json.Value{ .string = "normal" }));
    try std.testing.expect(!serialize.isUnset(std.json.Value{ .integer = 0 }));
}
