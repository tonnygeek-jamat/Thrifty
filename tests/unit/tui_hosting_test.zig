//! CONTRATO unit:tui-hosting (v3, PLAN_CARCASA C6) — ThriftyApp aloja al
//! agente de Thrifty dentro de la carcasa TUI REAL de fx: la línea la
//! gobierna el composer verbatim (core/input), el transcript lo escribe el
//! TranscriptRuntime verbatim (writeUserPromptCard/writeTranscript), el
//! event loop es el verbatim de fx y el frame lleva las rows del footer fx
//! (composeFooterFrame). REESCRITURA autorizada: ledger #26 ("ok hazlo solo
//! no olvides registrarlo"); los pins de formato improvisado de v2 ("> x" /
//! "< y" en un buffer propio) migran al contenido del pipeline real.
const std = @import("std");
const miniswe = @import("miniswe");

const tui = miniswe.tui;
const app_mod = tui.app;

/// Terminal falso (mismo comportamiento que el del contrato tui-shell):
/// sirve líneas una por lectura y luego deja leer EOF.
const FakeTerminal = struct {
    lines: []const []const u8,
    idx: usize = 0,

    pub fn pollInput(self: *FakeTerminal, timeout_ms: i32) !tui.shell_runtime.PollResult {
        _ = timeout_ms;
        if (self.idx <= self.lines.len) return .{ .readable = true };
        return .{ .hung_up = true };
    }

    pub fn read(self: *FakeTerminal, out: []u8) !usize {
        if (self.idx >= self.lines.len) return 0;
        const line = self.lines[self.idx];
        self.idx += 1;
        const n = @min(out.len, line.len);
        @memcpy(out[0..n], line[0..n]);
        return n;
    }
};

test "ThriftyApp aloja una conversación: submit → paso del agente → transcript + frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try app_mod.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{"listo desde el modelo"},
        .cwd = "/tmp",
    });
    defer app.deinit();

    var should_exit = false;
    var term = FakeTerminal{ .lines = &.{"hola\n"} };

    const cause = try tui.event_loop.run(&term, &should_exit, 0, app.callbacks(&should_exit));
    try std.testing.expectEqual(tui.event_loop.ExitCause.input_closed, cause);

    // El transcript REAL registra el turno completo: la entrada del usuario
    // (prompt card) y la respuesta del modelo (writeTranscript).
    const text = try app.transcriptTextForTesting(a);
    try std.testing.expect(std.mem.indexOf(u8, text, "hola") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "listo desde el modelo") != null);

    // La conversación lleva el turno del usuario: el query NO sale con la
    // lista de mensajes vacía (regresión del modelo real). Orden pineado.
    try std.testing.expectEqual(@as(usize, 2), app.messages.items.len);
    try std.testing.expectEqualStrings("user", app.messages.items[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("hola", app.messages.items[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("assistant", app.messages.items[1].object.get("role").?.string);

    // El EOF con entrada procesada provoca el commit final: el frame lleva
    // las rows del footer fx (la fila de estado "ask · <modelo>").
    const frame = app.frameBytes();
    try std.testing.expect(frame.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, frame, "ask") != null);

    // La sesión no terminó por petición propia.
    try std.testing.expect(!app.exitRequested());
}

test "un submit produce exactamente un query (Enter crudo \\r)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try app_mod.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{ "primera", "segunda" },
        .cwd = "/tmp",
    });
    defer app.deinit();

    var should_exit = false;
    const cb = app.callbacks(&should_exit);

    for ("eco\r") |b| try cb.handle_byte(cb.ctx, b);

    const text = try app.transcriptTextForTesting(a);
    try std.testing.expect(std.mem.indexOf(u8, text, "eco") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "primera") != null);
    // UN query por submit: la segunda respuesta programada no se consumió.
    try std.testing.expect(std.mem.indexOf(u8, text, "segunda") == null);
}

test "ThriftyApp: /exit termina la sesión con requested_exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try app_mod.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{"una respuesta"},
        .cwd = "/tmp",
    });
    defer app.deinit();

    var should_exit = false;
    var term = FakeTerminal{ .lines = &.{ "hola\n", "/exit\n" } };

    const cause = try tui.event_loop.run(&term, &should_exit, 0, app.callbacks(&should_exit));
    try std.testing.expectEqual(tui.event_loop.ExitCause.requested_exit, cause);
    try std.testing.expect(app.exitRequested());
    try std.testing.expect(should_exit);

    // El turno previo sí se procesó completo antes del /exit.
    const text = try app.transcriptTextForTesting(a);
    try std.testing.expect(std.mem.indexOf(u8, text, "hola") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "una respuesta") != null);
}

test "ThriftyApp: Ctrl+C preserva el borrador y el segundo sale en reposo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try app_mod.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{"x"},
        .cwd = "/tmp",
    });
    defer app.deinit();

    var should_exit = false;
    const cb = app.callbacks(&should_exit);

    try cb.handle_byte(cb.ctx, 'a');
    try std.testing.expect(!app.exitRequested());
    try cb.handle_byte(cb.ctx, 0x03);
    try std.testing.expect(!app.exitRequested());
    try std.testing.expect(!should_exit);
    try std.testing.expectEqualStrings("a", app.composerTextForTesting());

    try cb.handle_byte(cb.ctx, 0x03);
    try std.testing.expect(app.exitRequested());
    try std.testing.expect(should_exit);
    try std.testing.expectEqualStrings("", app.composerTextForTesting());
}

test "Options: defaults pineados (step_limit=10, model y frame_sink null)" {
    const defaults = app_mod.Options{ .replies = &.{} };
    try std.testing.expectEqual(@as(usize, 10), defaults.step_limit);
    try std.testing.expect(defaults.model == null);
    try std.testing.expect(defaults.frame_sink == null);
}

test "ThriftyApp es hermética: init no depende de env vars ni config global" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try app_mod.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{"eco"},
        .cwd = "/tmp",
        .task = "haz algo",
        .step_limit = 5,
        .rows = 24,
        .cols = 80,
    });
    defer app.deinit();
    try std.testing.expect(!app.exitRequested());
}

test "ThriftyApp: múltiples submits consumen las respuestas deterministas en orden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try app_mod.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{ "primera", "segunda" },
        .cwd = "/tmp",
    });
    defer app.deinit();

    var should_exit = false;
    var term = FakeTerminal{ .lines = &.{ "uno\n", "dos\n" } };
    const cause = try tui.event_loop.run(&term, &should_exit, 0, app.callbacks(&should_exit));
    try std.testing.expectEqual(tui.event_loop.ExitCause.input_closed, cause);

    const text = try app.transcriptTextForTesting(a);
    try std.testing.expect(std.mem.indexOf(u8, text, "uno") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "primera") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "dos") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "segunda") != null);
}

test "step_limit=1: el segundo submit no consulta al modelo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try app_mod.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{ "r1", "r2" },
        .cwd = "/tmp",
        .step_limit = 1,
    });
    defer app.deinit();

    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    for ("uno\r") |b| try cb.handle_byte(cb.ctx, b);
    for ("dos\r") |b| try cb.handle_byte(cb.ctx, b);

    const text = try app.transcriptTextForTesting(a);
    try std.testing.expect(std.mem.indexOf(u8, text, "r1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "r2") == null);
}

test "composición: ESC[A no contamina, 0x7f borra, bracketed paste agrega" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try app_mod.ThriftyApp.init(a, .{ .replies = &.{"x"} });
    defer app.deinit();

    // Flecha arriba (CSI A): el decoder la consume; nada llega a la línea.
    for ("\x1b[A") |b| try app.ingestByte(b);
    try std.testing.expectEqualStrings("", app.composer.edit_state.input.items);

    for ("ab") |b| try app.ingestByte(b);
    try app.ingestByte(0x7f);
    try std.testing.expectEqualStrings("a", app.composer.edit_state.input.items);

    // Bracketed paste: el payload queda en el composer.
    for ("\x1b[200~hola pegado\x1b[201~") |b| try app.ingestByte(b);
    try std.testing.expectEqualStrings("ahola pegado", app.composer.edit_state.input.items);
}
