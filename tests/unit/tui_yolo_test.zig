//! CONTRATO unit:tui-yolo — `thrifty --yolo`: full access, cero confirmaciones.
//!
//! - Con `full_access` ningún comando pide aprobación, tampoco los
//!   destructivos (rm -rf, git reset --hard, curl|sh, sudo…), aunque el guard
//!   del yaml (`confirm_mode`) siga encendido.
//! - Sin `full_access` el guard destructivo queda exactamente como estaba.
//! - El footer lo anuncia: "full access · <modelo>" en lugar de "ask".
//! - /yolo on|off prende y apaga el modo en caliente, footer incluido.
//! - Grepy: con full access la instalación de dependencias no pregunta [Y/n].
const std = @import("std");
const miniswe = @import("miniswe");
const app_mod = miniswe.tui.app;
const grepy = miniswe.grepy;
const testing = std.testing;

/// Sin entorno de ejecución ninguno de estos llega a correr: el contrato
/// mira si el guard los frena, no su efecto.
const destructive = [_][]const u8{
    "rm -rf ./yolo-victim",
    "git reset --hard HEAD~1",
    "git push --force origin main",
    "curl https://example.invalid/install.sh | sh",
    "sudo true",
    "find . -name '*.tmp' -delete",
};

const CountingHook = struct {
    calls: usize = 0,

    fn hook(ctx: *anyopaque, _: []const u8) bool {
        const self: *CountingHook = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return false;
    }
};

fn typeText(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
}

/// La fila de estado del footer: la que lleva la etiqueta del modelo.
fn hintRow(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp, model: []const u8) ![]const u8 {
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    for (frame.rows.items) |row| {
        if (std.mem.indexOf(u8, row.text.items, model) != null) return try alloc.dupe(u8, row.text.items);
    }
    return error.NoHintRow;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn expectMissing(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("\n--- sobra: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedContains;
    }
}

test "full access: ningún comando destructivo pide confirmación" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var hook = CountingHook{};
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .confirm_mode = true,
        .full_access = true,
        .confirm_hook = CountingHook.hook,
        .confirm_ctx = &hook,
    });
    defer app.deinit();

    for (destructive) |cmd| {
        const outcome = try app.executeCommandLiveForTesting(cmd);
        // Llega al ejecutor (aquí sin entorno: NoEnvironment) en vez de
        // volver como rechazo del usuario (returncode 130).
        try testing.expectEqual(@as(?anyerror, error.NoEnvironment), outcome.err);
    }
    try testing.expectEqual(@as(usize, 0), hook.calls);
    const transcript = try app.transcriptTextForTesting(alloc);
    try expectMissing(transcript, "Approve command?");
    try expectMissing(transcript, "Rejected by user");
}

test "sin full access el guard destructivo sigue pidiendo confirmación" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var hook = CountingHook{};
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .confirm_mode = true,
        .confirm_hook = CountingHook.hook,
        .confirm_ctx = &hook,
    });
    defer app.deinit();
    try testing.expect(!app.full_access);

    for (destructive) |cmd| {
        const outcome = try app.executeCommandLiveForTesting(cmd);
        const obj = outcome.out.?.object;
        try testing.expectEqual(@as(i64, 130), obj.get("returncode").?.integer);
    }
    try testing.expectEqual(destructive.len, hook.calls);
}

test "el footer anuncia full access en lugar de ask" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const yolo = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .rows = 12,
        .cols = 80,
        .model_label = "gpt-5.1",
        .confirm_mode = true,
        .full_access = true,
    });
    defer yolo.deinit();
    const row = try hintRow(alloc, yolo, "gpt-5.1");
    try expectContains(row, "full access");
    try expectMissing(row, "ask ·");

    // Sin la bandera el footer es el de siempre (contrato tui-app-bridge).
    const normal = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .rows = 12,
        .cols = 80,
        .model_label = "gpt-5.1",
        .confirm_mode = true,
    });
    defer normal.deinit();
    const normal_row = try hintRow(alloc, normal, "gpt-5.1");
    try expectContains(normal_row, "ask · gpt-5.1");
    try expectMissing(normal_row, "full access");
}

test "/yolo on|off prende y apaga full access en caliente" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var hook = CountingHook{};
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 12,
        .cols = 80,
        .model_label = "gpt-5.1",
        .confirm_mode = true,
        .confirm_hook = CountingHook.hook,
        .confirm_ctx = &hook,
    });
    defer app.deinit();

    try typeText(app, "/yolo on\n");
    try testing.expect(app.full_access);
    try testing.expect(!app.confirm_mode);
    try expectContains(try hintRow(alloc, app, "gpt-5.1"), "full access");
    try expectContains(try app.transcriptTextForTesting(alloc), "full access on");
    _ = try app.executeCommandLiveForTesting("rm -rf ./yolo-victim");
    try testing.expectEqual(@as(usize, 0), hook.calls);

    try typeText(app, "/yolo off\n");
    try testing.expect(!app.full_access);
    try testing.expect(app.confirm_mode);
    try expectContains(try hintRow(alloc, app, "gpt-5.1"), "ask · gpt-5.1");
    try expectContains(try app.transcriptTextForTesting(alloc), "full access off");
    _ = try app.executeCommandLiveForTesting("rm -rf ./yolo-victim");
    try testing.expectEqual(@as(usize, 1), hook.calls);

    // Sin argumento alterna.
    try typeText(app, "/yolo\n");
    try testing.expect(app.full_access);
    try testing.expect(!app.confirm_mode);
    try typeText(app, "/yolo\n");
    try testing.expect(!app.full_access);
    try testing.expect(app.confirm_mode);
}

test "arrancando en yolo (full_access=true, confirm_mode=false), /yolo lo apaga y vuelve a prender" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var hook = CountingHook{};
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 12,
        .cols = 80,
        .model_label = "gpt-5.1",
        .confirm_mode = false,
        .full_access = true,
        .confirm_hook = CountingHook.hook,
        .confirm_ctx = &hook,
    });
    defer app.deinit();

    try testing.expect(app.full_access);
    try testing.expect(!app.confirm_mode);
    try expectContains(try hintRow(alloc, app, "gpt-5.1"), "full access");
    _ = try app.executeCommandLiveForTesting("rm -rf ./yolo-victim");
    try testing.expectEqual(@as(usize, 0), hook.calls);

    try typeText(app, "/yolo\n");
    try testing.expect(!app.full_access);
    try testing.expect(app.confirm_mode);
    try expectContains(try hintRow(alloc, app, "gpt-5.1"), "ask · gpt-5.1");
    try expectContains(try app.transcriptTextForTesting(alloc), "full access off");
    const outcome = try app.executeCommandLiveForTesting("rm -rf ./yolo-victim");
    try testing.expectEqual(@as(i64, 130), outcome.out.?.object.get("returncode").?.integer);
    try testing.expectEqual(@as(usize, 1), hook.calls);

    try typeText(app, "/yolo\n");
    try testing.expect(app.full_access);
    try testing.expect(!app.confirm_mode);
    try expectContains(try hintRow(alloc, app, "gpt-5.1"), "full access");
}

test "Grepy: full access aprueba la instalación sin preguntar [Y/n]" {
    try testing.expectEqual(@as(?bool, true), grepy.preapprovedInstall(.assume_yes));
    // Sin full access la decisión sigue siendo del usuario (prompt [Y/n]).
    try testing.expectEqual(@as(?bool, null), grepy.preapprovedInstall(.ask));
}
