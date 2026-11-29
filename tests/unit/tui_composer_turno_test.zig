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


// PNG 1x1 válido mínimo.
const TINY_PNG = [_]u8{
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
    0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
};

const FakeClipboard = struct {
    calls: usize = 0,

    fn capture(ctx: *anyopaque, alloc: std.mem.Allocator) tui.clipboard_image.CaptureError!tui.clipboard_image.Captured {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return .{
            .bytes = alloc.dupe(u8, &TINY_PNG) catch return error.OutOfMemory,
            .media_type = "image/png",
            .path = alloc.dupe(u8, "") catch return error.OutOfMemory,
        };
    }
};

test "composer en turno: pegar con in_delivery_burst activo del event_loop no traba el chat" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const img_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/captura.png", .{tmp.sub_path[0..]});
    try @import("test_helpers").writeFile(alloc, img_path, &TINY_PNG);

    const app = try newApp(alloc);
    defer app.deinit();
    // Simula el estado real cuando event_loop.handle_byte('\r') lanzó el turno:
    // antes del fix, in_delivery_burst seguía en true y dejaba paste.active()
    // comiéndose todas las teclas hasta terminar la tarea activa.
    app.in_delivery_burst = true;

    const paste_seq = try std.fmt.allocPrint(alloc, "\x1b[200~{s}\x1b[201~", .{img_path});
    app.handleTurnInput(paste_seq);
    try testing.expect(!app.paste.active());
    try testing.expectEqualStrings("[Image #1]", app.composer.edit_state.input.items);

    // Sigue escribiendo de inmediato mientras la tarea activa continúa.
    app.handleTurnInput(" mira este error");
    try testing.expectEqualStrings("[Image #1] mira este error", app.composer.edit_state.input.items);
}

test "composer en turno y reposo: Ctrl+V (0x16 y Kitty) y paste vacío pegan imagen sin trabar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var clip: FakeClipboard = .{};
    const app = try tui.app.ThriftyApp.init(alloc, .{
        .clipboard_capture = FakeClipboard.capture,
        .clipboard_ctx = &clip,
    });
    defer app.deinit();

    // 1) En reposo: Ctrl+V crudo (0x16) adjunta [Image #1] y permite seguir escribiendo.
    for ("antes \x16 despues") |b| try app.ingestByte(b);
    try testing.expectEqual(@as(usize, 1), clip.calls);
    try testing.expectEqualStrings("antes [Image #1] despues", app.composer.edit_state.input.items);

    // 2) En tarea activa: Ctrl+V Kitty (ESC[118;5u) adjunta [Image #2] y permite seguir escribiendo.
    try app.composer.edit_state.setText(alloc, "");
    app.thinking = true;
    app.turn_in_flight = true;
    app.in_delivery_burst = true;
    app.handleTurnInput("\x1b[118;5u");
    app.handleTurnInput(" sigue escribiendo");
    try testing.expect(!app.paste.active());
    try testing.expectEqual(@as(usize, 2), clip.calls);
    try testing.expectEqualStrings("[Image #2] sigue escribiendo", app.composer.edit_state.input.items);

    // 3) En tarea activa: bracketed paste vacío (terminal con captura en portapapeles) adjunta [Image #3].
    try app.composer.edit_state.setText(alloc, "");
    app.handleTurnInput("\x1b[200~\x1b[201~");
    app.handleTurnInput(" ok");
    try testing.expect(!app.paste.active());
    try testing.expectEqual(@as(usize, 3), clip.calls);
    try testing.expectEqualStrings("[Image #3] ok", app.composer.edit_state.input.items);
}
