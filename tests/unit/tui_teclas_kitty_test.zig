//! CONTRATO unit:tui-teclas-kitty — los bytes remapeados se enrutan igual
//! que su byte C0 crudo.
const std = @import("std");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
const testing = std.testing;

fn feed(app: *app_mod.ThriftyApp, bytes: []const u8) !void {
    for (bytes) |byte| try app.ingestByte(byte);
}

test "kitty Ctrl+A y modifyOtherKeys mueven el cursor al inicio" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app = try app_mod.ThriftyApp.init(a, .{});
    defer app.deinit();

    try feed(app, "abc\x1b[97;5uX");
    try testing.expectEqualStrings("Xabc", app.composerTextForTesting());

    try app.composer.edit_state.setText(a, "abc");
    try feed(app, "\x1b[27;5;97~X");
    try testing.expectEqualStrings("Xabc", app.composerTextForTesting());
}

test "kitty Ctrl+W y Ctrl+U editan palabras y líneas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app = try app_mod.ThriftyApp.init(a, .{});
    defer app.deinit();

    try feed(app, "abc def\x1b[119;5u");
    try testing.expectEqualStrings("abc ", app.composerTextForTesting());
    try feed(app, "\x1b[117;5u");
    try testing.expectEqualStrings("", app.composerTextForTesting());
}

test "kitty Backspace, Shift+Space y Ctrl+Enter llegan al composer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app = try app_mod.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{"listo"},
    });
    defer app.deinit();

    try feed(app, "ab\x1b[127u");
    try testing.expectEqualStrings("a", app.composerTextForTesting());
    try feed(app, "\x1b[32;2uc");
    try testing.expectEqualStrings("a c", app.composerTextForTesting());
    try feed(app, "\x1b[13;5u");
    try testing.expectEqualStrings("", app.composerTextForTesting());
    try testing.expectEqual(@as(usize, 1), app.stepsUsed());
}

test "kitty Ctrl+C sigue saliendo en reposo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app = try app_mod.ThriftyApp.init(a, .{});
    defer app.deinit();

    try feed(app, "\x1b[99;5u");
    try testing.expect(app.exitRequested());
}
