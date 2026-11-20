//! CONTRATO unit:error-json-toolcall — un tool call con JSON roto reporta la
//! causa y la posición exacta, no un «Expecting value» genérico.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");

const actions = miniswe.models.actions_toolcall;
const responses = miniswe.models.actions_toolcall_response;

fn chatCall(a: std.mem.Allocator, name: []const u8, args: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(a, "name", .{ .string = name });
    try function.put(a, "arguments", .{ .string = args });
    var call: std.json.ObjectMap = .empty;
    try call.put(a, "id", .{ .string = "c1" });
    try call.put(a, "type", .{ .string = "function" });
    try call.put(a, "function", .{ .object = function });
    return .{ .object = call };
}

fn responseCall(a: std.mem.Allocator, args: []const u8) !std.json.Value {
    var call: std.json.ObjectMap = .empty;
    try call.put(a, "type", .{ .string = "function_call" });
    try call.put(a, "call_id", .{ .string = "c1" });
    try call.put(a, "name", .{ .string = "bash" });
    try call.put(a, "arguments", .{ .string = args });
    return .{ .object = call };
}

test "JSON truncado reporta causa, línea y columna en chat completions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const calls = [_]std.json.Value{try chatCall(a, "bash", "{\"command\": \"echo broken")};
    const out = try actions.parseToolcallActions(a, &calls, "{{ error }}", null);
    try std.testing.expect(out == .format_error);
    const text = helpers.str(out.format_error.object.get("content").?);
    try std.testing.expect(std.mem.startsWith(u8, text, "Error parsing tool call arguments: "));
    try std.testing.expect(std.mem.indexOf(u8, text, "unexpected end of input") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "line 1 column 25 (char 24)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Missing 'command' argument in bash tool call.") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "."));
}

test "escape inválido reporta syntax error y posición" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const calls = [_]std.json.Value{try chatCall(a, "bash", "{\"command\":\"a\\$\"}")};
    const out = try actions.parseToolcallActions(a, &calls, "{{ error }}", null);
    const text = helpers.str(out.format_error.object.get("content").?);
    try std.testing.expect(std.mem.indexOf(u8, text, "invalid JSON syntax") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "line 1 column 15 (char 14)") != null);
}

test "el camino responses API comparte el diagnóstico exacto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const calls = [_]std.json.Value{try responseCall(a, "{\"command\": \"echo broken")};
    const out = try responses.parseToolcallActionsResponse(a, &calls, "{{ error }}", null);
    try std.testing.expect(out == .format_error);
    const text = helpers.str(out.format_error.object.get("content").?.array.items[0].object.get("text").?);
    try std.testing.expect(std.mem.indexOf(u8, text, "unexpected end of input") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "line 1 column 25 (char 24)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Missing 'command' argument in bash tool call.") != null);
}

test "Grepy con JSON roto también recibe la posición" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const calls = [_]std.json.Value{try chatCall(a, "Grepy", "{\"query\": \"exact")};
    const out = try actions.parseToolcallActions(a, &calls, "{{ error }}", null);
    const text = helpers.str(out.format_error.object.get("content").?);
    try std.testing.expect(std.mem.indexOf(u8, text, "unexpected end of input") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "line 1 column 17 (char 16)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Invalid Grepy arguments:") != null);
}

test "JSON válido sigue produciendo una acción" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const calls = [_]std.json.Value{try chatCall(a, "bash", "{\"command\":\"echo ok\"}")};
    const out = try actions.parseToolcallActions(a, &calls, "{{ error }}", null);
    try std.testing.expect(out == .actions);
    try std.testing.expectEqualStrings("echo ok", helpers.str(out.actions[0].object.get("command").?));
}

test "format_error template maneja MAX_TOKENS y MALFORMED_FUNCTION_CALL de Gemini" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tpl = miniswe.tui.format_error.default_template;
    var max_kw: std.json.ObjectMap = .empty;
    try max_kw.put(a, "finish_reason", .{ .string = "MAX_TOKENS" });
    const out_max = try actions.parseToolcallActions(a, &.{}, tpl, .{ .object = max_kw });
    try std.testing.expect(out_max == .format_error);
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(out_max.format_error.object.get("content").?), "output token limit (finish_reason=MAX_TOKENS)") != null);

    var mf_kw: std.json.ObjectMap = .empty;
    try mf_kw.put(a, "finish_reason", .{ .string = "MALFORMED_FUNCTION_CALL" });
    const out_mf = try actions.parseToolcallActions(a, &.{}, tpl, .{ .object = mf_kw });
    try std.testing.expect(out_mf == .format_error);
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(out_mf.format_error.object.get("content").?), "tool call was malformed (finish_reason=MALFORMED_FUNCTION_CALL)") != null);
}
