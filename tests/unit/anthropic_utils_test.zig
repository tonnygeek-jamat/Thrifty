//! CONTRATO unit:anthropic-utils — clon exacto de
//! minisweagent/models/utils/anthropic_utils.py (_reorder_anthropic_thinking_blocks).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const anthropic_utils = miniswe.models.anthropic_utils;

test "thinking va antes que los demás bloques en mensajes assistant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[
        \\  {"role":"assistant","content":[
        \\    {"type":"text","text":"respuesta"},
        \\    {"type":"thinking","thinking":"razonamiento"}
        \\  ]}
        \\]
    );
    const out = try anthropic_utils.reorderAnthropicThinkingBlocks(a, src.array.items);
    const content = out[0].object.get("content").?;
    try std.testing.expectEqualStrings("thinking", helpers.str(content.array.items[0].object.get("type").?));
    try std.testing.expectEqualStrings("text", helpers.str(content.array.items[1].object.get("type").?));
}

test "redacted_thinking también se adelanta, manteniendo el orden relativo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[
        \\  {"role":"assistant","content":[
        \\    {"type":"text","text":"r"},
        \\    {"type":"redacted_thinking","data":"x"},
        \\    {"type":"thinking","thinking":"t"}
        \\  ]}
        \\]
    );
    const out = try anthropic_utils.reorderAnthropicThinkingBlocks(a, src.array.items);
    const content = out[0].object.get("content").?;
    try std.testing.expectEqualStrings("thinking", helpers.str(content.array.items[0].object.get("type").?));
    try std.testing.expectEqualStrings("redacted_thinking", helpers.str(content.array.items[1].object.get("type").?));
    try std.testing.expectEqualStrings("text", helpers.str(content.array.items[2].object.get("type").?));
}

test "solo thinking -> se agrega bloque text vacío al final" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[{"role":"assistant","content":[{"type":"thinking","thinking":"t"}]}]
    );
    const out = try anthropic_utils.reorderAnthropicThinkingBlocks(a, src.array.items);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\[{"type":"thinking","thinking":"t"},{"type":"text","text":""}]
    ), out[0].object.get("content").?);
}

test "mensajes no-assistant no se tocan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[{"role":"user","content":[{"type":"thinking","thinking":"t"},{"type":"text","text":"x"}]}]
    );
    const out = try anthropic_utils.reorderAnthropicThinkingBlocks(a, src.array.items);
    try helpers.expectJsonEq(src.array.items[0], out[0]);
}

test "assistant con content string o sin thinking queda igual" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try helpers.parseJson(a,
        \\[
        \\  {"role":"assistant","content":"texto plano"},
        \\  {"role":"assistant","content":[{"type":"text","text":"a"},{"type":"tool_use","id":"1","input":{}}]}
        \\]
    );
    const out = try anthropic_utils.reorderAnthropicThinkingBlocks(a, src.array.items);
    try helpers.expectJsonEq(src.array.items[0], out[0]);
    try helpers.expectJsonEq(src.array.items[1], out[1]);
}
