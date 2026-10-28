//! CONTRATO unit:tui-model-filter — /model se filtra tecleando.
//!
//! El catálogo tiene ~90 modelos: con el picker abierto, lo que se escribe
//! filtra la lista (palabras sueltas, sin importar mayúsculas ni guiones ni
//! puntos), la selección vuelve a la primera coincidencia, enter elige esa,
//! y al cerrar el filtro no se queda en el composer.
const std = @import("std");
const testing = std.testing;
const miniswe = @import("miniswe");
const app_mod = miniswe.tui.app;

const FakeModelFactory = struct {
    made: std.ArrayList([]const u8) = .empty,

    fn make(ctx: *anyopaque, alloc: std.mem.Allocator, name: []const u8, effort: []const u8) anyerror!miniswe.models.Model {
        _ = effort;
        const self: *FakeModelFactory = @ptrCast(@alignCast(ctx));
        try self.made.append(alloc, try alloc.dupe(u8, name));
        var outputs = [_]std.json.Value{try miniswe.models.test_models.makeOutput(alloc, "ok", .{ .array = std.json.Array.init(alloc) }, 0.0)};
        const det = try miniswe.models.test_models.DeterministicModel.init(alloc, .{ .outputs = try alloc.dupe(std.json.Value, &outputs) });
        return det.interface();
    }
};

fn stripSgr(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) i += 1;
            if (i < text.len) i += 1;
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn footer(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp) ![]const u8 {
    var frame = try app.renderFooter();
    defer frame.deinit(alloc);
    var out: std.ArrayList(u8) = .empty;
    for (frame.rows.items) |row| {
        try out.appendSlice(alloc, try stripSgr(alloc, row.text.items));
        try out.append(alloc, '\n');
    }
    return out.items;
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

fn openPicker(alloc: std.mem.Allocator, factory: *FakeModelFactory) !*app_mod.ThriftyApp {
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .replies = &.{"r"},
        .rows = 40,
        .cols = 110,
        .model_name = "zai/glm-5.3-flash",
        .model_label = "zai/glm-5.3-flash",
        .model_factory = .{ .ctx = factory, .make = FakeModelFactory.make },
    });
    for ("/model") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    return app;
}

fn typeText(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
}

/// "Models N" del encabezado del picker.
fn modelsCount(text: []const u8) !usize {
    const at = std.mem.indexOf(u8, text, "Models ") orelse return error.NoHeader;
    var end = at + "Models ".len;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return std.fmt.parseInt(usize, text[at + "Models ".len .. end], 10);
}

test "tecleando se filtra: varias palabras, sin importar puntos ni guiones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var factory = FakeModelFactory{};
    const app = try openPicker(alloc, &factory);
    defer app.deinit();

    const total = try modelsCount(try footer(alloc, app));
    try testing.expect(total > 50);

    try typeText(app, "opus 5.5");
    const f = try footer(alloc, app);
    const filtered = try modelsCount(f);
    try testing.expect(filtered >= 1 and filtered < 6);
    try expectContains(f, "claude-opus-5-5");
    try expectMissing(f, "glm-5.3-flash");
    try expectMissing(f, "gemini");
    // Lo tecleado se ve en el composer.
    try testing.expectEqualStrings("opus 5.5", app.composerTextForTesting());
}

test "una sola palabra sigue siendo subcadena como en fx" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var factory = FakeModelFactory{};
    const app = try openPicker(alloc, &factory);
    defer app.deinit();

    try typeText(app, "GROK");
    const f = try footer(alloc, app);
    try expectContains(f, "grok-4.5");
    try expectMissing(f, "claude");
    try expectMissing(f, "glm");
}

test "enter elige la primera coincidencia y el filtro no se queda en el composer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var factory = FakeModelFactory{};
    const app = try openPicker(alloc, &factory);
    defer app.deinit();

    // Abrió sobre el modelo vigente (más abajo en la lista); al teclear, la
    // selección salta a la primera coincidencia.
    try typeText(app, "glm 5.3 flashx");
    try app.ingestByte('\r');
    try testing.expectEqual(@as(usize, 1), factory.made.items.len);
    try testing.expect(std.mem.endsWith(u8, factory.made.items[0], "glm-5.3-flashx"));
    try testing.expectEqualStrings("", app.composerTextForTesting());
}

test "flechas recorren sólo las coincidencias y borrar vuelve a ampliar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var factory = FakeModelFactory{};
    const app = try openPicker(alloc, &factory);
    defer app.deinit();

    // "kimi" es también el proveedor (k3-…): con "k2" quedan sólo los K2.
    try typeText(app, "kimi k2");
    const k2 = try modelsCount(try footer(alloc, app));
    try testing.expect(k2 >= 2);
    // ↓ da la vuelta completa dentro de las coincidencias y una más.
    for (0..k2) |_| try typeText(app, "\x1b[B");
    try typeText(app, "\x1b[B");
    try app.ingestByte('\r');
    try testing.expectEqual(@as(usize, 1), factory.made.items.len);
    try expectContains(factory.made.items[0], "k2");

    // Otro /model: borrar el filtro devuelve el catálogo completo.
    for ("/model") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const total = try modelsCount(try footer(alloc, app));
    try typeText(app, "zzz-no-existe");
    try testing.expectEqual(@as(usize, 0), try modelsCount(try footer(alloc, app)));
    // Sin coincidencias, enter no cambia nada.
    try app.ingestByte('\r');
    try testing.expectEqual(@as(usize, 1), factory.made.items.len);
    for ("zzz-no-existe") |_| try app.ingestByte(0x7f);
    try testing.expectEqual(total, try modelsCount(try footer(alloc, app)));
}

test "esc cierra el picker y limpia el filtro" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var factory = FakeModelFactory{};
    const app = try openPicker(alloc, &factory);
    defer app.deinit();

    try typeText(app, "gemini");
    try app.ingestByte(0x1b);
    // El decoder separa un ESC desnudo de una secuencia por timeout; el tick
    // del frame lo resuelve.
    const start = app_mod.ThriftyApp.nowMillisForTesting();
    while (app_mod.ThriftyApp.nowMillisForTesting() - start < 40) {}
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
    try expectMissing(try footer(alloc, app), "Models ");
    try testing.expectEqualStrings("", app.composerTextForTesting());
    try testing.expectEqual(@as(usize, 0), factory.made.items.len);
}

test "tab recorre las pestañas de proveedor y se combina con lo tecleado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var factory = FakeModelFactory{};
    const app = try openPicker(alloc, &factory);
    defer app.deinit();

    const total = try modelsCount(try footer(alloc, app));
    try expectContains(try footer(alloc, app), "[All]");
    try app.ingestByte('\t');
    var f = try footer(alloc, app);
    try expectMissing(f, "[All]");
    const narrowed = try modelsCount(f);
    try testing.expect(narrowed > 0 and narrowed < total);
    // La vuelta completa regresa a [All].
    for (0..8) |_| {
        f = try footer(alloc, app);
        if (std.mem.indexOf(u8, f, "[All]") != null) break;
        try app.ingestByte('\t');
    }
    try expectContains(try footer(alloc, app), "[All]");
    try testing.expectEqual(total, try modelsCount(try footer(alloc, app)));
    // Tab no escribe nada en el filtro.
    try testing.expectEqualStrings("", app.composerTextForTesting());
}
