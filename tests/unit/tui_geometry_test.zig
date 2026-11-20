//! Contratos de GEOMETRÍA del MODELO INLINE de fx (FIX POST-ENTREGA 25,
//! PLAN_CARCASA): la conversación se imprime al buffer PRIMARIO del terminal
//! — cada línea que no cabe scrollea al scrollback NATIVO — y la TUI solo
//! posee la franja inferior (cola parcial + "• Thinking" + footer), que
//! sigue el borde vivo como el prompt de un shell y al desbordar se ancla
//! al fondo con newlines de asiento (fx: adopción/release de filas propias).
//!
//! Wire: el append del documento LLEVA newlines (así scrollea el terminal);
//! los ticks de banda son solo filas CUP absolutas sin newlines; el resize
//! reconcilia (2J + replay de la cola); /clear limpia pantalla Y scrollback;
//! la salida inline borra la franja propia y NO toca la pantalla alterna.
//!
//! Además contratos de edición fx: flechas, borrado por palabra/línea,
//! historial ↑/↓, /help y el allocator por-query del hilo del modelo.

const std = @import("std");
const tui = @import("miniswe").tui;
const app_mod = tui.app;
const root = @import("miniswe");
const testing = std.testing;

fn toolcallReply(alloc: std.mem.Allocator, cmd: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    try function.put(alloc, "arguments", .{ .string = try std.fmt.allocPrint(alloc, "{{\"command\":\"{s}\"}}", .{cmd}) });
    var call: std.json.ObjectMap = .empty;
    try call.put(alloc, "id", .{ .string = "call_1" });
    try call.put(alloc, "type", .{ .string = "function" });
    try call.put(alloc, "function", .{ .object = function });
    var calls = std.json.Array.init(alloc);
    try calls.append(.{ .object = call });
    var act: std.json.ObjectMap = .empty;
    try act.put(alloc, "command", .{ .string = cmd });
    try act.put(alloc, "tool_call_id", .{ .string = "call_1" });
    var actions = std.json.Array.init(alloc);
    try actions.append(.{ .object = act });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = actions });
    try extra.put(alloc, "cost", .{ .float = 0.01 });
    try extra.put(alloc, "prompt_tokens", .{ .integer = 100 });
    try extra.put(alloc, "completion_tokens", .{ .integer = 20 });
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
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "cost", .{ .float = 0.01 });
    try extra.put(alloc, "prompt_tokens", .{ .integer = 50 });
    try extra.put(alloc, "completion_tokens", .{ .integer = 10 });
    try m.put(alloc, "extra", .{ .object = extra });
    return .{ .object = m };
}

fn commitOnce(app: *app_mod.ThriftyApp) !void {
    var should_exit = false;
    const cb = app.callbacks(&should_exit);
    try cb.commit_frame(cb.ctx);
}

fn typeText(app: *app_mod.ThriftyApp, text: []const u8) !void {
    for (text) |b| try app.ingestByte(b);
}

// ---------- geometría inline: franja propia y borde vivo ----------

test "el footer queda anclado al fondo tras el asiento (default)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 10, .cols = 40 });
    defer app.deinit();
    try commitOnce(app);

    const frame = app.frameBytes();
    // layoutFromSize(10,40,4): divisor 7, input 8, divisor 9, hint 10.
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[7;1H") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[8;1H") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[9;1H") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[10;1H") != null);
    // Cursor del composer posicionado en la fila de input y visible.
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[8;") != null);
    try testing.expect(std.mem.endsWith(u8, frame, "\x1b[?25h"));
}

test "la banda sigue el borde vivo al arrancar (fila del probe CPR)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // El shell dejó el cursor en la fila 2: welcome (2 filas) + banda 4
    // caben SIN desbordar — la banda queda pegada al contenido, no al fondo.
    var app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 10, .cols = 40, .start_row = 2 });
    defer app.deinit();
    try commitOnce(app);

    const owned = app.inlineOwnedTopForTesting();
    try testing.expect(owned >= 4 and owned <= 6);
    // Nunca se escribió la fila del fondo: la banda sigue al borde vivo.
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "\x1b[10;1H") == null);
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "Run /help") != null);
}

test "statusline: la rama git es del cwd, no de un padre ajeno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/repo", .{tmp.sub_path[0..]});
    const child = try std.fmt.allocPrint(alloc, "{s}/package", .{repo});
    const git_dir = try std.fmt.allocPrint(alloc, "{s}/.git", .{repo});
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, git_dir);
    const head = try std.fmt.allocPrint(alloc, "{s}/HEAD", .{git_dir});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = head, .data = "ref: refs/heads/main\n" });

    const in_child = try app_mod.ThriftyApp.init(alloc, .{ .cwd = child });
    defer in_child.deinit();
    try testing.expect(in_child.gitBranchForTesting() == null);

    const in_repo = try app_mod.ThriftyApp.init(alloc, .{ .cwd = repo });
    defer in_repo.deinit();
    try testing.expectEqualStrings("main", in_repo.gitBranchForTesting().?);
}

test "desborde: los newlines de asiento scrollean y anclan la banda al fondo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Cursor en la fila 6 de 10: welcome + banda desbordan → el asiento
    // scrollea el tope hacia el scrollback y la banda cae en 7..10.
    var app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 10, .cols = 40, .start_row = 6 });
    defer app.deinit();
    try commitOnce(app);

    const delta = app.lastDeltaBytesForTesting();
    try testing.expect(std.mem.indexOfScalar(u8, delta, '\n') != null);
    const frame = app.frameBytes();
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[7;1H") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[10;1H") != null);
    try testing.expectEqual(@as(u16, 7), app.inlineOwnedTopForTesting());
}

test "con transcript largo el footer sigue abajo y el tail cabe en la banda" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const line = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"; // 50 > 40 cols: 2 filas visuales
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(alloc);
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        try long.appendSlice(alloc, line);
        try long.append(alloc, '\n');
    }
    try long.appendSlice(alloc, "linea-final-xyz\n");
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 10,
        .cols = 40,
        .reply_values = &.{
            // El texto largo es la RESPUESTA (no la salida de un comando): la
            // salida de bash se compacta a 4 filas + hint (fx) y su cola no
            // vive en el transcript; el reconcile se prueba con el mensaje.
            try finalReply(alloc, try std.fmt.allocPrint(alloc, "{s}linea-final-xyz", .{long.items})),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    try typeText(app, "revisa");
    try app.ingestByte('\r');
    try commitOnce(app);
    // El cache de filas salta las re-emisiones sin cambio (anti-flicker):
    // forzamos el repintado completo con un ciclo de resize, como haría un
    // terminal real al cambiar de tamaño.
    try app.applyTerminalSize(11, 40);
    try app.applyTerminalSize(10, 40);
    try commitOnce(app);

    const frame = app.frameBytes();
    // El footer NO se mueve: sigue en sus filas absolutas.
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[7;1H") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[10;1H") != null);
    // El replay del reconcile conserva el final del mensaje (última parte
    // visible arriba del footer).
    try testing.expect(std.mem.indexOf(u8, frame, "linea-final-xyz") != null);
}

// ---------- wire inline: newlines del documento vs ticks de banda ----------

test "el append del documento imprime newlines al scrollback nativo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 10, .cols = 40 });
    defer app.deinit();
    try commitOnce(app);
    try typeText(app, "hola");
    try app.ingestByte('\r');

    // El turno del usuario entra al DOCUMENTO del terminal con sus newlines:
    // así scrollea al scrollback nativo (fx: el transcript se imprime).
    const frame = app.frameBytes();
    try testing.expect(std.mem.indexOf(u8, frame, "hola") != null);
    try testing.expect(std.mem.indexOfScalar(u8, frame, '\n') != null);
    // Todo el documento quedó liberado (sin cola parcial).
    try testing.expectEqual(app.shell.transcript.items.len, app.inlineDocEmittedForTesting());
}

test "tick de banda en reposo: sin newlines; idle: cero bytes al terminal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 10, .cols = 40 });
    defer app.deinit();
    try commitOnce(app);

    // Tecla al composer: solo cambia la fila del input de la franja propia.
    try typeText(app, "x");
    try commitOnce(app);
    const band_delta = app.lastDeltaBytesForTesting();
    try testing.expect(band_delta.len > 0);
    try testing.expect(std.mem.indexOfScalar(u8, band_delta, '\n') == null);

    // Tick en reposo: ni una sola escritura al terminal (anti-flicker).
    try commitOnce(app);
    try testing.expectEqual(@as(usize, 0), app.lastDeltaBytesForTesting().len);
}

test "streaming: la cola parcial es fila propia y se libera sin duplicar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 10, .cols = 40 });
    defer app.deinit();
    try commitOnce(app);

    // Cola parcial del streaming (línea sin cerrar): fila propia pintada.
    try app.shell.writeTranscript(alloc, &app.metrics, "marcador-parcial", true);
    try commitOnce(app);
    try testing.expect(std.mem.indexOf(u8, app.lastDeltaBytesForTesting(), "marcador-parcial") != null);

    // Al cerrar la línea se libera al documento: se re-emite UNA sola vez
    // (la franja se borró antes; nada queda duplicado en pantalla).
    try app.shell.writeTranscript(alloc, &app.metrics, "\n", true);
    try commitOnce(app);
    const n = std.mem.count(u8, app.lastDeltaBytesForTesting(), "marcador-parcial");
    try testing.expectEqual(@as(usize, 1), n);
}

// ---------- resize / clear / salida ----------

test "resize reconcilia: limpia la ventana y replaya la cola" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 10, .cols = 40 });
    defer app.deinit();
    try commitOnce(app);
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "\x1b[10;1H") != null);

    try app.applyTerminalSize(14, 50);
    try commitOnce(app);
    const delta = app.lastDeltaBytesForTesting();
    // El reconcile limpia la pantalla visible (el scrollback refloweado del
    // terminal se conserva) y replaya la cola que cabe: con el welcome corto
    // la banda vuelve a seguir el borde vivo en la geometría nueva (filas
    // 3..6 de las 14), sin tocar el fondo.
    // Se borra con ED 0 desde home, NUNCA con ED 2: Terminal.app (y kitty)
    // empujan la pantalla entera al scrollback con ED 2, y cada resize
    // dejaba la cola duplicada y las filas vacías de la ventana en el
    // historial (verificado con el history de Terminal.app).
    try testing.expect(std.mem.indexOf(u8, delta, "\x1b[H\x1b[J") != null);
    try testing.expect(std.mem.indexOf(u8, delta, "\x1b[2J") == null);
    try testing.expect(std.mem.indexOf(u8, delta, "\x1b[6;1H") != null);
    try testing.expect(std.mem.indexOf(u8, delta, "\x1b[14;1H") == null);
}

test "/clear limpia pantalla Y scrollback nativo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();
    try typeText(app, "go");
    try app.ingestByte('\r');
    try typeText(app, "/clear");
    try app.ingestByte('\r');

    const frame = app.frameBytes();
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[2J") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[3J") != null);
}

test "salida inline: la franja se borra y jamás se toca la pantalla alterna" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 10, .cols = 40 });
    defer app.deinit();
    try commitOnce(app);

    app.prepareInlineExit();
    const delta = app.lastDeltaBytesForTesting();
    // Borra la franja propia (ED 0J desde su borde) y baja el cursor bajo el
    // contenido: el shell retoma ABAJO de la conversación.
    try testing.expect(std.mem.indexOf(u8, delta, "\x1b[0J") != null);
    try testing.expect(std.mem.indexOf(u8, delta, "\r\n") != null);
    // La secuencia de restauración inline (fx normal_exit_restore) no sale
    // de pantalla alterna: la sesión nunca entró.
    try testing.expect(std.mem.indexOf(u8, tui.terminal.inline_exit_restore_sequence, "?1049") == null);
}

// ---------- edición fx: flechas, borrado, historial ----------

test "flechas y home/end mueven el cursor de edición" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();

    try typeText(app, "abc");
    try testing.expectEqual(@as(usize, 3), app.composer.edit_state.cursor);
    try typeText(app, "\x1b[D"); // ←
    try testing.expectEqual(@as(usize, 2), app.composer.edit_state.cursor);
    try typeText(app, "\x1b[D"); // ←
    try testing.expectEqual(@as(usize, 1), app.composer.edit_state.cursor);
    try typeText(app, "\x1b[C"); // →
    try testing.expectEqual(@as(usize, 2), app.composer.edit_state.cursor);
    try typeText(app, "\x1b[H"); // Home
    try testing.expectEqual(@as(usize, 0), app.composer.edit_state.cursor);
    try typeText(app, "\x1b[F"); // End
    try testing.expectEqual(@as(usize, 3), app.composer.edit_state.cursor);
}

test "ctrl+w borra palabra y ctrl+u borra hasta el inicio de línea" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();

    try typeText(app, "hola mundo");
    try app.ingestByte(0x17); // Ctrl+W
    try testing.expectEqualStrings("hola ", app.composer.edit_state.input.items);
    try app.ingestByte(0x15); // Ctrl+U
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);
}

test "el historial repone entradas con ↑ y ↓" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"),
            try finalReply(alloc, "ok1"),
            try toolcallReply(alloc, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"),
            try finalReply(alloc, "ok2"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    try typeText(app, "primera");
    try app.ingestByte('\r');
    try typeText(app, "segunda");
    try app.ingestByte('\r');
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);

    try typeText(app, "\x1b[A"); // ↑
    try testing.expectEqualStrings("segunda", app.composer.edit_state.input.items);
    try typeText(app, "\x1b[A"); // ↑
    try testing.expectEqualStrings("primera", app.composer.edit_state.input.items);
    try typeText(app, "\x1b[B"); // ↓
    try testing.expectEqualStrings("segunda", app.composer.edit_state.input.items);
    try typeText(app, "\x1b[B"); // ↓ → vuelve al draft vacío
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);
}

// ---------- /help ----------

test "/help lista comandos sin consultar al modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Sin modelo: si /help consultara al modelo, el turno fallaría ruidoso.
    var app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();

    try typeText(app, "/help");
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "/exit") != null);
    try testing.expectEqual(@as(usize, 0), app.stepsUsed());
    try testing.expectEqual(@as(usize, 0), app.messages.items.len);
}

// ---------- allocator por query (race §8) ----------

test "cada query recibe su propio arena aislado del allocator del render" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo hola-bash"),
            try finalReply(alloc, "listo"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();

    try typeText(app, "go");
    try app.ingestByte('\r');
    // Dos queries al modelo (tool call + final) + la ejecución del comando en
    // su propio hilo (fx: worker de ejecución): cada trabajo concurrente
    // tiene su arena aislada del allocator del render.
    try testing.expectEqual(@as(usize, 3), app.queryArenaCount());
}

// ---------- post-entrega 16+: hallazgos del agente aún abiertos ----------

test "el label del turno usa la gramática fx: 18m0s y tokens compactos" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();
    const now = app_mod.ThriftyApp.nowMillisForTesting();
    app.stream.turn_started_ms = now - (18 * 60) * 1000;
    app.turn_tokens_in = 0;
    app.turn_tokens_out = 0;
    // Forzamos el acumulado con un mensaje assistant con tokens.
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "prompt_tokens", .{ .integer = 4300 });
    try extra.put(alloc, "completion_tokens", .{ .integer = 1200000 });
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = "assistant" });
    try m.put(alloc, "content", .{ .string = "" });
    try m.put(alloc, "extra", .{ .object = extra });
    try app.messages.append(alloc, .{ .object = m });
    const label = try app.thinkingLabel(alloc);
    try testing.expect(std.mem.indexOf(u8, label, "18m0s") != null);
    try testing.expect(std.mem.indexOf(u8, label, "4.3k") != null);
    // Desde el millón la etiqueta usa M (contrato #42, PLAN_PARIDAD_CACHE_DSH
    // T3: un turno largo decía «↑12115k»). Bajo el millón, fx sin cambios.
    try testing.expect(std.mem.indexOf(u8, label, "1.2M") != null);
}

test "el blink del marcador sigue el half-period de 500 ms de fx" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();
    const t0: i64 = 1_000_000;
    app.stream.turn_started_ms = t0;
    try testing.expect(app.thinkingMarkerVisible(t0 + 100) == true);
    try testing.expect(app.thinkingMarkerVisible(t0 + 600) == false);
    try testing.expect(app.thinkingMarkerVisible(t0 + 1100) == true);
}

test "el composer muestra varias filas (inputRowLimit de fx)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 30, .cols = 80 });
    defer app.deinit();
    // Shift+Enter (kitty CSI u) inserta saltos de línea.
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        try typeText(app, "línea");
        try typeText(app, "\x1b[13;2u");
    }
    try testing.expect(app.composer.edit_state.input.items.len > 0);
    try testing.expect(app.composerWindowRowsForTesting() > 1);
}

test "la statusline lleva el workspace del cwd" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 10,
        .cols = 60,
        .cwd = "/tmp/mi-repo-auditor",
    });
    defer app.deinit();
    try commitOnce(app);
    try testing.expect(std.mem.indexOf(u8, app.frameBytes(), "mi-repo-auditor") != null);
}

test "/usage resume costo y tokens sin consultar al modelo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();
    try typeText(app, "go");
    try app.ingestByte('\r');
    try typeText(app, "/usage");
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "calls") != null);
    try testing.expect(std.mem.indexOf(u8, t, "↑") != null);
}

test "/clear vacía el transcript y la conversación" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .system_prompt = "sistema",
        .reply_values = &.{
            try toolcallReply(alloc, "echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();
    try typeText(app, "go");
    try app.ingestByte('\r');
    try testing.expect(app.messages.items.len > 1);
    try typeText(app, "/clear");
    try app.ingestByte('\r');
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "Run /help") == null);
    try testing.expectEqual(@as(usize, 1), app.messages.items.len);
}

test "steering: enter durante el turno encola con preview" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();
    app.thinking = true;
    try typeText(app, "siguiente pregunta");
    app.handleTurnInput("\r");
    try testing.expectEqualStrings("", app.composer.edit_state.input.items);
    try testing.expectEqual(@as(usize, 1), app.steeringCountForTesting());
    app.thinking = false;
    try commitOnce(app);
    const t = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t, "siguiente pregunta") != null);
}

test "ctrl+c durante el turno arma y el segundo cancela (fx)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();
    app.thinking = true;
    app.handleTurnInput("\x03");
    try testing.expect(app.cancel_requested);
    const t1 = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, t1, "press ctrl+c again") != null);
    app.handleTurnInput("\x03");
    try testing.expect(app.cancel_requested == true);
}

test "la observación al modelo se recorta tras 16 KB" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{
            try toolcallReply(alloc, "printf 'x%.0s' {1..40000}; echo; echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT"),
        },
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
    defer app.deinit();
    try typeText(app, "go");
    try app.ingestByte('\r');
    var max_len: usize = 0;
    for (app.messages.items) |msg| {
        if (msg != .object) continue;
        if (msg.object.get("content")) |c| {
            if (c == .string and c.string.len > max_len) max_len = c.string.len;
        }
    }
    try testing.expect(max_len > 1000); // hubo salida grande
    try testing.expect(max_len <= 17_000); // pero al modelo no le llegó entera
}

test "/help muestra tabla de atajos de teclado (Keyboard Shortcuts)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{});
    defer app.deinit();
    try typeText(app, "/help");
    try app.ingestByte('\r');
    const text = try app.transcriptTextForTesting(alloc);
    try testing.expect(std.mem.indexOf(u8, text, "Keyboard Shortcuts") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Ctrl+O") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Alt+Enter") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Esc") != null);
}

test "terminal <= 4 filas muestra aviso y recupera al agrandar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{ .rows = 10, .cols = 40 });
    defer app.deinit();
    try commitOnce(app);

    try app.applyTerminalSize(3, 40);
    try commitOnce(app);
    try testing.expect(std.mem.indexOf(u8, app.lastDeltaBytesForTesting(), "Terminal too small") != null);

    try app.applyTerminalSize(10, 40);
    try commitOnce(app);
    try testing.expect(std.mem.indexOf(u8, app.lastDeltaBytesForTesting(), "Terminal too small") == null);
    try testing.expect(std.mem.indexOf(u8, app.lastDeltaBytesForTesting(), "\x1b[H\x1b[J") != null);
    try testing.expect(std.mem.indexOf(u8, app.lastDeltaBytesForTesting(), "\x1b[6;1H") != null);
}

test "el composer no recorta a 4 renglones cuando el transcript llega a content_bottom" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var app = try app_mod.ThriftyApp.init(alloc, .{
        .rows = 24,
        .cols = 80,
        .cwd = "/tmp/proyecto-prueba",
    });
    defer app.deinit();

    // Avanza el transcript más allá de content_bottom (24 - 4 = 20) para que
    // shell.cursor_row quede clavado en content_bottom como tras un turno real.
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        try app.shell.writeTranscript(alloc, &app.metrics, "respuesta\n", true);
    }
    try commitOnce(app);

    // 8 renglones sin picker ni cola: antes footer_extra_rows quedaba null y
    // pushFooterBandRow tiraba de la línea 5 en adelante + la statusline.
    for (1..9) |n| {
        const line = try std.fmt.allocPrint(alloc, "p{d}", .{n});
        try typeText(app, line);
        if (n < 8) try typeText(app, "\x1b\r");
    }

    const planner = app.footerPlannerInput();
    try testing.expectEqual(@as(?u16, 7), planner.footer_extra_rows);
    try testing.expectEqual(@as(u16, 8), planner.total_lines);

    var footer = try app.renderFooter();
    defer footer.deinit(alloc);
    // 1 top_divider + 8 filas de input + 1 bottom_divider + 1 statusline = 11.
    try testing.expectEqual(@as(usize, 11), footer.rows.items.len);
    for (1..9) |n| {
        const expected = try std.fmt.allocPrint(alloc, "p{d}", .{n});
        var found = false;
        for (footer.rows.items) |r| {
            if (std.mem.indexOf(u8, r.text.items, expected) != null) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }

    try commitOnce(app);
    const frame = app.frameBytes();
    for (1..9) |n| {
        const expected = try std.fmt.allocPrint(alloc, "p{d}", .{n});
        try testing.expect(std.mem.indexOf(u8, frame, expected) != null);
    }
    try testing.expect(std.mem.indexOf(u8, frame, "proyecto-prueba") != null);
    try testing.expect(std.mem.indexOf(u8, frame, "\x1b[22;5H") != null);
}
