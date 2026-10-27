//! CONTRATO unit:content-string — clon exacto de minisweagent/models/utils/content_string.py
//! (get_content_string: extraer texto mostrable de cualquier formato de mensaje).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const content_string = miniswe.models.content_string;

fn cs(alloc: std.mem.Allocator, src: []const u8) ![]const u8 {
    return content_string.getContentString(alloc, try helpers.parseJson(alloc, src));
}

test "chat tradicional: content string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("plain text", try cs(a, "{\"content\":\"plain text\"}"));
}

test "observación JSON con returncode -> pares <clave>\\nvalor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "<returncode>\n0\n<output>\nx",
        try cs(a, "{\"content\":\"{\\\"returncode\\\": 0, \\\"output\\\": \\\"x\\\"}\"}"),
    );
}

test "content multimodal: lista de bloques text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "a\n\nb",
        try cs(a, "{\"content\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"text\",\"text\":\"b\"}]}"),
    );
}

test "anthropic tool_use -> bloque ``` con el command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "```\nls -la\n```",
        try cs(a, "{\"content\":[{\"type\":\"tool_use\",\"input\":{\"command\":\"ls -la\"}}]}"),
    );
}

test "anthropic tool_use con input sin command -> json del input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "```\n{\"a\": 1}\n```",
        try cs(a, "{\"content\":[{\"type\":\"tool_use\",\"input\":{\"a\":1}}]}"),
    );
}

test "anthropic tool_result -> content como observación" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "<returncode>\n1\n<output>\nbad",
        try cs(a, "{\"content\":[{\"type\":\"tool_result\",\"content\":\"{\\\"returncode\\\": 1, \\\"output\\\": \\\"bad\\\"}\"}]}"),
    );
}

test "tool_calls estilo OpenAI: arguments JSON con command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "```\necho hi\n```",
        try cs(a, "{\"tool_calls\":[{\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\": \\\"echo hi\\\"}\"}}]}"),
    );
}

test "tool_calls con arguments no-JSON cae al bloque crudo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "```\nnotjson\n```",
        try cs(a, "{\"tool_calls\":[{\"function\":{\"name\":\"bash\",\"arguments\":\"notjson\"}}]}"),
    );
}

test "Responses API: output con message + function_call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "hola\n\n```\nls\n```",
        try cs(a,
            \\{"output":[
            \\  {"type":"message","content":[{"type":"output_text","text":"hola"}]},
            \\  {"type":"function_call","arguments":"{\"command\": \"ls\"}"}
            \\]}
        ),
    );
}

test "content null sin tool_calls -> string vacío" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", try cs(a, "{\"role\":\"assistant\",\"content\":null}"));
}

test "content string + tool_calls se unen con \\n\\n" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "pensando\n\n```\nls\n```",
        try cs(a,
            \\{"content":"pensando","tool_calls":[{"function":{"name":"bash","arguments":"{\"command\": \"ls\"}"}}]}
        ),
    );
}

test "items de lista sin type/text se ignoran" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "solo esto",
        try cs(a, "{\"content\":[\"string suelto\",{\"type\":\"text\",\"text\":\"solo esto\"},{\"otra\":\"cosa\"}]}"),
    );
}
