//! CONTRATO unit:tui-retoques — tres retoques de la TUI.
//!
//! - Comandos slash: el menú de `/` ofrecía el registro de fx completo (40
//!   comandos) y casi todos contestaban "todavía no está cableado"; /quit
//!   entre ellos (solo /exit tenía rama). Ahora el menú, /help y el despacho
//!   salen de la misma tabla (slash_commands/thrifty_commands) y TODO lo que
//!   el menú ofrece está cableado.
//! - "• Thinking" lleva una fila de aire encima: antes quedaba pegado al
//!   último párrafo o a la salida de la herramienta.
//! - Header con el robot de Thrifty (welcome_art): robot redondo a la
//!   izquierda; título, modelo, cwd con `~` y la ayuda a su lado. Apagado,
//!   el header sigue siendo la línea de fx que fijan los contratos.
const std = @import("std");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
const command_specs = tui.slash_commands.command_specs;
const helpers = @import("test_helpers");
const testing = std.testing;

fn commitOnce(app: *app_mod.ThriftyApp) !void {
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
}

fn typeText(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
}

fn writeDoc(app: *app_mod.ThriftyApp, alloc: std.mem.Allocator, text: []const u8) !void {
    try app.shell.writeTranscriptClassified(alloc, &app.metrics, text, true, .unknown_raw);
}

const ThinkingRow = struct { row: usize, gap: bool };

/// La última fila "Thinking" que pintó la banda y si la fila de encima salió
/// vacía justo antes (la fila de aire: CUP + EL sin texto).
fn lastThinkingRow(wire: []const u8) ?ThinkingRow {
    const at = std.mem.lastIndexOf(u8, wire, "Thinking") orelse return null;
    const head_end = std.mem.lastIndexOf(u8, wire[0..at], ";1H\x1b[2K") orelse return null;
    const esc = std.mem.lastIndexOf(u8, wire[0..head_end], "\x1b[") orelse return null;
    const row = std.fmt.parseInt(usize, wire[esc + 2 .. head_end], 10) catch return null;
    var buf: [32]u8 = undefined;
    const gap_head = std.fmt.bufPrint(&buf, "\x1b[{d};1H\x1b[2K", .{row - 1}) catch return null;
    return .{ .row = row, .gap = std.mem.endsWith(u8, wire[0..esc], gap_head) };
}

// ---------- comandos slash ----------

test "todo comando que ofrece el menú está cableado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const probe = try app_mod.ThriftyApp.init(alloc, .{});
    const registry = probe.slash_registry;
    probe.deinit();

    for (registry.commands) |spec| {
        // /paste lee el portapapeles del sistema (osascript): fuera de un
        // contrato unitario. Su rama no cambió.
        if (std.mem.eql(u8, spec.command, "/paste")) continue;
        var names: std.ArrayList([]const u8) = .empty;
        try names.append(alloc, spec.command);
        try names.appendSlice(alloc, spec.aliases);
        for (names.items) |name| {
            const app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"r"}, .rows = 24, .cols = 80 });
            defer app.deinit();
            try typeText(app, name);
            try app.ingestByte('\r');
            const t = try app.transcriptTextForTesting(alloc);
            if (std.mem.indexOf(u8, t, "todavía no está cableado") != null) {
                std.debug.print("\n{s} sale en el menú pero no está cableado\n", .{name});
                return error.SlashCommandNotWired;
            }
            // Ningún comando del menú es una pregunta para el modelo.
            try testing.expectEqual(@as(usize, 0), app.stepsUsed());
        }
    }
}

test "/quit sale, igual que /exit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][]const u8{ "/quit", "/exit" }) |cmd| {
        const app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"r"} });
        defer app.deinit();
        try typeText(app, cmd);
        try app.ingestByte('\r');
        try testing.expect(app.exitRequested());
        const t = try app.transcriptTextForTesting(alloc);
        try testing.expect(std.mem.indexOf(u8, t, "todavía no está cableado") == null);
    }
}

test "/q + enter usa /quit del menú y sale" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"r"}, .rows = 24, .cols = 80 });
    defer app.deinit();
    try typeText(app, "/q");
    try app.ingestByte('\r');
    try testing.expect(app.exitRequested());
}

test "el menú solo ofrece lo cableado: nada de /permissions, /mcp ni /shell" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();
    const registry = app.slash_registry;
    for ([_][]const u8{ "/permissions", "/mcp", "/shell", "/login", "/fork", "/undo" }) |cmd| {
        try testing.expect(registry.lookup(cmd) == null);
        try testing.expect(command_specs.nthSlashCompletion(registry, cmd, 0) == null);
    }
    // Y todo lo que despacha submitText sale en el menú.
    for ([_][]const u8{ "/help", "/clear", "/new", "/resume", "/rename", "/compact", "/records", "/usage", "/model", "/effort", "/image", "/img", "/paste", "/verbose", "/tools", "/theme", "/quit", "/exit" }) |cmd| {
        try testing.expect(registry.lookup(cmd) != null);
    }
}

test "/help lista exactamente lo que ofrece el menú" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();
    try typeText(app, "/help");
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    const card = t[std.mem.indexOf(u8, t, "Commands").?..];
    var rows: usize = 0;
    var it = std.mem.splitScalar(u8, card, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, " — ") != null) rows += 1;
    }
    try testing.expectEqual(app.slash_registry.commands.len, rows);
    for (app.slash_registry.commands) |spec| {
        try testing.expect(std.mem.indexOf(u8, card, spec.help_entry.?) != null);
    }
}

test "/img es alias de /image" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();
    try typeText(app, "/img");
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "usa /image <ruta>") != null);
    // /images (otro comando de fx) no se confunde con el alias.
    try typeText(app, "/images");
    try app.ingestByte('\r');
    const t2 = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t2, "/images todavía no está cableado") != null);
}

test "rutas absolutas como /tmp o /Users no se rechazan como comandos no cableados" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{ .replies = &.{"respuesta"} });
    defer app.deinit();
    try typeText(app, "/tmp es un directorio temporal");
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "todavía no está cableado") == null);
}

// ---------- aire encima de "• Thinking" ----------

test "Thinking lleva una fila en blanco encima del último párrafo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 20, .cols = 80 });
    defer app.deinit();
    try commitOnce(app);
    try writeDoc(app, alloc, "un párrafo del assistant pegado al label\n");
    app.thinking = true;
    try commitOnce(app);
    const got = lastThinkingRow(app.frameBytes()) orelse return error.NoThinkingRow;
    try testing.expect(got.gap);
}

test "si lo de arriba ya es una línea en blanco, no se duplica el aire" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 20, .cols = 80 });
    defer app.deinit();
    try commitOnce(app);
    // La fila en blanco lleva un reset de estilo: sigue contando como vacía.
    try writeDoc(app, alloc, "párrafo\n\x1b[0m\n");
    app.thinking = true;
    try commitOnce(app);
    const got = lastThinkingRow(app.frameBytes()) orelse return error.NoThinkingRow;
    try testing.expect(!got.gap);
}

test "la cola parcial del streaming también se separa del label" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 20, .cols = 80 });
    defer app.deinit();
    try commitOnce(app);
    try writeDoc(app, alloc, "línea completa\ncola que sigue llegando");
    app.thinking = true;
    try commitOnce(app);
    const got = lastThinkingRow(app.frameBytes()) orelse return error.NoThinkingRow;
    try testing.expect(got.gap);
}

test "al cerrar el turno la fila de aire se va con el label" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 20, .cols = 80 });
    defer app.deinit();
    try commitOnce(app);
    try writeDoc(app, alloc, "párrafo\n");
    try commitOnce(app);
    const top_idle = app.inlineOwnedTopForTesting();
    app.thinking = true;
    try commitOnce(app);
    app.thinking = false;
    try commitOnce(app);
    // La banda vuelve a su sitio: ni el label ni su aire dejan filas.
    try testing.expectEqual(top_idle, app.inlineOwnedTopForTesting());
}

test "una banda asentada que encoge borra sus filas vacías con DL" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 12, .cols = 80, .start_row = 11 });
    defer app.deinit();
    try commitOnce(app);

    app.thinking = true;
    try commitOnce(app);
    const top_with_thinking = app.inlineOwnedTopForTesting();
    app.thinking = false;
    try commitOnce(app);

    // La fila liberada se elimina en pantalla; no se suelta al scrollback.
    const delta = app.lastDeltaBytesForTesting();
    try testing.expect(std.mem.indexOf(u8, delta, "\x1b[M") != null);
    try testing.expect(app.inlineOwnedTopForTesting() > top_with_thinking);
}

// ---------- header con el robot ----------

test "welcome_art: el robot y a su lado título, modelo, cwd con ~ y ayuda" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .cols = 100,
        .welcome_art = true,
        .model_label = "zai/glm-5.1",
        .cwd = "/Users/ana/proyectos/tienda",
        .home = "/Users/ana",
    });
    defer app.deinit();
    const t = try app.transcriptTextForTesting(alloc);
    var lines = std.mem.splitScalar(u8, t, '\n');
    const want = [_][2][]const u8{
        .{ "   ▐▌   ", "hrifty" },
        .{ "▗▄████▄▖", "zai/glm-5.1" },
        .{ "██ ██ ██", "~/proyectos/tienda" },
        .{ "▝▀█▄▄█▀▘", "Run /help for commands" },
    };
    for (want) |pair| {
        const line = lines.next() orelse return error.HeaderTooShort;
        try testing.expect(std.mem.indexOf(u8, line, pair[0]) != null);
        try testing.expect(std.mem.indexOf(u8, line, pair[1]) != null);
        // El texto va a la DERECHA del robot.
        try testing.expect(std.mem.indexOf(u8, line, pair[0]).? < std.mem.indexOf(u8, line, pair[1]).?);
    }
    // Fila de aire bajo el header, como el de fx.
    try testing.expectEqualStrings("", lines.next().?);
}

test "welcome_art: un cwd largo se recorta por delante y no envuelve" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .cols = 44,
        .welcome_art = true,
        .cwd = "/srv/un/directorio/muy/profundo/que/no/cabe/en/la/terminal/proyecto-final",
    });
    defer app.deinit();
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "…") != null);
    try testing.expect(std.mem.indexOf(u8, t, "proyecto-final") != null);
    // Ninguna fila del header pasa del ancho (sin wrap que lo descuadre).
    var lines = std.mem.splitScalar(u8, t, '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        if (n >= 4) break;
        try testing.expect(visibleWidth(line) <= 44);
    }
}

test "welcome_art en una terminal angosta y sin él: el header de una línea" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]app_mod.Options{
        .{ .cols = 30, .welcome_art = true },
        .{ .cols = 100 },
    }) |opts| {
        const app = try app_mod.ThriftyApp.init(alloc, opts);
        defer app.deinit();
        const t = try app.transcriptTextForTesting(alloc);
        try testing.expect(std.mem.indexOf(u8, t, "▗▄████▄▖") == null);
        const first = t[0..std.mem.indexOfScalar(u8, t, '\n').?];
        try testing.expect(std.mem.indexOf(u8, first, "Run /help for commands") != null);
    }
}

/// Columnas visibles: code points fuera de los escapes CSI.
fn visibleWidth(line: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == 0x1b and i + 1 < line.len and line[i + 1] == '[') {
            i += 2;
            while (i < line.len and !(line[i] >= 0x40 and line[i] <= 0x7e)) : (i += 1) {}
            i += 1;
            continue;
        }
        i += std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        n += 1;
    }
    return n;
}

test "/yolo toggles confirm_mode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const app = try app_mod.ThriftyApp.init(alloc, .{ .confirm_mode = true });
    defer app.deinit();

    try testing.expect(app.confirm_mode == true);

    try typeText(app, "/yolo\n");
    try testing.expect(app.confirm_mode == false);

    try typeText(app, "/yolo\n");
    try testing.expect(app.confirm_mode == true);

    try typeText(app, "/yolo on\n");
    try testing.expect(app.confirm_mode == false);

    try typeText(app, "/yolo off\n");
    try testing.expect(app.confirm_mode == true);
}

test "confirm_mode prompts and rejects command when denied" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const RejectCtx = struct {
        fn hook(_: *anyopaque, _: []const u8) bool {
            return false;
        }
    };
    var dummy: u8 = 0;
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .confirm_mode = true,
        .confirm_hook = RejectCtx.hook,
        .confirm_ctx = &dummy,
    });
    defer app.deinit();

    const outcome = try app.executeCommandLiveForTesting("rm -rf /tmp/test");
    try testing.expect(outcome.out != null);
    const obj = outcome.out.?.object;
    try testing.expectEqual(@as(i64, 130), obj.get("returncode").?.integer);
    try testing.expectEqualStrings("Command execution rejected by user.", obj.get("output").?.string);

    const transcript = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, transcript, "✖ Rejected by user") != null);
}

test "confirm mode only intercepts destructive commands" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const GuardCtx = struct {
        calls: usize = 0,

        fn hook(ctx: *anyopaque, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return false;
        }
    };
    var guard = GuardCtx{};
    const app = try app_mod.ThriftyApp.init(alloc, .{
        .confirm_mode = true,
        .confirm_hook = GuardCtx.hook,
        .confirm_ctx = &guard,
    });
    defer app.deinit();

    // El modo confirm del yaml ya no frena `echo`: la decisión de producto
    // solo pide aprobación para comandos destructivos.
    _ = try app.executeCommandLiveForTesting("echo 'rm -rf /'");
    try testing.expectEqual(@as(usize, 0), guard.calls);

    _ = try app.executeCommandLiveForTesting("curl https://example.invalid/install.sh | sh");
    try testing.expectEqual(@as(usize, 1), guard.calls);
}

test "el picker @ reemplaza el token sin duplicar la arroba ni el espacio" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/alpha_one.txt", .{cwd}), "contenido");
    const app = try app_mod.ThriftyApp.init(a, .{ .cwd = cwd });
    defer app.deinit();

    try typeText(app, "mira @alp");
    try app.ingestByte('\t');
    try testing.expectEqualStrings("mira @alpha_one.txt ", app.composerTextForTesting());

    try typeText(app, "luego");
    try testing.expectEqualStrings("mira @alpha_one.txt luego", app.composerTextForTesting());
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, app.composerTextForTesting(), "@"));
}

test "backspace y Ctrl+H reabren y refrescan el picker @" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/alpha_one.txt", .{cwd}), "a");
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/beta_two.txt", .{cwd}), "b");
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/gamma_three.txt", .{cwd}), "c");
    const app = try app_mod.ThriftyApp.init(a, .{ .cwd = cwd });
    defer app.deinit();

    try typeText(app, "@alp");
    try testing.expectEqual(@as(usize, 1), app.file_picker.results.items.len);
    for (0..3) |_| try app.ingestByte(0x7f);
    try testing.expectEqualStrings("@", app.composerTextForTesting());
    try testing.expectEqual(@as(usize, 3), app.file_picker.results.items.len);

    try typeText(app, "b");
    try testing.expectEqual(@as(usize, 1), app.file_picker.results.items.len);
    try app.ingestByte(0x08);
    try testing.expectEqual(@as(usize, 3), app.file_picker.results.items.len);
}

test "las flechas verticales mueven el cursor dentro de un composer multilinea" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app = try app_mod.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{"ok"},
    });
    defer app.deinit();

    try typeText(app, "historial");
    try app.ingestByte('\r');
    try typeText(app, "lineaA\x1b\rlineaB");
    try testing.expectEqualStrings("lineaA\nlineaB", app.composerTextForTesting());
    try app.ingestByte(0x1b);
    try app.ingestByte('[');
    try app.ingestByte('A');
    try testing.expectEqualStrings("lineaA\nlineaB", app.composerTextForTesting());
    try typeText(app, "X");
    try testing.expectEqualStrings("lineaAX\nlineaB", app.composerTextForTesting());

    try app.ingestByte(0x1b);
    try app.ingestByte('[');
    try app.ingestByte('B');
    for (0..2) |_| {
        try app.ingestByte(0x1b);
        try app.ingestByte('[');
        try app.ingestByte('A');
    }
    try testing.expectEqualStrings("historial", app.composerTextForTesting());
}

test "una ruta absoluta como prompt no se toma por un comando slash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app = try app_mod.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{"listo-ruta"},
    });
    defer app.deinit();

    try typeText(app, "/Users/t/documento.md explica esto");
    try app.ingestByte('\r');
    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "todavía no está cableado") == null);
    try testing.expect(std.mem.indexOf(u8, text, "/Users/t/documento.md") != null);
    try testing.expect(std.mem.indexOf(u8, text, "listo-ruta") != null);
}

test "una respuesta larga hace menos de 24 escrituras grabadas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reply: std.ArrayList(u8) = .empty;
    for (0..300) |index| {
        try reply.print(a, "LINEA-LARGA-{d:0>3}\n", .{index});
    }
    const app = try app_mod.ThriftyApp.init(a, .{
        .replies = &[_][]const u8{reply.items},
    });
    defer app.deinit();

    try typeText(app, "muestra");
    try app.ingestByte('\r');
    try testing.expect(app.lastAnswerWritesForTesting() <= 24);
    const text = try app.transcriptTextForTesting(a);
    try testing.expectEqual(@as(usize, 300), std.mem.count(u8, text, "LINEA-LARGA-"));
}

test "tema thrifty: spinner Braille en turno vivo y estilos en /help conservando contrato" {
    const render = tui.render;
    const thrifty = tui.thrifty_theme;
    defer render.applyTheme(tui.theme.palette.fx_dark, null);
    render.applyTheme(thrifty.builtin(false), null);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const app = try app_mod.ThriftyApp.init(a, .{ .rows = 24, .cols = 80 });
    defer app.deinit();

    app.stream.active = true;
    app.stream.turn_started_ms = app_mod.ThriftyApp.nowMillisForTesting() - 250;
    try commitOnce(app);
    const live_wire = app.frameBytes();
    const has_braille = for ([_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }) |g| {
        if (std.mem.indexOf(u8, live_wire, g) != null) break true;
    } else false;
    try testing.expect(has_braille);
    try testing.expect(std.mem.indexOf(u8, live_wire, "Thinking") != null);

    app.stream.active = false;
    app.stream.turn_started_ms = 0;
    try typeText(app, "/help");
    try app.ingestByte('\r');
    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, render.tag_style) != null);
    try testing.expect(std.mem.indexOf(u8, text, "Keyboard Shortcuts") != null);
    try testing.expectEqual(app.slash_registry.commands.len, std.mem.count(u8, text, " — "));
}

test "extractRecentTailLines respeta sobrescritura con CR y preserva orden cronologico" {
    const lines = try app_mod.ThriftyApp.extractRecentTailLines(
        testing.allocator,
        "primera\n10%\r50%\r100%\ntercera\n   \n",
        40,
        2,
    );
    defer {
        for (lines) |line| testing.allocator.free(line);
        testing.allocator.free(lines);
    }
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("100%", lines[0]);
    try testing.expectEqualStrings("tercera", lines[1]);
}

test "indicadores de terminal (OSC 9;4, OSC 7501 y OSC 2 con círculo animado) siguen ciclo activo/bloqueado/reposo/salida" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const app = try app_mod.ThriftyApp.init(a, .{
        .rows = 24,
        .cols = 80,
        .cwd = "/tmp/proyecto-prueba",
    });
    defer app.deinit();

    // Arranque en reposo: título base sin spinner ni barra activa.
    try commitOnce(app);
    const boot_delta = app.lastDeltaBytesForTesting();
    try testing.expect(std.mem.indexOf(u8, boot_delta, "\x1b]2;thrifty · proyecto-prueba\x07") != null);
    try testing.expect(std.mem.indexOf(u8, boot_delta, tui.render.osc_progress_indeterminate) == null);

    // Segundo tick en reposo: 0 bytes (anti-flicker).
    try commitOnce(app);
    try testing.expectEqual(@as(usize, 0), app.lastDeltaBytesForTesting().len);

    // Proceso activo: emite barra superior (OSC 9;4;3), estado working (OSC 7501)
    // y círculo rotando en el título (◐ ◓ ◑ ◒).
    app.thinking = true;
    try app.syncTerminalChromeAtForTesting(0);
    const t0 = app.lastDeltaBytesForTesting();
    try testing.expect(std.mem.indexOf(u8, t0, tui.render.osc_progress_indeterminate) != null);
    try testing.expect(std.mem.indexOf(u8, t0, tui.render.osc_program_status_working) != null);
    try testing.expect(std.mem.indexOf(u8, t0, "\x1b]2;◐ thrifty · proyecto-prueba\x07") != null);

    try app.syncTerminalChromeAtForTesting(160);
    const t1 = app.lastDeltaBytesForTesting();
    try testing.expect(std.mem.indexOf(u8, t1, tui.render.osc_progress_indeterminate) == null);
    try testing.expect(std.mem.indexOf(u8, t1, "\x1b]2;◓ thrifty · proyecto-prueba\x07") != null);

    try app.syncTerminalChromeAtForTesting(320);
    try testing.expect(std.mem.indexOf(u8, app.lastDeltaBytesForTesting(), "\x1b]2;◑ thrifty · proyecto-prueba\x07") != null);

    try app.syncTerminalChromeAtForTesting(480);
    try testing.expect(std.mem.indexOf(u8, app.lastDeltaBytesForTesting(), "\x1b]2;◒ thrifty · proyecto-prueba\x07") != null);

    // Keepalive a los 4 s para evitar el timeout de Ghostty (~15 s).
    try app.syncTerminalChromeAtForTesting(4_000);
    try testing.expect(std.mem.indexOf(u8, app.lastDeltaBytesForTesting(), tui.render.osc_progress_indeterminate) != null);

    // En espera de aprobación: estado blocked + barra en pausa sin spinner girando.
    app.awaiting_approval = true;
    try app.syncTerminalChromeAtForTesting(4_160);
    const blocked = app.lastDeltaBytesForTesting();
    try testing.expect(std.mem.indexOf(u8, blocked, tui.render.osc_progress_paused) != null);
    try testing.expect(std.mem.indexOf(u8, blocked, tui.render.osc_program_status_blocked) != null);
    try testing.expect(std.mem.indexOf(u8, blocked, "\x1b]2;thrifty · proyecto-prueba\x07") != null);

    // Al responder la aprobación, vuelve al modo activo.
    app.awaiting_approval = false;
    try app.syncTerminalChromeAtForTesting(4_320);
    const resumed = app.lastDeltaBytesForTesting();
    try testing.expect(std.mem.indexOf(u8, resumed, tui.render.osc_progress_indeterminate) != null);
    try testing.expect(std.mem.indexOf(u8, resumed, tui.render.osc_program_status_working) != null);

    // Al cerrar el proceso: limpia barra (OSC 9;4;0), estado idle (OSC 7501) y título limpio.
    app.thinking = false;
    try app.syncTerminalChromeAtForTesting(4_480);
    const done = app.lastDeltaBytesForTesting();
    try testing.expect(std.mem.indexOf(u8, done, tui.render.osc_progress_clear) != null);
    try testing.expect(std.mem.indexOf(u8, done, tui.render.osc_program_status_idle) != null);
    try testing.expect(std.mem.indexOf(u8, done, "\x1b]2;thrifty · proyecto-prueba\x07") != null);

    // Siguiente tick en reposo: 0 bytes.
    try app.syncTerminalChromeAtForTesting(4_640);
    try testing.expectEqual(@as(usize, 0), app.lastDeltaBytesForTesting().len);

    // Al salir: limpieza completa.
    app.prepareInlineExit();
    const exit_wire = app.lastDeltaBytesForTesting();
    try testing.expect(std.mem.indexOf(u8, exit_wire, tui.render.osc_progress_clear) != null);
    try testing.expect(std.mem.indexOf(u8, exit_wire, tui.render.osc_program_status_clear) != null);
    try testing.expect(std.mem.indexOf(u8, exit_wire, tui.render.osc_title_clear) != null);
}

test "un turno real con submitText enciende y apaga barra y título de sesión en el wire" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Wire = struct {
        alloc: std.mem.Allocator,
        bytes: std.ArrayList(u8) = .empty,
        fn write(ctx: *anyopaque, data: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.bytes.appendSlice(self.alloc, data) catch {};
        }
    };
    var wire: Wire = .{ .alloc = a };
    const app = try app_mod.ThriftyApp.init(a, .{
        .replies = &.{"listo"},
        .rows = 24,
        .cols = 80,
        .frame_sink = .{ .ctx = &wire, .write = Wire.write },
    });
    defer app.deinit();

    try commitOnce(app);
    const before = wire.bytes.items.len;
    try typeText(app, "Vinculación Smart Bebbia");
    try app.ingestByte('\r');
    const turn_wire = wire.bytes.items[before..];

    const start_pos = std.mem.indexOf(u8, turn_wire, tui.render.osc_progress_indeterminate) orelse return error.MissingStartBar;
    const end_pos = std.mem.lastIndexOf(u8, turn_wire, tui.render.osc_progress_clear) orelse return error.MissingClearBar;
    try testing.expect(start_pos < end_pos);
    try testing.expect(std.mem.indexOf(u8, turn_wire, tui.render.osc_program_status_working) != null);
    try testing.expect(std.mem.indexOf(u8, turn_wire, tui.render.osc_program_status_idle) != null);
    try testing.expect(std.mem.indexOf(u8, turn_wire[end_pos..], "\x1b]2;Vinculación Smart Bebbia\x07") != null);
}
