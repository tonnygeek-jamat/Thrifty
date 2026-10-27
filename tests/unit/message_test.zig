//! CONTRATO unit:message — helpers de mensajes {role, content, extra} del clon
//! (los "dicts" de mensajes de mini-swe-agent).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const message = miniswe.message;

test "make sin extra produce {role, content} sin llave extra" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try message.make(a, "user", "hola", null);
    try helpers.expectJsonEq(try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"hola\"}"), m);
}

test "make con extra lo incluye" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const extra = try helpers.parseJson(a, "{\"actions\":[{\"command\":\"ls\"}],\"cost\":1.0}");
    const m = try message.make(a, "assistant", "pensando", extra);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"role":"assistant","content":"pensando","extra":{"actions":[{"command":"ls"}],"cost":1.0}}
    ), m);
}

test "accessors: roleOf / contentOf / extraOf / actionsOf / isExit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try helpers.parseJson(a,
        \\{"role":"exit","content":"fin","extra":{"exit_status":"Submitted","submission":"","actions":[{"command":"a"},{"command":"b"}]}}
    );
    try std.testing.expectEqualStrings("exit", message.roleOf(m));
    try std.testing.expectEqualStrings("fin", helpers.str(message.contentOf(m)));
    try std.testing.expect(message.extraOf(m) != null);
    try std.testing.expectEqual(@as(usize, 2), message.actionsOf(m).len);
    try std.testing.expect(message.isExit(m));

    const plain = try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"x\"}");
    try std.testing.expect(message.extraOf(plain) == null);
    try std.testing.expectEqual(@as(usize, 0), message.actionsOf(plain).len);
    try std.testing.expect(!message.isExit(plain));
    try std.testing.expectEqualStrings("user", message.roleOf(plain));
}

test "contentOf devuelve null cuando no hay content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try helpers.parseJson(a, "{\"role\":\"assistant\"}");
    try std.testing.expect(message.contentOf(m) == .null);
}
