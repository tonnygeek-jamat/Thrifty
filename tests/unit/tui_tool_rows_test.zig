//! CONTRATO unit:tui-tool-rows — presentación detallada de herramientas.
//!
//! Cada comando se pinta como "⏺ <qué hace>" + "⎿  $ <comando>" + una vista
//! previa corta del resultado (el principio si salió bien, el final si
//! falló), y cada archivo que un comando cambió como "⏺ Update(<ruta>)" con
//! su resumen "Added N lines, removed M lines" y el diff con número de línea.
//! Las pruebas usan la paleta plana: comparan la forma, no los colores.
const std = @import("std");
const tui = @import("miniswe").tui;
const rows = tui.tool_rows;
const edit_watch = tui.edit_watch;
const testing = std.testing;

const plain = rows.Palette.plain;

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- no se encontró: «{s}»\n--- en:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "comando: título, comando y principio de la salida con pista de ctrl+o" {
    const a = testing.allocator;
    const out = try rows.renderCommand(a, .{
        .title = "Read the project memory index",
        .command = "cat MEMORY.md",
        .output = "uno\ndos\ntres\ncuatro\ncinco\n",
    }, 80, plain);
    defer a.free(out);
    try testing.expectEqualStrings(
        "⏺ Read the project memory index\n" ++
            "  ⎿  $ cat MEMORY.md\n" ++
            "     uno\n" ++
            "     dos\n" ++
            "     tres\n" ++
            "     … +2 lines (ctrl+o to view)\n",
        out,
    );
}

test "comando fallido: el final de la salida y el exit" {
    const a = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    for (1..9) |i| try buf.print(a, "linea {d}\n", .{i});
    const out = try rows.renderCommand(a, .{
        .title = "Run the tests",
        .command = "zig build test",
        .output = buf.items,
        .outcome = .failed,
        .exit_code = 2,
    }, 80, plain);
    defer a.free(out);
    try expectContains(out, "     … +3 lines above (ctrl+o to view)\n     linea 4\n");
    try expectContains(out, "     linea 8\n     Exited 2\n");
    try testing.expect(std.mem.indexOf(u8, out, "linea 3") == null);
}

test "comando interrumpido y heredoc de varias líneas" {
    const a = testing.allocator;
    const out = try rows.renderCommand(a, .{
        .title = "Write the config",
        .command = "cat > a.txt <<'EOF'\nx\ny\nEOF",
        .outcome = .interrupted,
        .exit_code = -1,
    }, 80, plain);
    defer a.free(out);
    try expectContains(out, "  ⎿  $ cat > a.txt <<'EOF' (+3 lines)\n");
    try expectContains(out, "     Interrupted · esc\n");
}

test "búsqueda de Grepy sin resultados" {
    const a = testing.allocator;
    const out = try rows.renderCommand(a, .{ .kind = .search, .title = "Grepy", .detail = "(concept 'cancel flow')" }, 80, plain);
    defer a.free(out);
    try testing.expectEqualStrings("⏺ Grepy(concept 'cancel flow')\n  ⎿  No matches\n", out);
}

test "las filas largas se recortan al ancho con …" {
    const a = testing.allocator;
    const long = try a.alloc(u8, 204);
    defer a.free(long);
    @memcpy(long[0..4], "cat ");
    @memset(long[4..], 'x');
    const out = try rows.renderCommand(a, .{
        .title = "Read",
        .command = long,
    }, 40, plain);
    defer a.free(out);
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        try testing.expect(tui.row_text.max_top_row_len > 0);
        var w: usize = 0;
        var view = std.unicode.Utf8View.initUnchecked(line);
        var cps = view.iterator();
        while (cps.nextCodepoint()) |_| w += 1;
        try testing.expect(w <= 40);
    }
    try expectContains(out, "…");
}

test "la salida de terminal se sanea (escapes, CR de progreso, tabs)" {
    const a = testing.allocator;
    const out = try rows.renderCommand(a, .{
        .title = "Build",
        .command = "make",
        .output = "\x1b[31mrojo\x1b[0m\n10%\r50%\r100%\n\tcon tab\n",
    }, 80, plain);
    defer a.free(out);
    try expectContains(out, "     rojo\n     100%\n         con tab\n");
}

test "título de respaldo cuando el modelo no describe el comando" {
    const a = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "cat src/main.zig", "Read main.zig" },
        .{ "sed -n '1,40p' src/app.zig", "Read app.zig" },
        .{ "sed -i '' 's/a/b/' src/app.zig", "Edit app.zig" },
        .{ "cd src && ls -la miniswe", "List miniswe" },
        .{ "git status --short", "Git status" },
        .{ "zig build test 2>&1 | tail -5", "Run zig build" },
        .{ "FOO=1 python3 - <<'EOF'\nprint(1)\nEOF", "Run a python3 script" },
        .{ "mkdir -p out/bin", "Create directory out/bin" },
        .{ "./scripts/release.sh", "Run release.sh" },
    };
    for (cases) |c| {
        const t = try rows.fallbackTitle(a, c[0]);
        defer a.free(t);
        try testing.expectEqualStrings(c[1], t);
    }
}

test "diff por líneas: recorta lo común y cuenta lo cambiado" {
    const a = testing.allocator;
    const before = "a\nb\nc\nd\ne\n";
    const after = "a\nb\nC\nd\ne\nf\n";
    const lines = try rows.lineDiff(a, before, after);
    defer a.free(lines);
    const stats = rows.countStats(lines);
    try testing.expectEqual(@as(usize, 2), stats.added);
    try testing.expectEqual(@as(usize, 1), stats.removed);
}

test "Update: cabecera, resumen y filas con número de línea" {
    const a = testing.allocator;
    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(a);
    for (1..21) |i| try before.print(a, "linea {d}\n", .{i});
    const after = try std.mem.replaceOwned(u8, a, before.items, "linea 10\n", "linea diez\nlinea extra\n");
    defer a.free(after);
    const out = try rows.renderFileChange(a, .{ .path = "src/app.zig", .before = before.items, .after = after }, 80, plain);
    defer a.free(out);
    try expectContains(out, "⏺ Update(src/app.zig)\n  ⎿  Added 2 lines, removed 1 line\n");
    try expectContains(out, "      7   linea 7\n");
    try expectContains(out, "     10 - linea 10\n");
    try expectContains(out, "     10 + linea diez\n");
    try expectContains(out, "     11 + linea extra\n");
    try expectContains(out, "     14   linea 13\n");
    // Fuera del contexto (3 líneas) no se pinta nada.
    try testing.expect(std.mem.indexOf(u8, out, "linea 6\n") == null);
    try testing.expect(std.mem.indexOf(u8, out, "linea 14\n") == null);
}

test "Update con dos tramos separados lleva ⋯ entre ellos" {
    const a = testing.allocator;
    var before: std.ArrayList(u8) = .empty;
    defer before.deinit(a);
    for (1..41) |i| try before.print(a, "l{d}\n", .{i});
    var after_a = try std.mem.replaceOwned(u8, a, before.items, "l5\n", "L5\n");
    defer a.free(after_a);
    const after = try std.mem.replaceOwned(u8, a, after_a, "l30\n", "L30\n");
    defer a.free(after);
    after_a = after_a;
    const out = try rows.renderFileChange(a, .{ .path = "x.txt", .before = before.items, .after = after }, 80, plain);
    defer a.free(out);
    try expectContains(out, "Added 2 lines, removed 2 lines");
    try expectContains(out, "  ⋯\n");
}

test "Write y Delete" {
    const a = testing.allocator;
    const w = try rows.renderFileChange(a, .{ .path = "notes.md", .before = null, .after = "# hola\n\nmundo\n" }, 80, plain);
    defer a.free(w);
    try expectContains(w, "⏺ Write(notes.md)\n  ⎿  Wrote 3 lines\n");
    try expectContains(w, "     1 + # hola\n");
    const d = try rows.renderFileChange(a, .{ .path = "old.txt", .before = "a\nb\n", .after = null }, 80, plain);
    defer a.free(d);
    try testing.expectEqualStrings("⏺ Delete(old.txt)\n  ⎿  Removed 2 lines\n", d);
}

test "la vista plana para ctrl+o trae todos los tramos" {
    const a = testing.allocator;
    const txt = try rows.renderFileChangePlain(a, .{ .path = "x", .before = "a\nb\nc\n", .after = "a\nB\nc\n" });
    defer a.free(txt);
    try testing.expectEqualStrings("1   a\n2 - b\n2 + B\n3   c\n", txt);
}

test "edit_watch: detecta Update, Write y Delete de lo que el comando nombra" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer a.free(root);
    var th = std.Io.Threaded.init(a, .{});
    defer th.deinit();
    const io = th.io();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "uno\ndos\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "gone.txt", .data = "x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "quieto.txt", .data = "igual\n" });

    var snap = try edit_watch.capture(a, root, "sed -i '' 's/dos/DOS/' a.txt && cat quieto.txt > nuevo.md && rm gone.txt");
    defer snap.deinit(a);
    // Simula el efecto del comando.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "uno\nDOS\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "nuevo.md", .data = "igual\n" });
    try tmp.dir.deleteFile(io, "gone.txt");

    const list = try edit_watch.changes(a, &snap);
    defer edit_watch.freeChanges(a, list);
    try testing.expectEqual(@as(usize, 3), list.len);
    var saw = [_]bool{ false, false, false };
    for (list) |c| {
        const v = c.view();
        if (std.mem.eql(u8, v.path, "a.txt")) {
            try testing.expectEqualStrings("Update", v.verb());
            saw[0] = true;
        } else if (std.mem.eql(u8, v.path, "nuevo.md")) {
            try testing.expectEqualStrings("Write", v.verb());
            saw[1] = true;
        } else if (std.mem.eql(u8, v.path, "gone.txt")) {
            try testing.expectEqualStrings("Delete", v.verb());
            saw[2] = true;
        }
    }
    try testing.expect(saw[0] and saw[1] and saw[2]);
}

test "edit_watch: un comando de solo lectura no reporta nada" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer a.free(root);
    var th = std.Io.Threaded.init(a, .{});
    defer th.deinit();
    try tmp.dir.writeFile(th.io(), .{ .sub_path = "a.txt", .data = "uno\n" });
    var snap = try edit_watch.capture(a, root, "cat a.txt; echo hola.txt; ls inexistente/x.zig");
    defer snap.deinit(a);
    const list = try edit_watch.changes(a, &snap);
    defer edit_watch.freeChanges(a, list);
    try testing.expectEqual(@as(usize, 0), list.len);
}

// ---------- la app en modo detallado ----------

const app_mod = tui.app;
const miniswe = @import("miniswe");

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

/// Reply con tool calls bash; cada acción puede traer su `description`.
fn stepReply(alloc: std.mem.Allocator, steps: []const [2][]const u8) !std.json.Value {
    var calls = std.json.Array.init(alloc);
    var actions = std.json.Array.init(alloc);
    for (steps, 0..) |step, index| {
        const id = try std.fmt.allocPrint(alloc, "call_{d}", .{index});
        var args: std.json.ObjectMap = .empty;
        try args.put(alloc, "command", .{ .string = step[0] });
        var act: std.json.ObjectMap = .empty;
        try act.put(alloc, "command", .{ .string = step[0] });
        if (step[1].len > 0) {
            try args.put(alloc, "description", .{ .string = step[1] });
            try act.put(alloc, "description", .{ .string = step[1] });
        }
        var function: std.json.ObjectMap = .empty;
        try function.put(alloc, "name", .{ .string = "bash" });
        try function.put(alloc, "arguments", .{ .string = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = args }, .{}) });
        var call: std.json.ObjectMap = .empty;
        try call.put(alloc, "id", .{ .string = id });
        try call.put(alloc, "type", .{ .string = "function" });
        try call.put(alloc, "function", .{ .object = function });
        try calls.append(.{ .object = call });
        try act.put(alloc, "tool_call_id", .{ .string = id });
        try actions.append(.{ .object = act });
    }
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "tool_calls", .{ .array = calls });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

fn finalReply(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = text });
    return .{ .object = m };
}

test "app detallada: título del modelo, comando, resultado, diff y viñeta de la respuesta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var th = std.Io.Threaded.init(alloc, .{});
    try tmp.dir.writeFile(th.io(), .{ .sub_path = "a.txt", .data = "uno\ndos\ntres\n" });

    var app = try app_mod.ThriftyApp.init(alloc, .{
        .tool_rows = .detailed,
        .cwd = dir,
        .reply_values = &.{
            try stepReply(alloc, &.{
                .{ "echo hola-detallado", "Say hello from bash" },
                .{ "printf 'uno\\nDOS\\ntres\\n' > a.txt", "Uppercase the second line" },
                .{ "ls", "" },
            }),
            try finalReply(alloc, "Listo: cambié la segunda línea."),
        },
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{ .cwd = dir }) },
    });
    defer app.deinit();
    for ("haz el cambio") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const t = try stripSgr(alloc, try app.transcriptTextForTesting(alloc));
    // Paso con título y salida a la vista.
    try expectContains(t, "⏺ Say hello from bash\n  ⎿  $ echo hola-detallado\n     hola-detallado\n");
    // Edición pura: solo su diff (el comando no imprimió nada).
    try testing.expect(std.mem.indexOf(u8, t, "Uppercase the second line") == null);
    try expectContains(t, "⏺ Update(a.txt)\n  ⎿  Added 1 line, removed 1 line\n");
    try expectContains(t, "2 - dos");
    try expectContains(t, "2 + DOS");
    // Sin descripción: título de respaldo.
    try expectContains(t, "⏺ List files\n  ⎿  $ ls\n");
    // La respuesta abre con la viñeta de trabajo terminado.
    try expectContains(t, "⏺ Listo: cambié la segunda línea.");
    // Nada del formato compacto de fx en este modo.
    try testing.expect(std.mem.indexOf(u8, t, "● Ran") == null);
}

test "app detallada: un comando que falla enseña el final y el exit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .tool_rows = .detailed,
        .reply_values = &.{
            try stepReply(alloc, &.{.{ "echo antes; echo fallo-real >&2; exit 3", "Run the failing check" }}),
            try finalReply(alloc, "Falló."),
        },
        .env = .{ .local = try miniswe.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();
    for ("prueba") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const t = try stripSgr(alloc, try app.transcriptTextForTesting(alloc));
    try expectContains(t, "⏺ Run the failing check\n  ⎿  $ echo antes; echo fallo-real >&2; exit 3\n     antes\n     fallo-real\n     Exited 3\n");
}

test "schema: bash con description opcional solo cuando se pide; el parser la conserva" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at = miniswe.models.actions_toolcall;
    const plain_tool = try at.bashTool(a);
    const described = try at.bashToolDescribed(a);
    const props = described.object.get("function").?.object.get("parameters").?.object.get("properties").?.object;
    try testing.expect(props.get("description") != null);
    try testing.expect(props.get("command") != null);
    // El BASH_TOOL de paridad sigue sin el campo.
    const plain_props = plain_tool.object.get("function").?.object.get("parameters").?.object.get("properties").?.object;
    try testing.expect(plain_props.get("description") == null);
    // Solo "command" es obligatorio.
    const required = described.object.get("function").?.object.get("parameters").?.object.get("required").?.array.items;
    try testing.expectEqual(@as(usize, 1), required.len);

    var function: std.json.ObjectMap = .empty;
    try function.put(a, "name", .{ .string = "bash" });
    try function.put(a, "arguments", .{ .string = "{\"command\":\"ls\",\"description\":\"List the repo\"}" });
    var call: std.json.ObjectMap = .empty;
    try call.put(a, "id", .{ .string = "c1" });
    try call.put(a, "function", .{ .object = function });
    const parsed = try at.parseToolcallActions(a, &.{.{ .object = call }}, "{{error}}", null);
    try testing.expectEqualStrings("List the repo", parsed.actions[0].object.get("description").?.string);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "edit_watch: dispositivos y FIFOs no se leen (no bloquean la TUI)" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer a.free(dir);
    const fifo = try std.fmt.allocPrint(a, "{s}/canal.pipe", .{dir});
    defer a.free(fifo);
    const fifo_z = try a.dupeSentinel(u8, fifo, 0);
    defer a.free(fifo_z);
    try testing.expectEqual(@as(c_int, 0), mkfifo(fifo_z, 0o600));
    // Si se leyeran, este capture se quedaría colgado para siempre.
    var snap = try edit_watch.capture(a, dir, "cat canal.pipe /dev/stdin /dev/tty > /dev/null");
    defer snap.deinit(a);
    const list = try edit_watch.changes(a, &snap);
    defer edit_watch.freeChanges(a, list);
    try testing.expectEqual(@as(usize, 0), list.len);
}

test "renderFileChange: conversion CRLF -> LF reporta cambio de finales de linea" {
    const a = testing.allocator;
    const pal = rows.Palette.plain;
    const crlf_to_lf = try rows.renderFileChange(a, .{
        .path = "test.txt",
        .before = "linea1\r\nlinea2\r\n",
        .after = "linea1\nlinea2\n",
    }, 80, pal);
    defer a.free(crlf_to_lf);
    try testing.expect(std.mem.indexOf(u8, crlf_to_lf, "Line endings changed (CRLF → LF)") != null);

    const lf_to_crlf = try rows.renderFileChange(a, .{
        .path = "test.txt",
        .before = "linea1\nlinea2\n",
        .after = "linea1\r\nlinea2\r\n",
    }, 80, pal);
    defer a.free(lf_to_crlf);
    try testing.expect(std.mem.indexOf(u8, lf_to_crlf, "Line endings changed (LF → CRLF)") != null);
}
