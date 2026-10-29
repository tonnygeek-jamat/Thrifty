//! CONTRATO unit:tui-composer-turno — el composer activo durante el turno usa
//! el mismo decoder que en reposo; Enter encola steering, no un turno nuevo.
const std = @import("std");
const tui = @import("miniswe").tui;
const testing = std.testing;

fn newApp(alloc: std.mem.Allocator) !*tui.app.ThriftyApp {
    const app = try tui.app.ThriftyApp.init(alloc, .{});
    app.thinking = true;
    app.turn_in_flight = true;
    return app;
}

test "composer en turno: edición completa con atajos y saltos de línea" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try newApp(alloc);
    defer app.deinit();

    app.handleTurnInput("uno\x1b\rdos");
    try testing.expectEqualStrings("uno\ndos", app.composer.edit_state.input.items);
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());

    app.handleTurnInput("\x01X");
    try testing.expectEqualStrings("uno\nXdos", app.composer.edit_state.input.items);

    try app.composer.edit_state.setText(alloc, "abc");
    app.handleTurnInput("\x15");
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);

    app.handleTurnInput("abc\x08");
    try testing.expectEqualStrings("ab", app.composer.edit_state.input.items);

    app.handleTurnInput("\x1b[13;2u");
    try testing.expectEqualStrings("ab\n", app.composer.edit_state.input.items);
}

test "composer en turno: Enter es steering" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try newApp(alloc);
    defer app.deinit();

    app.handleTurnInput("corrige\r");
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);

    app.handleTurnInput("   \r");
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);
}

test "composer en turno: Esc kitty y Ctrl+C kitty cancelan" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try newApp(alloc);
    defer app.deinit();

    app.handleTurnInput("\x1b[27u");
    try testing.expect(app.cancel_requested);

    const app2 = try newApp(alloc);
    defer app2.deinit();
    app2.handleTurnInput("\x1b[99;5u\x1b[99;5u");
    try testing.expect(app2.cancel_requested);
}

test "composer en turno: paste partido no encola steering" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try newApp(alloc);
    defer app.deinit();

    app.handleTurnInput("\x1b[200~uno\r");
    app.handleTurnInput("dos\x1b[201~");
    try testing.expectEqualStrings("uno\ndos", app.composer.edit_state.input.items);
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
}

test "composer en turno: ESC del paste en el borde 512 no cancela" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try newApp(alloc);
    defer app.deinit();

    const payload = try alloc.alloc(u8, 506);
    @memset(payload, 'x');
    app.handleTurnInput("\x1b[200~");
    app.handleTurnInput(payload);
    app.handleTurnInput("\x1b[201~");
    try testing.expectEqual(@as(usize, 506), app.composer.edit_state.input.items.len);
    try testing.expect(!app.cancel_requested);
    try testing.expectEqual(@as(usize, 0), app.steeringCountForTesting());
}

test "composer en turno: Ctrl+_ borra el carácter Unicode completo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try newApp(alloc);
    defer app.deinit();

    app.handleTurnInput("á");
    app.handleTurnInput("\x1f");
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);
}
