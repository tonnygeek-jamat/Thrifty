//! CONTRATO unit:todo-write — checklist de subtareas (`todo_write`) en dominio,
//! parser de tool calls, filas detalladas del transcript y panel vivo del footer.
const std = @import("std");
const miniswe = @import("miniswe");
const todo = miniswe.todo;
const actions_toolcall = miniswe.models.actions_toolcall;
const tui = miniswe.tui;
const rows = tui.tool_rows;
const todo_panel = tui.todo_panel;
const display_width = tui.display_width;
const testing = std.testing;

const plain_rows = rows.Palette.plain;

fn stripAnsi(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = @max(display_width.ansiSequenceEnd(text, i), i + 1);
            continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn panelPlainRows(alloc: std.mem.Allocator, view: todo_panel.View, width: u16, budget: u16) ![]const []const u8 {
    var composed = try todo_panel.composeRows(alloc, view, width, budget);
    defer composed.deinit(alloc);
    var list: std.ArrayList([]const u8) = .empty;
    for (composed.rows.items) |row| {
        try testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        try testing.expect(std.unicode.utf8ValidateSlice(row.items));
        try list.append(alloc, try stripAnsi(alloc, row.items));
    }
    return list.toOwnedSlice(alloc);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "dominio: parseArgs reemplaza lista entera, sanea texto y rechaza duplicados o campos extra" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok_json =
        \\{"todos":[
        \\  {"content":"  Analizar arquitectura\n  ","status":"completed"},
        \\  {"content":"Implementar\tpanel   vivo","status":"in_progress"},
        \\  {"content":"Correr pruebas","status":"pending"}
        \\]}
    ;
    const parsed = try todo.parseArgs(a, try std.json.parseFromSliceLeaky(std.json.Value, a, ok_json, .{}));
    switch (parsed) {
        .err => return error.UnexpectedParseError,
        .ok => |items| {
            try testing.expectEqual(@as(usize, 3), items.len);
            try testing.expectEqualStrings("Analizar arquitectura", items[0].content);
            try testing.expectEqual(todo.Status.completed, items[0].status);
            try testing.expectEqualStrings("Implementar panel vivo", items[1].content);
            try testing.expectEqual(todo.Status.in_progress, items[1].status);
            const obs = try todo.formatObservation(a, items);
            try testing.expectEqualStrings("Updated todo list: 1 pending, 1 in progress, 1 completed.", obs);
        },
    }

    // Duplicados tras normalizar espacios fallan con mensaje claro.
    const dup = try todo.parseArgs(a, try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"todos\":[{\"content\":\"Paso 1\",\"status\":\"pending\"},{\"content\":\" Paso   1 \",\"status\":\"completed\"}]}",
        .{},
    ));
    try testing.expect(dup == .err);
    try expectContains(dup.err, "duplicate content");

    // Estado inválido y llaves extra fallan.
    const bad_status = try todo.parseArgs(a, try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"todos\":[{\"content\":\"Paso 1\",\"status\":\"doing\"}]}",
        .{},
    ));
    try testing.expect(bad_status == .err);

    const extra_prop = try todo.parseArgs(a, try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"todos\":[{\"content\":\"Paso 1\",\"status\":\"pending\",\"priority\":\"high\"}]}",
        .{},
    ));
    try testing.expect(extra_prop == .err);
}

test "actions_toolcall: todoWriteTool y parseToolcallActionsWith aceptan todo_write junto a otras tools" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const schema = try actions_toolcall.todoWriteTool(a);
    const fn_obj = schema.object.get("function").?.object;
    try testing.expectEqualStrings("todo_write", fn_obj.get("name").?.string);

    const calls_json =
        \\[
        \\  {"id":"call_1","type":"function","function":{"name":"todo_write","arguments":"{\"todos\":[{\"content\":\"Read files\",\"status\":\"in_progress\"},{\"content\":\"Write fix\",\"status\":\"pending\"}]}"}},
        \\  {"id":"call_2","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls -la\"}"}}
        \\]
    ;
    const calls = (try std.json.parseFromSliceLeaky(std.json.Value, a, calls_json, .{})).array.items;

    // Sin allow_todo_write se rechaza como tool desconocida.
    const denied = try actions_toolcall.parseToolcallActionsWith(a, calls, "{{ error }}", null, .{ .allow_todo_write = false });
    try testing.expect(denied == .format_error);
    try expectContains(denied.format_error.object.get("content").?.string, "Unknown tool 'todo_write'");

    // Con allow_todo_write produce ambas acciones en orden.
    const allowed = try actions_toolcall.parseToolcallActionsWith(a, calls, "{{ error }}", null, .{ .allow_todo_write = true });
    try testing.expect(allowed == .actions);
    try testing.expectEqual(@as(usize, 2), allowed.actions.len);
    const extracted = (try todo.fromAction(a, allowed.actions[0])) orelse return error.MissingTodoMeta;
    try testing.expectEqual(@as(usize, 2), extracted.len);
    try testing.expectEqualStrings("Read files", extracted[0].content);
    try testing.expectEqual(todo.Status.in_progress, extracted[0].status);
}

test "tool_rows: renderTodoList muestra progreso, paso activo, completado total y ventana en listas largas" {
    const a = testing.allocator;
    const list = [_]todo.Item{
        .{ .content = "Inspect tool registration", .status = .completed },
        .{ .content = "Wire live todo panel", .status = .in_progress },
        .{ .content = "Run test suite", .status = .pending },
    };
    const rendered = try rows.renderTodoList(a, &list, 80, plain_rows);
    defer a.free(rendered);
    try testing.expectEqualStrings(
        "⏺ Tasks (1/3 completed · Wire live todo panel)\n" ++
            "  ⎿  ✓ Inspect tool registration\n" ++
            "     ● Wire live todo panel\n" ++
            "     ○ Run test suite\n",
        rendered,
    );

    const all_done = [_]todo.Item{
        .{ .content = "Inspect tool registration", .status = .completed },
        .{ .content = "Wire live todo panel", .status = .completed },
    };
    const done_rendered = try rows.renderTodoList(a, &all_done, 80, plain_rows);
    defer a.free(done_rendered);
    try testing.expectEqualStrings(
        "⏺ Tasks (2/2 completed)\n" ++
            "  ⎿  ✓ Inspect tool registration\n" ++
            "     ✓ Wire live todo panel\n",
        done_rendered,
    );

    // Lista larga (> 6): ventana centrada en el paso activo con pistas arriba y abajo.
    const many = [_]todo.Item{
        .{ .content = "Step 1", .status = .completed },
        .{ .content = "Step 2", .status = .completed },
        .{ .content = "Step 3", .status = .completed },
        .{ .content = "Step 4", .status = .completed },
        .{ .content = "Step 5", .status = .in_progress },
        .{ .content = "Step 6", .status = .pending },
        .{ .content = "Step 7", .status = .pending },
        .{ .content = "Step 8", .status = .pending },
        .{ .content = "Step 9", .status = .pending },
    };
    const windowed = try rows.renderTodoList(a, &many, 80, plain_rows);
    defer a.free(windowed);
    try expectContains(windowed, "⏺ Tasks (4/9 completed · Step 5)\n");
    try expectContains(windowed, "… +2 tasks above (ctrl+o to view)");
    try expectContains(windowed, "● Step 5\n");
    try expectContains(windowed, "… +1 more task (ctrl+o to view)");
}

test "todo_panel: marco ╭│╰, barra de progreso, truncado seguro y todos los anchos sin desbordar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const items = [_]todo.Item{
        .{ .content = "Diseñar modelo de datos", .status = .completed },
        .{ .content = "Conectar panel sobre el composer", .status = .in_progress },
        .{ .content = "Verificar suite de pruebas", .status = .pending },
    };
    const r = try panelPlainRows(a, .{ .items = &items, .truecolor = true }, 80, 8);
    try testing.expectEqual(@as(usize, 4), r.len);
    try testing.expectEqualStrings("╭ Tasks ━━━─── 1/3 · Conectar panel sobre el composer", r[0]);
    try testing.expectEqualStrings("│ ✓ Diseñar modelo de datos", r[1]);
    try testing.expectEqualStrings("│ ● Conectar panel sobre el composer", r[2]);
    try testing.expectEqualStrings("╰ ○ Verificar suite de pruebas", r[3]);

    // Lista de 7 pasos con tope max_item_rows = 5 muestra ventana + fila final "+N".
    const seven = [_]todo.Item{
        .{ .content = "Uno", .status = .completed },
        .{ .content = "Dos", .status = .completed },
        .{ .content = "Tres", .status = .completed },
        .{ .content = "Cuatro activo", .status = .in_progress },
        .{ .content = "Cinco", .status = .pending },
        .{ .content = "Seis", .status = .pending },
        .{ .content = "Siete", .status = .pending },
    };
    const r7 = try panelPlainRows(a, .{ .items = &seven }, 80, 10);
    try testing.expectEqual(@as(usize, 6), r7.len); // 1 header + 4 items + 1 more row
    try expectContains(r7[0], "3/7 · Cuatro activo");
    try expectContains(r7[5], "╰ … +2 above · +1 more");

    // Invariante de ancho para anchos estrechos y CJK.
    const cjk = [_]todo.Item{
        .{ .content = "梳理需求 y validar UTF-8 con texto largo", .status = .completed },
        .{ .content = "实现 fixture 样本 en paralelo", .status = .in_progress },
    };
    for ([_]u16{ 1, 2, 4, 10, 18, 26, 40, 80 }) |w| {
        _ = try panelPlainRows(a, .{ .items = &cjk, .is_light = true, .truecolor = true }, w, 6);
    }
}

test "ThriftyApp footer: todo_panel convive con queue_panel y respeta /tools off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const app = try tui.app.ThriftyApp.init(a, .{
        .replies = &.{},
        .cols = 90,
        .rows = 30,
    });
    defer app.deinit();

    try app.replaceTodos(&.{
        .{ .content = "Preparar esquema JSON", .status = .completed },
        .{ .content = "Pintar tarjeta en footer", .status = .in_progress },
    });
    try app.steering_queue.append(app.alloc, try app.alloc.dupe(u8, "agrega también tests e2e"));

    var footer = try app.renderFooter();
    defer footer.deinit(app.alloc);
    var combined: std.ArrayList(u8) = .empty;
    for (footer.rows.items) |row| {
        try combined.appendSlice(a, try stripAnsi(a, row.text.items));
        try combined.append(a, '\n');
    }
    // Ambos paneles conviven en la banda superior del composer sin pisarse.
    try expectContains(combined.items, "╭ Tasks");
    try expectContains(combined.items, "● Pintar tarjeta en footer");
    try expectContains(combined.items, "╭ En cola (1)");
    try expectContains(combined.items, "1 agrega también tests e2e");

    // /tools off oculta el panel de tareas pero conserva la cola del usuario.
    for ("/tools off\r") |b| try app.ingestByte(b);
    try testing.expect(!app.todoPanelVisible());
    try testing.expect(app.renderContext().todo_panel == null);
    try testing.expect(app.renderContext().queue_panel != null);
}
