//! CONTRATO unit:multimodal — clon exacto de minisweagent/models/utils/openai_multimodal.py
//! (DEFAULT_MULTIMODAL_REGEX + expand_multimodal_content).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const multimodal = miniswe.models.openai_multimodal;

test "DEFAULT_MULTIMODAL_REGEX exacto" {
    try std.testing.expectEqualStrings(
        "(?s)<MSWEA_MULTIMODAL_CONTENT><CONTENT_TYPE>(.+?)</CONTENT_TYPE>(.+?)</MSWEA_MULTIMODAL_CONTENT>",
        multimodal.default_multimodal_regex,
    );
}

test "sin matches -> [{type:text, content original}]" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try multimodal.expandMultimodalContent(a, .{ .string = "sin tags" }, multimodal.default_multimodal_regex);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\[{"type":"text","text":"sin tags"}]
    ), out);
}

test "match image_url -> partes texto/imagen/texto con grupos strippados" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "antes <MSWEA_MULTIMODAL_CONTENT><CONTENT_TYPE>image_url</CONTENT_TYPE>\n  data:image/png;base64,AAA  \n</MSWEA_MULTIMODAL_CONTENT> después";
    const out = try multimodal.expandMultimodalContent(a, .{ .string = src }, multimodal.default_multimodal_regex);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\[
        \\  {"type":"text","text":"antes "},
        \\  {"type":"image_url","image_url":{"url":"data:image/png;base64,AAA"}},
        \\  {"type":"text","text":" después"}
        \\]
    ), out);
}

test "contenido multimedia al inicio/fin sin texto sobrante" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "<MSWEA_MULTIMODAL_CONTENT><CONTENT_TYPE>image_url</CONTENT_TYPE>x</MSWEA_MULTIMODAL_CONTENT>";
    const out = try multimodal.expandMultimodalContent(a, .{ .string = src }, multimodal.default_multimodal_regex);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\[{"type":"image_url","image_url":{"url":"x"}}]
    ), out);
}

test "patrón vacío devuelve el valor sin tocar (string sigue string)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try multimodal.expandMultimodalContent(a, .{ .string = "texto plano" }, "");
    try std.testing.expect(out == .string);
    try std.testing.expectEqualStrings("texto plano", helpers.str(out));
}

test "expande dentro de mensajes (dict con content) recursivamente" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msg = try helpers.parseJson(a,
        \\{"role":"user","content":"mira <MSWEA_MULTIMODAL_CONTENT><CONTENT_TYPE>image_url</CONTENT_TYPE>img1</MSWEA_MULTIMODAL_CONTENT>"}
    );
    const out = try multimodal.expandMultimodalContent(a, msg, multimodal.default_multimodal_regex);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"role":"user","content":[
        \\  {"type":"text","text":"mira "},
        \\  {"type":"image_url","image_url":{"url":"img1"}}
        \\]}
    ), out);
}

test "expande listas de mensajes recursivamente" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = try helpers.parseJson(a,
        \\[{"content":"a <MSWEA_MULTIMODAL_CONTENT><CONTENT_TYPE>image_url</CONTENT_TYPE>i1</MSWEA_MULTIMODAL_CONTENT>"}]
    );
    const out = try multimodal.expandMultimodalContent(a, msgs, multimodal.default_multimodal_regex);
    try std.testing.expect(out == .array);
    const inner = out.array.items[0].object.get("content").?;
    try std.testing.expect(inner == .array);
    try std.testing.expectEqualStrings("image_url", helpers.str(inner.array.items[1].object.get("type").?));
}

test "dict sin content se devuelve tal cual" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try helpers.parseJson(a, "{\"role\":\"user\"}");
    const out = try multimodal.expandMultimodalContent(a, d, multimodal.default_multimodal_regex);
    try helpers.expectJsonEq(d, out);
}

test "tipo de contenido desconocido se DESCARTA (no agrega bloque)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "Text <MSWEA_MULTIMODAL_CONTENT><CONTENT_TYPE>unknown_type</CONTENT_TYPE>data</MSWEA_MULTIMODAL_CONTENT> more";
    const out = try multimodal.expandMultimodalContent(a, .{ .string = src }, multimodal.default_multimodal_regex);
    // solo queda el texto de antes y de después; el bloque desconocido no genera nada
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\[{"type":"text","text":"Text "},{"type":"text","text":" more"}]
    ), out);
}

test "formatMessage del modelo aplica multimodal_regex (espejo de test_multimodal.py)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const outs = std.json.Array.init(a);
    const m = try miniswe.models.test_models.DeterministicModel.init(a, .{
        .outputs = outs.items,
        .multimodal_regex = multimodal.default_multimodal_regex,
    });
    const msg = try m.formatMessage(a, "user", "Hello <MSWEA_MULTIMODAL_CONTENT><CONTENT_TYPE>image_url</CONTENT_TYPE>image.png</MSWEA_MULTIMODAL_CONTENT>", null);
    try std.testing.expectEqualStrings("user", helpers.str(msg.object.get("role").?));
    const content = msg.object.get("content").?;
    try std.testing.expect(content == .array);
    try std.testing.expectEqual(@as(usize, 2), content.array.items.len);
    try std.testing.expectEqualStrings("text", helpers.str(content.array.items[0].object.get("type").?));
    try std.testing.expectEqualStrings("image_url", helpers.str(content.array.items[1].object.get("type").?));

    // sin multimodal_regex: el dict se devuelve tal cual
    const m2 = try miniswe.models.test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const msg2 = try m2.formatMessage(a, "user", "Hello world", null);
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"Hello world\"}"), msg2);
}
