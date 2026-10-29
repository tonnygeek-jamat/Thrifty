//! CONTRATO unit:json-profundo — una respuesta anidada absurdamente se corta
//! antes de construir y serializar el árbol JSON.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");

const guard = miniswe.models.response_guard;
const actions_toolcall = miniswe.models.actions_toolcall;
const actions_response = miniswe.models.actions_toolcall_response;
const litellm = miniswe.models.litellm;
const exceptions = miniswe.exceptions;
const testing = std.testing;

fn arrays(a: std.mem.Allocator, depth: usize) ![]u8 {
    const out = try a.alloc(u8, depth * 2);
    for (0..depth) |i| {
        out[i] = '[';
        out[out.len - 1 - i] = ']';
    }
    return out;
}

fn toolCall(a: std.mem.Allocator, args: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(a, "name", .{ .string = "bash" });
    try function.put(a, "arguments", .{ .string = args });
    var out: std.json.ObjectMap = .empty;
    try out.put(a, "id", .{ .string = "c1" });
    try out.put(a, "type", .{ .string = "function" });
    try out.put(a, "function", .{ .object = function });
    return .{ .object = out };
}

fn responseCall(a: std.mem.Allocator, args: []const u8) !std.json.Value {
    var out: std.json.ObjectMap = .empty;
    try out.put(a, "type", .{ .string = "function_call" });
    try out.put(a, "call_id", .{ .string = "c1" });
    try out.put(a, "name", .{ .string = "bash" });
    try out.put(a, "arguments", .{ .string = args });
    return .{ .object = out };
}

const FakeTransport = struct {
    body: []const u8,

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: litellm.Request) anyerror!litellm.Response {
        _ = req;
        const self: *FakeTransport = @ptrCast(@alignCast(ctx));
        return .{ .status = 200, .body = try alloc.dupe(u8, self.body) };
    }

    fn runtime(self: *FakeTransport) litellm.Runtime {
        return .{ .transport = .{ .ctx = self, .call = call } };
    }
};

fn userMessages(a: std.mem.Allocator) ![]const std.json.Value {
    var user: std.json.ObjectMap = .empty;
    try user.put(a, "role", .{ .string = "user" });
    try user.put(a, "content", .{ .string = "hola" });
    const out = try a.alloc(std.json.Value, 1);
    out[0] = .{ .object = user };
    return out;
}

test "depthExceeds corta por niveles reales, no por corchetes en strings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(!(try guard.depthExceeds(a, try arrays(a, 64), guard.max_response_depth)));
    try testing.expect(try guard.depthExceeds(a, try arrays(a, 65), guard.max_response_depth));
    try testing.expect(try guard.depthExceeds(a, try arrays(a, 300), guard.max_response_depth));
    try testing.expect(!(try guard.depthExceeds(a, "{\"x\":\"[[[[[[[[[[\"}", guard.max_response_depth)));
    try testing.expectError(error.SyntaxError, guard.parseObject(a, "<html>"));
}

test "un 200 demasiado profundo es ResponseTooDeep con texto legible" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body = try std.fmt.allocPrint(a, "{{\"deep\":{s}}}", .{try arrays(a, 300)});
    var ft = FakeTransport{ .body = body };
    const m = try litellm.LitellmModel.init(a, .{
        .model_name = "openai/fake",
        .cost_tracking = "ignore_errors",
        .search_tool = .bash,
    }, null, ft.runtime());
    var ib = exceptions.InterruptBuffer{};
    try testing.expectError(error.ResponseTooDeep, m.query(a, try userMessages(a), &ib));
    try testing.expectEqualStrings(
        "HTTP 200: response with more than 64 nesting levels.",
        m.lastProviderErrorText(),
    );
}

test "command no string es FormatError en ambos parsers de tool calls" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const nested = try std.fmt.allocPrint(a, "{{\"command\":{s}}}", .{try arrays(a, 300)});
    const calls = [_]std.json.Value{try toolCall(a, nested)};
    const chat = try actions_toolcall.parseToolcallActions(a, &calls, "{{ error }}", null);
    try testing.expect(chat == .format_error);
    try testing.expect(std.mem.indexOf(u8, helpers.str(chat.format_error.object.get("content").?), "must be a string") != null);

    const response_calls = [_]std.json.Value{try responseCall(a, nested)};
    const response = try actions_response.parseToolcallActionsResponse(a, &response_calls, "{{ error }}", null);
    try testing.expect(response == .format_error);
    const content = helpers.str(response.format_error.object.get("content").?.array.items[0].object.get("text").?);
    try testing.expect(std.mem.indexOf(u8, content, "must be a string") != null);
}

test "command numérico también se rechaza sin ejecutar nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const calls = [_]std.json.Value{try toolCall(a, "{\"command\":5}")};
    const out = try actions_toolcall.parseToolcallActions(a, &calls, "{{ error }}", null);
    try testing.expect(out == .format_error);
    try testing.expectEqualStrings(
        "The 'command' argument in bash tool call must be a string.",
        helpers.str(out.format_error.object.get("content").?),
    );
}
