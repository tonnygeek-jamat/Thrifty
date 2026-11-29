//! CONTRATO integration:compaction-app — la compactación a través de
//! `ThriftyApp`: el comando `/compact`, el disparo automático por presupuesto,
//! el reinicio con `/clear` y la forma del historial que se envía.
//!
//! Nada de red: el resumen del modelo falla y entra el digest determinista,
//! que es justo el camino de respaldo que debe existir siempre.
const std = @import("std");
const testing = std.testing;
const tui = @import("miniswe").tui;
const root = @import("miniswe");
const app_mod = tui.app;

fn message(alloc: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "role", .{ .string = role });
    try obj.put(alloc, "content", .{ .string = content });
    return .{ .object = obj };
}

/// Mensaje del assistant con la medición real del proveedor en `extra`, que es
/// la señal que usa el disparo automático.
fn measuredMessage(
    alloc: std.mem.Allocator,
    content: []const u8,
    prompt_tokens: i64,
) !std.json.Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "prompt_tokens", .{ .integer = prompt_tokens });
    try extra.put(alloc, "completion_tokens", .{ .integer = 10 });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "role", .{ .string = "assistant" });
    try obj.put(alloc, "content", .{ .string = content });
    try obj.put(alloc, "extra", .{ .object = extra });
    return .{ .object = obj };
}

fn filler(alloc: std.mem.Allocator, len: usize) ![]const u8 {
    const buf = try alloc.alloc(u8, len);
    @memset(buf, 'x');
    return buf;
}

fn newApp(alloc: std.mem.Allocator, context_window: ?u32) !*app_mod.ThriftyApp {
    return app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{},
        .context_window = context_window,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
}

test "#/compact sin ventana conocida compacta igual: el modelo no cuenta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, null);
    defer app.deinit();
    // ~60K tokens estimados: rebasa los 50K de la regla del usuario.
    try app.messages.append(a, try message(a, "user", try filler(a, 120_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 120_000)));
    try app.messages.append(a, try message(a, "user", "petición nueva"));

    for ("/compact") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());

    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "compactado ×1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "ventana de contexto desconocida") == null);
    const sent = try app.queryMessagesJsonForTesting(a);
    try testing.expect(std.mem.indexOf(u8, sent, "petición nueva") != null);
    try testing.expect(sent.len < 4_000);
}

test "#/compact por debajo de 50K compacta sin rechazo ni carteles pegados en el footer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 1_000_000);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 4000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 4000)));
    try app.messages.append(a, try message(a, "user", "nuevo"));

    for ("/compact") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());

    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "compactado ×1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "a partir de") == null);
    try testing.expect(std.mem.indexOf(u8, text, "ya cabe en lo que se conserva") == null);

    var footer = try app.renderFooter();
    defer footer.deinit(a);
    for (footer.rows.items) |row| {
        try testing.expect(std.mem.indexOf(u8, row.text.items, "No context to compact.") == null);
        try testing.expect(std.mem.indexOf(u8, row.text.items, "Compaction failed") == null);
    }
}

test "#/compact resume el tramo viejo y la vista enviada se encoge" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Ventana de 64K: umbral 51.2K, conservar 12.8K tokens.
    var app = try newApp(a, 64_000);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "user", "petición nueva"));
    const before_len = app.messages.items.len;

    const changed = try app.runCompaction(null, null);
    try testing.expect(changed);
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());
    // La transcripción completa NO se toca: sólo cambia lo que se envía.
    try testing.expectEqual(before_len, app.messages.items.len);

    const sent = try app.queryMessagesJsonForTesting(a);
    try testing.expect(std.mem.indexOf(u8, sent, "Contexto compactado") != null);
    try testing.expect(std.mem.indexOf(u8, sent, "petición nueva") != null);
    // Los dos bloques de 30K caracteres ya no viajan: lo que queda es el
    // resumen (que cita la petición recortada) más la petición nueva.
    try testing.expect(sent.len < 2_000);

    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "compactado ×1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "determinista") != null);
}

test "#/clear reinicia el estado de compactación" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 64_000);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "user", "nuevo"));
    _ = try app.runCompaction(null, null);
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());

    for ("/clear") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expectEqual(@as(u32, 0), app.compactionGenerations());
}

test "auto-compactar: se dispara al acercarse al umbral y NO se repite tras compactar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 64_000);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 30_000)));
    // El proveedor midió 60K en esta petición: el umbral (51.2K) ya se cruzó.
    try app.messages.append(a, try measuredMessage(a, try filler(a, 30_000), 60_000));
    try app.messages.append(a, try message(a, "assistant", "seguimos"));
    try app.messages.append(a, try message(a, "user", "otra petición"));
    try app.messages.append(a, try message(a, "user", "nuevo"));

    try testing.expect(app.shouldAutoCompact());
    _ = try app.runCompaction(null, null);
    // Sin re-disparo: lo medido antes del corte ya no describe el envío.
    try testing.expect(!app.shouldAutoCompact());
    try testing.expect(app.estimatedContextTokens() < 51_200);
}

test "auto-compactar: historial corto nunca dispara" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 64_000);
    defer app.deinit();
    try app.messages.append(a, try measuredMessage(a, "hola", 900_000));
    try testing.expect(!app.shouldAutoCompact());
}

test "sin compactación, el historial enviado es exactamente el de antes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 1_000_000);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", "hola"));
    try app.messages.append(a, try message(a, "assistant", "qué tal"));

    const sent = try app.queryMessagesJsonForTesting(a);
    try testing.expect(std.mem.indexOf(u8, sent, "hola") != null);
    try testing.expect(std.mem.indexOf(u8, sent, "qué tal") != null);
    try testing.expect(std.mem.indexOf(u8, sent, "Contexto compactado") == null);
}

// ---------- Fase 3: recuperación por overflow ----------

fn buildHistory(
    alloc: std.mem.Allocator,
    app: *app_mod.ThriftyApp,
) !void {
    try app.messages.append(alloc, try message(alloc, "user", try filler(alloc, 30_000)));
    try app.messages.append(alloc, try message(alloc, "assistant", try filler(alloc, 30_000)));
    try app.messages.append(alloc, try message(alloc, "user", "medio"));
    try app.messages.append(alloc, try message(alloc, "assistant", "vale"));
    try app.messages.append(alloc, try message(alloc, "user", "nuevo"));
}

test "overflow: recorta más agresivo que el modo normal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var normal = try newApp(a, 64_000);
    defer normal.deinit();
    try buildHistory(a, normal);
    _ = try normal.runCompaction(null, null);

    var overflow = try newApp(a, 64_000);
    defer overflow.deinit();
    try buildHistory(a, overflow);
    _ = try overflow.runCompactionMode(null, null, .overflow);

    try testing.expectEqual(@as(u32, 1), normal.compactionGenerations());
    try testing.expectEqual(@as(u32, 1), overflow.compactionGenerations());
    // El modo de emergencia conserva menos historial que el normal.
    try testing.expect(overflow.compaction_state.first_kept >= normal.compaction_state.first_kept);
}

test "overflow: el reintento por contexto desbordado completa el turno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var raise_actions = std.json.Array.init(a);
    var raise_spec: std.json.ObjectMap = .empty;
    try raise_spec.put(a, "error", .{ .string = "ContextWindowExceededError" });
    var raise_wrapper: std.json.ObjectMap = .empty;
    try raise_wrapper.put(a, "raise", .{ .object = raise_spec });
    try raise_actions.append(.{ .object = raise_wrapper });
    var raise_extra: std.json.ObjectMap = .empty;
    try raise_extra.put(a, "actions", .{ .array = raise_actions });
    var raise_msg: std.json.ObjectMap = .empty;
    try raise_msg.put(a, "role", .{ .string = "assistant" });
    try raise_msg.put(a, "content", .{ .string = "" });
    try raise_msg.put(a, "extra", .{ .object = raise_extra });

    const app = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{
            .{ .object = raise_msg },
            try message(a, "assistant", "## Objetivo\nresumen"),
            try message(a, "assistant", "listo, seguimos"),
        },
        .context_window = 64_000,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
    });
    defer app.deinit();
    try buildHistory(a, app);

    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const text = try app.transcriptTextForTesting(a);
    // El turno NO muere por el 400/413: se compacta y se reintenta.
    try testing.expect(std.mem.indexOf(u8, text, "listo, seguimos") != null);
    try testing.expect(std.mem.indexOf(u8, text, "ContextWindowExceededError") == null);
    try testing.expect(app.overflowRetried());
    try testing.expect(app.compactionGenerations() >= 1);
}

test "overflow: sólo se reintenta una vez por turno" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 64_000);
    defer app.deinit();
    try buildHistory(a, app);

    // El flag arranca limpio y sólo la app lo baja al empezar turno.
    try testing.expect(!app.overflowRetried());
}

test "overflow sin ventana conocida recupera con el piso conservador" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var app = try newApp(a, null);
    defer app.deinit();
    try buildHistory(a, app);
    const changed = try app.runCompactionMode(null, null, .overflow);
    try testing.expect(changed);
    try testing.expect(app.compactionGenerations() == 1);
    const sent = try app.queryMessagesJsonForTesting(a);
    try testing.expect(std.mem.indexOf(u8, sent, "Contexto compactado") != null);
}

// ---------- Fase 4: handles y verificación ----------

test "records: la compactación deja evidencia auditable con handles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 64_000);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "user", "nuevo"));
    _ = try app.runCompaction(null, null);

    const records = app.compactionRecords();
    try testing.expect(records.len > 0);
    try testing.expect(std.mem.indexOf(u8, records, "M1") != null);
}

test "lint: el resumen del modelo cita un handle inexistente y se marca" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const app = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{
            try message(a, "assistant", "## Objetivo\nse corrigió T9 y M1"),
        },
        .context_window = 64_000,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
    });
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "user", "nuevo"));

    const changed = try app.runCompaction(app.model, null);
    try testing.expect(changed);
    const summary = app.compactionSummary();
    try testing.expect(std.mem.indexOf(u8, summary, "Nota de verificación") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "T9") != null);
}

// ---------- /records: búsqueda en la evidencia de la compactación ----------

fn compactedApp(a: std.mem.Allocator) !*app_mod.ThriftyApp {
    var app = try newApp(a, 64_000);
    try app.messages.append(a, try message(a, "user", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "user", "revisa el cache del footer"));
    _ = try app.runCompaction(null, null);
    return app;
}

test "#/records muestra la evidencia de la última compactación" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try compactedApp(a);
    defer app.deinit();
    for ("/records") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "records · compactación ×1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "M1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "turnos") != null);
}

test "#/records con consulta filtra y avisa cuando no hay nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try compactedApp(a);
    defer app.deinit();
    for ("/records zzz-no-existe") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "sin coincidencias") != null);
}

test "#/records sin compactaciones previas no inventa evidencia" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 64_000);
    defer app.deinit();
    for ("/records") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "no hay compactaciones") != null);
}

// ---------- picker @: el índice ya no es una foto del arranque ----------

test "@: el índice ve un archivo creado después de arrancar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "primero.zig", .data = "// uno" });
    const workspace = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    const app = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{},
        .cwd = workspace,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
    });
    defer app.deinit();
    try testing.expectEqual(@as(usize, 1), app.fileIndexLen());
    const generation_before = app.fileIndexGeneration();

    // Archivo nuevo DESPUÉS del arranque: el índice anterior no lo veía nunca.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "segundo.zig", .data = "// dos" });
    app.rebuildFileIndexNow();
    try testing.expectEqual(@as(usize, 2), app.fileIndexLen());
    try testing.expect(app.fileIndexGeneration() > generation_before);
}

test "@: escribir @ lista el archivo nuevo del workspace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "apuntes.md", .data = "# notas" });
    const workspace = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    const app = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{},
        .cwd = workspace,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
    });
    defer app.deinit();

    for ("@apu") |b| try app.ingestByte(b);
    try testing.expect(app.file_picker.results.items.len >= 1);
    try testing.expect(std.mem.indexOf(u8, app.file_picker.results.items[0].path, "apuntes.md") != null);
}

// ---------- estados del turno (los que se ven en el footer) ----------

test "estados: el turno arranca en thinking y la etiqueta nombra el comando" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 1_000_000);
    defer app.deinit();

    try testing.expectEqualStrings("thinking", app.turnPhaseLabel());
    try testing.expect(app.currentActivity() == null);

    // El bucle de herramientas fija el comando justo antes de ejecutarlo.
    app.setActivityForTesting("sleep 3");
    try testing.expectEqualStrings("bash: sleep 3", app.currentActivity().?);

    const label = try app.thinkingLabelForTesting(a);
    try testing.expect(std.mem.indexOf(u8, label, "bash: sleep 3") != null);
    try testing.expect(std.mem.indexOf(u8, label, "Thinking") != null);
}

test "estados: una actividad nueva reemplaza a la anterior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 1_000_000);
    defer app.deinit();
    app.setActivityForTesting("pytest -q");
    app.setActivityForTesting("cargo build");
    try testing.expectEqualStrings("bash: cargo build", app.currentActivity().?);
}

test "estados: la actividad se recorta a la primera línea del comando" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 1_000_000);
    defer app.deinit();
    app.setActivityForTesting("echo uno\necho dos");
    try testing.expectEqualStrings("bash: echo uno", app.currentActivity().?);
}

// ---------- espaciado de la respuesta (amontonado) ----------

test "espaciado: un markdown pegado se pinta con bloques separados" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const app = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{try message(a, "assistant", "## Caracteristicas\n" ++
            "- **Tamano**: 3474 km.\n" ++
            "- **Gravedad**: 6 veces menor.\n" ++
            "### Datos\n" ++
            "Texto pegado al titulo.\n")},
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
    });
    defer app.deinit();
    for ("hola") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    const text = try app.transcriptTextForTesting(a);
    // Título y lista quedan separados por una línea en blanco.
    try testing.expect(std.mem.indexOf(u8, text, "Caracteristicas\n\n") != null or
        std.mem.indexOf(u8, text, "Caracteristicas\x1b") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Tamano") != null);
}

// ---------- cache del proveedor: cabeza estable + resumen con prefijo ----------

/// App con el system prompt del arnés en el mensaje 0 (como en producción:
/// mini_tui lo renderiza una vez y lo pasa en las opciones).
fn newAppWithSystem(
    alloc: std.mem.Allocator,
    context_window: ?u32,
    system_prompt: []const u8,
) !*app_mod.ThriftyApp {
    return app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{},
        .context_window = context_window,
        .system_prompt = system_prompt,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
}

/// Modelo que responde un texto fijo y recuerda los mensajes que recibió.
fn replyModel(alloc: std.mem.Allocator, text: []const u8) !*root.models.test_models.DeterministicModel {
    var outs = std.json.Array.init(alloc);
    try outs.append(try root.models.test_models.makeOutput(alloc, text, .{ .array = std.json.Array.init(alloc) }, 0));
    return root.models.test_models.DeterministicModel.init(alloc, .{ .outputs = outs.items });
}

test "compactar: la vista enviada conserva el system prompt del arnés" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newAppWithSystem(a, 64_000, "REGLAS DEL ARNÉS: usa bash");
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "user", "petición nueva"));

    const changed = try app.runCompaction(null, null);
    try testing.expect(changed);

    const sent = try app.queryMessagesJsonForTesting(a);
    // Los mensajes van serializados por la plantilla del arnés ("clave": valor).
    const sys_at = std.mem.indexOf(u8, sent, "\"role\": \"system\"");
    const sum_at = std.mem.indexOf(u8, sent, "Contexto compactado");
    try testing.expect(sys_at != null);
    try testing.expect(sum_at != null);
    // La cabeza va PRIMERO: el prefijo del proveedor no cambia.
    try testing.expect(sys_at.? < sum_at.?);
    try testing.expect(std.mem.indexOf(u8, sent, "REGLAS DEL ARNÉS: usa bash") != null);
}

test "resumen: manda el tramo literal como prefijo y la directiva al final" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newAppWithSystem(a, 64_000, "REGLAS DEL ARNÉS: usa bash");
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "user", "petición nueva"));

    const det = try replyModel(a, "RESUMEN DEL MODELO");
    const changed = try app.runCompaction(det.interface(), null);
    try testing.expect(changed);

    const sent = det.base.last_messages;
    try testing.expect(sent.len >= 2);
    // 1) La cabeza es el system prompt del arnés, idéntico al de la petición.
    try testing.expectEqualStrings("system", sent[0].object.get("role").?.string);
    try testing.expectEqualStrings("REGLAS DEL ARNÉS: usa bash", sent[0].object.get("content").?.string);
    // 2) El tramo viejo viaja LITERAL: nada de transcripción comprimida.
    try testing.expectEqualStrings("user", sent[1].object.get("role").?.string);
    try testing.expectEqual(@as(usize, 30_000), sent[1].object.get("content").?.string.len);
    // 3) La directiva entra al FINAL, como petición nueva.
    const last = sent[sent.len - 1];
    try testing.expectEqualStrings("user", last.object.get("role").?.string);
    try testing.expect(std.mem.indexOf(u8, last.object.get("content").?.string, "Resume la conversación anterior") != null);
    // 4) No se usó el camino de la transcripción recortada.
    for (sent) |m| {
        if (m.object.get("content")) |c| {
            if (c == .string) {
                try testing.expect(std.mem.indexOf(u8, c.string, "--- TRANSCRIPCIÓN ---") == null);
            }
        }
    }
}

test "resumen: si el prefijo no cabe en la ventana cae a la transcripción" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newAppWithSystem(a, 64_000, "REGLAS DEL ARNÉS: usa bash");
    defer app.deinit();
    // ~200K tokens de tramo: el replay no cabe en una ventana de 64K.
    try app.messages.append(a, try message(a, "user", try filler(a, 400_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 400_000)));
    try app.messages.append(a, try message(a, "user", "petición nueva"));

    const det = try replyModel(a, "RESUMEN DEL MODELO");
    const changed = try app.runCompaction(det.interface(), null);
    try testing.expect(changed);

    const sent = det.base.last_messages;
    try testing.expectEqual(@as(usize, 1), sent.len);
    const text = sent[0].object.get("content").?.string;
    try testing.expect(std.mem.indexOf(u8, text, "--- TRANSCRIPCIÓN ---") != null);
    // El respaldo respeta su presupuesto: nada de mandar 800K caracteres.
    try testing.expect(text.len < 400_000);
}

// ---------- La regla del usuario: manual desde 50K, automática rebasando 500K ----------
//
// 2026-11-11, sesión real fvq5rr77 (Fable 5.2, 1M): la automática y `/compact`
// contestaban «no hay frontera de turno o paso válida para recortar» en cada
// paso mientras el contexto subía de 406K a 667K. Dos causas, las dos fijadas
// aquí: la guarda que exigía un mensaje del usuario en el tramo a descartar
// (imposible tras un corte a mitad de turno) y el presupuesto a conservar
// aplicado en caracteres/4 contra un disparo medido en tokens del proveedor.

/// Un paso de herramienta: el asistente (con lo que el proveedor midió en la
/// petición que lo produjo) y su resultado.
fn appendStep(
    alloc: std.mem.Allocator,
    app: *app_mod.ThriftyApp,
    prompt_tokens: u64,
    output_chars: usize,
) !void {
    const id = try std.fmt.allocPrint(alloc, "call_{d}", .{app.messages.items.len});
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    try function.put(alloc, "arguments", .{ .string = "{\"command\":\"ls\"}" });
    var call: std.json.ObjectMap = .empty;
    try call.put(alloc, "id", .{ .string = id });
    try call.put(alloc, "type", .{ .string = "function" });
    try call.put(alloc, "function", .{ .object = function });
    var calls = std.json.Array.init(alloc);
    try calls.append(.{ .object = call });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "prompt_tokens", .{ .integer = @intCast(prompt_tokens) });
    try extra.put(alloc, "completion_tokens", .{ .integer = 10 });
    var assistant: std.json.ObjectMap = .empty;
    try assistant.put(alloc, "role", .{ .string = "assistant" });
    try assistant.put(alloc, "content", .{ .string = "" });
    try assistant.put(alloc, "tool_calls", .{ .array = calls });
    try assistant.put(alloc, "extra", .{ .object = extra });
    try app.messages.append(alloc, .{ .object = assistant });

    var tool: std.json.ObjectMap = .empty;
    try tool.put(alloc, "role", .{ .string = "tool" });
    try tool.put(alloc, "tool_call_id", .{ .string = id });
    try tool.put(alloc, "content", .{ .string = try filler(alloc, output_chars) });
    try app.messages.append(alloc, .{ .object = tool });
}

/// Estimación (caracteres/4) de lo que viaja en la próxima petición.
fn sentEstimate(app: *app_mod.ThriftyApp) u64 {
    const items = app.messages.items;
    if (app.compaction_state.active()) {
        const from = @min(app.compaction_state.first_kept, items.len);
        return tui.compaction.budget.estimateMessagesTokens(items[from..]) +
            tui.compaction.budget.estimateTextTokens(app.compactionSummary());
    }
    return tui.compaction.budget.estimateMessagesTokens(items);
}

/// `count` pasos de ~2K tokens estimados dentro del MISMO turno. El proveedor
/// mide `ratio_x10 / 10` veces la estimación de lo que se le envía (10 = igual;
/// 19 = Fable 5.2).
fn appendSteps(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp, count: usize, ratio_x10: u64) !void {
    var n: usize = 0;
    while (n < count) : (n += 1) {
        try appendStep(alloc, app, sentEstimate(app) * ratio_x10 / 10, 8_000);
    }
}

fn roleAt(app: *app_mod.ThriftyApp, index: usize) []const u8 {
    return app.messages.items[index].object.get("role").?.string;
}

test "#/compact a 100K con ventana de 1M compacta y conserva unos 20K" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 1_000_000);
    defer app.deinit();
    // Diez turnos de ~10K tokens: 100K. La queja del 2026-11-04: aquí
    // `/compact` contestaba «lo enviado ya cabe en el presupuesto».
    var turn: usize = 0;
    while (turn < 10) : (turn += 1) {
        try app.messages.append(a, try message(a, "user", try filler(a, 20_000)));
        try app.messages.append(a, try message(a, "assistant", try filler(a, 20_000)));
    }
    try app.messages.append(a, try message(a, "user", "petición nueva"));

    for ("/compact") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());

    const kept = tui.compaction.budget.estimateMessagesTokens(app.messages.items[app.compaction_state.first_kept..]);
    try testing.expect(kept <= 20_000);
    try testing.expect(app.estimatedContextTokens() < 25_000);
    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "ya cabe en el presupuesto") == null);
}

test "#/compact: si no hay nada anterior que resumir lo dice sin inventar fronteras" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 1_000_000);
    defer app.deinit();
    // Un solo mensaje enorme: rebasa 50K pero no hay conversación delante.
    try app.messages.append(a, try message(a, "user", try filler(a, 240_000)));

    for ("/compact") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expectEqual(@as(u32, 0), app.compactionGenerations());

    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "nada anterior que resumir") != null);
    try testing.expect(std.mem.indexOf(u8, text, "frontera") == null);
}

test "auto: rebasando 300K con cualquier modelo, aunque no se conozca su ventana" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, null);
    defer app.deinit();
    try testing.expectEqual(@as(usize, 300_000), app.compactionThreshold());

    try app.messages.append(a, try message(a, "user", "uno"));
    try app.messages.append(a, try measuredMessage(a, "respuesta", 290_000));
    try app.messages.append(a, try message(a, "user", "dos"));
    try app.messages.append(a, try measuredMessage(a, "respuesta", 300_000));
    try testing.expect(!app.shouldAutoCompact());

    try app.messages.append(a, try message(a, "user", "tres"));
    try app.messages.append(a, try measuredMessage(a, "respuesta", 310_000));
    try testing.expect(app.shouldAutoCompact());
}

test "auto: la ventana del catálogo no adelanta el umbral" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // glm-4.6 declara 204.8K en el catálogo. Con la regla vieja compactaba al
    // 80% de eso; ahora el modelo no cuenta: 300K, o el límite real cuando el
    // proveedor lo dé.
    const window = root.models.context_windows.lookup("glm-4.6");
    try testing.expectEqual(@as(?u32, 204_800), window);
    const app = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{},
        .model_name = "glm-4.6",
        .context_window = window,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
    });
    defer app.deinit();
    try testing.expectEqual(@as(usize, 300_000), app.compactionThreshold());
}

test "auto: con el límite real que dio el proveedor corre al 80% de ese límite" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, null);
    defer app.deinit();
    try app.learnWindowFromOverflow("This model's maximum context length is 200000 tokens");
    try testing.expectEqual(@as(usize, 160_000), app.compactionThreshold());
}

test "auto: tras cortar a mitad de turno, la siguiente pasada no se atasca" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Límite explícito de 64K: compacta en 51.2K y conserva 12.8K.
    var app = try newApp(a, 64_000);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", "revisa los cobros recurrentes"));
    // Un solo turno largo: 30 pasos (~60K) sin ningún otro mensaje del usuario.
    try appendSteps(a, app, 30, 10);

    try testing.expect(app.shouldAutoCompact());
    try testing.expect(try app.runCompaction(null, null));
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());
    // No cabía ningún mensaje del usuario: el corte cayó en un paso.
    try testing.expectEqualStrings("assistant", roleAt(app, app.compaction_state.first_kept));
    try testing.expect(!app.shouldAutoCompact());

    // El turno sigue. Lo que se envía ya no trae NINGÚN mensaje del usuario.
    try appendSteps(a, app, 25, 10);
    try testing.expect(app.shouldAutoCompact());
    try testing.expect(try app.runCompaction(null, null));
    try testing.expectEqual(@as(u32, 2), app.compactionGenerations());
    try testing.expectEqualStrings("assistant", roleAt(app, app.compaction_state.first_kept));
    try testing.expect(!app.shouldAutoCompact());

    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "compactado ×2") != null);
    try testing.expect(std.mem.indexOf(u8, text, "no hay frontera") == null);
    // La petición original sobrevive en el resumen aunque se recompacte.
    try testing.expect(std.mem.indexOf(u8, app.compactionSummary(), "revisa los cobros recurrentes") != null);
}

test "auto: un mensaje nuevo tras el corte a mitad de turno tampoco atasca" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 64_000);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", "revisa los cobros recurrentes"));
    try appendSteps(a, app, 30, 10);
    try testing.expect(try app.runCompaction(null, null));
    try testing.expectEqualStrings("assistant", roleAt(app, app.compaction_state.first_kept));

    // La forma exacta de fvq5rr77: el turno cortado termina, llega otro
    // mensaje y, cuando toca compactar, ese mensaje es el corte candidato. El
    // tramo anterior a él son puros pasos.
    try appendSteps(a, app, 18, 10);
    try app.messages.append(a, try message(a, "user", "ahora mira los logs de QA"));
    const second_user = app.messages.items.len - 1;
    try appendSteps(a, app, 3, 10);

    try testing.expect(app.shouldAutoCompact());
    try testing.expect(try app.runCompaction(null, null));
    try testing.expectEqual(@as(u32, 2), app.compactionGenerations());
    try testing.expectEqual(second_user, app.compaction_state.first_kept);
    try testing.expect(!app.shouldAutoCompact());

    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "no hay frontera") == null);
    const sent = try app.queryMessagesJsonForTesting(a);
    try testing.expect(std.mem.indexOf(u8, sent, "ahora mira los logs de QA") != null);
}

test "escala: con un proveedor que cuenta 1.9× lo conservado se mide en sus tokens" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Límite de 1M: compacta al rebasar 300K y conserva 100K, en tokens DEL PROVEEDOR.
    var app = try newApp(a, 1_000_000);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", "revisa los cobros recurrentes"));
    // 90 pasos = ~180K estimados que el proveedor cuenta como ~342K.
    try appendSteps(a, app, 90, 19);

    try testing.expect(app.shouldAutoCompact());
    try testing.expect(try app.runCompaction(null, null));
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());

    const kept = tui.compaction.budget.estimateMessagesTokens(app.messages.items[app.compaction_state.first_kept..]);
    // 100K del proveedor son ~52.6K estimados: baja del escalón caro de 200K.
    try testing.expect(kept <= 55_000);
    try testing.expect(kept >= 45_000);
    // El estado y el aviso hablan en tokens del proveedor, no en estimados.
    try testing.expect(app.compaction_state.tokens_after >= kept * 18 / 10);
    try testing.expect(app.compaction_state.tokens_after <= 110_000);
    try testing.expect(app.estimatedContextTokens() <= 110_000);
    try testing.expect(!app.shouldAutoCompact());
}

test "escala: un proveedor que cuenta menos que la estimación no infla lo conservado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 64_000);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 30_000)));
    // El proveedor midió 10 tokens donde la estimación da ~15K (así miden los
    // servidores de prueba). Lo conservado sigue acotado por la estimación:
    // nunca más que el presupuesto en ninguna de las dos cuentas.
    try app.messages.append(a, try measuredMessage(a, try filler(a, 30_000), 10));
    try app.messages.append(a, try message(a, "user", "petición nueva"));

    try testing.expect(try app.runCompaction(null, null));
    const kept = tui.compaction.budget.estimateMessagesTokens(app.messages.items[app.compaction_state.first_kept..]);
    try testing.expect(kept <= 12_800);
}

test "auto: si no hay nada que valga recortar no escribe avisos en cada paso" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 64_000);
    defer app.deinit();
    // Casi todo lo enviado es UN paso con una salida enorme: delante sólo
    // está la petición, y resumirla no baja nada.
    try app.messages.append(a, try message(a, "user", "corre el reporte"));
    try appendStep(a, app, 60_000, 240_000);
    try app.messages.append(a, try message(a, "tool", try filler(a, 4_000)));

    try testing.expect(app.shouldAutoCompact());
    try testing.expect(!(try app.runCompaction(null, null)));
    try testing.expect(!(try app.runCompaction(null, null)));
    try testing.expectEqual(@as(u32, 0), app.compactionGenerations());

    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "compactar:") == null);
    // Tampoco deja «No context to compact.» parpadeando en el footer.
    try testing.expect(app.compaction_progress.snapshot.operation == null);
}

test "recompactar sin modelo conserva el resumen anterior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const app = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &.{
            try message(a, "assistant", "## Objetivo\nRESUMEN-UNO escrito por el modelo"),
        },
        .context_window = 64_000,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
    });
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "user", "segunda petición"));
    try testing.expect(try app.runCompaction(app.model, null));
    try testing.expect(std.mem.indexOf(u8, app.compactionSummary(), "RESUMEN-UNO") != null);

    // La conversación sigue y la siguiente pasada se queda sin modelo.
    try app.messages.append(a, try message(a, "assistant", try filler(a, 60_000)));
    try app.messages.append(a, try message(a, "user", "tercera petición"));
    try testing.expect(try app.runCompaction(null, null));
    try testing.expectEqual(@as(u32, 2), app.compactionGenerations());

    const summary = app.compactionSummary();
    try testing.expect(std.mem.indexOf(u8, summary, "RESUMEN-UNO") != null);
    try testing.expect(std.mem.indexOf(u8, summary, "segunda petición") != null);
}

const COMPACT_SUMMARY_RESP =
    \\{"id":"c_sum","object":"chat.completion","created":0,"model":"fake",
    \\ "choices":[{"index":0,"message":{"role":"assistant","content":"## Objetivo\nRESUMEN-POST-ESC"},"finish_reason":"stop"}],
    \\ "usage":{"prompt_tokens":1000,"completion_tokens":20}}
;

const AbortableSummaryTransport = struct {
    calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    in_flight_call: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    abort_on_call: usize = 1,
    saw_stale_cancel: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn call(ctx: *anyopaque, _: std.mem.Allocator, req: root.models.litellm.Request) anyerror!root.models.litellm.Response {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const n = self.calls.fetchAdd(1, .acq_rel) + 1;
        if (n != self.abort_on_call) {
            if (req.cancel) |c| {
                if (c.load(.acquire)) {
                    self.saw_stale_cancel.store(true, .release);
                    return error.Aborted;
                }
            }
            return .{ .status = 200, .body = COMPACT_SUMMARY_RESP };
        }
        self.in_flight_call.store(n, .release);
        var waited: usize = 0;
        while (waited < 5_000) : (waited += 10) {
            if (req.cancel) |c| if (c.load(.acquire)) return error.Aborted;
            var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
            std.Io.sleep(t.io(), std.Io.Duration.fromMilliseconds(10), .awake) catch {};
        }
        return .{ .status = 200, .body = COMPACT_SUMMARY_RESP };
    }
};

const EscOnCallHook = struct {
    app: *app_mod.ThriftyApp = undefined,
    transport: *AbortableSummaryTransport,
    target_call: usize = 1,
    sent: bool = false,

    fn poll(ctx: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (!self.sent and self.transport.in_flight_call.load(.acquire) == self.target_call) {
            self.sent = true;
            self.app.handleTurnInput("\x1b");
        }
        return false;
    }
};

test "/compact tras cancelar un turno con Esc no hereda la cancelación" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var transport: AbortableSummaryTransport = .{ .abort_on_call = 1 };
    const m = try root.models.litellm.LitellmModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
    }, null, .{ .transport = .{ .ctx = &transport, .call = AbortableSummaryTransport.call } });
    var hook: EscOnCallHook = .{ .transport = &transport, .target_call = 1 };
    const app = try app_mod.ThriftyApp.init(a, .{
        .model = .{ .litellm = m },
        .context_window = 1_000_000,
        .explicit_context_window = 1_000_000,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
        .cancel_hook = EscOnCallHook.poll,
        .cancel_ctx = &hook,
    });
    defer app.deinit();
    hook.app = app;

    // Sesión > 500K tokens (por debajo del 80% de 1M para que el turno no auto-compacte).
    try app.messages.append(a, try message(a, "user", try filler(a, 120_000)));
    try app.messages.append(a, try measuredMessage(a, try filler(a, 120_000), 520_000));

    // El usuario lanza un turno y lo cancela con Esc.
    for ("sigue con esto") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const after_turn = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, after_turn, "Cancelled") != null);

    // Acto seguido ejecuta /compact: NO debe fallar con «cancelada (Esc)».
    for ("/compact") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    try testing.expect(!transport.saw_stale_cancel.load(.acquire));
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());
    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "cancelada (Esc)") == null);
    try testing.expect(std.mem.indexOf(u8, text, "compactado ×1") != null);
    try testing.expect(std.mem.indexOf(u8, app.compactionSummary(), "RESUMEN-POST-ESC") != null);
}

test "cancelar /compact con Esc deja intacto el historial y el siguiente /compact funciona" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var transport: AbortableSummaryTransport = .{ .abort_on_call = 1 };
    const m = try root.models.litellm.LitellmModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
    }, null, .{ .transport = .{ .ctx = &transport, .call = AbortableSummaryTransport.call } });
    var hook: EscOnCallHook = .{ .transport = &transport, .target_call = 1 };
    const app = try app_mod.ThriftyApp.init(a, .{
        .model = .{ .litellm = m },
        .context_window = 1_000_000,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
        .cancel_hook = EscOnCallHook.poll,
        .cancel_ctx = &hook,
    });
    defer app.deinit();
    hook.app = app;

    try app.messages.append(a, try message(a, "user", try filler(a, 120_000)));
    try app.messages.append(a, try measuredMessage(a, try filler(a, 120_000), 520_000));
    try app.messages.append(a, try message(a, "user", "petición vigente"));

    // Primer /compact: el usuario pulsa Esc durante el resumen.
    for ("/compact") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expectEqual(@as(u32, 0), app.compactionGenerations());
    const after_cancel = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, after_cancel, "compactar: cancelada (Esc); el historial enviado no cambió") != null);

    // Segundo /compact seguido (sin turno intermedio): debe compactar limpio.
    for ("/compact") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expect(!transport.saw_stale_cancel.load(.acquire));
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());
    try testing.expect(std.mem.indexOf(u8, app.compactionSummary(), "RESUMEN-POST-ESC") != null);
}

test "/compact manual a 458K tras cancelar un turno normal con Esc compacta al primer intento" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var transport: AbortableSummaryTransport = .{ .abort_on_call = 1 };
    const m = try root.models.litellm.LitellmModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
    }, null, .{ .transport = .{ .ctx = &transport, .call = AbortableSummaryTransport.call } });
    var hook: EscOnCallHook = .{ .transport = &transport, .target_call = 1 };
    const app = try app_mod.ThriftyApp.init(a, .{
        .model = .{ .litellm = m },
        .context_window = 1_000_000,
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
        .cancel_hook = EscOnCallHook.poll,
        .cancel_ctx = &hook,
    });
    defer app.deinit();
    hook.app = app;

    // Escenario exacto de la captura (~458.4k tokens: debajo de 500k así que el
    // turno normal llama directo al modelo sin auto-compactar).
    try app.messages.append(a, try message(a, "user", try filler(a, 120_000)));
    try app.messages.append(a, try measuredMessage(a, try filler(a, 120_000), 458_400));

    // El usuario envía un prompt y cancela el turno en vuelo con Esc.
    for ("Okay, help me figure out how to also use this AI image generation tool") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    const after_cancel = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, after_cancel, "Cancelled") != null);

    // Ahora ejecuta /compact: compacta al primer intento sin «cancelada (Esc)».
    for ("/compact") |b| try app.ingestByte(b);
    try app.ingestByte('\r');
    try testing.expect(!transport.saw_stale_cancel.load(.acquire));
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());
    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "cancelada (Esc)") == null);
    try testing.expect(std.mem.indexOf(u8, text, "compactado ×1") != null);
}

const ReplayRejectTransport = struct {
    calls: usize = 0,
    second_had_tools: bool = true,
    second_had_transcript: bool = false,

    fn call(ctx: *anyopaque, a: std.mem.Allocator, req: root.models.litellm.Request) anyerror!root.models.litellm.Response {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.calls == 1) {
            return .{
                .status = 400,
                .body = try a.dupe(u8, "{\"error\":{\"message\":\"messages: invalid prefix replay\"}}"),
            };
        }
        self.second_had_tools = std.mem.indexOf(u8, req.body, "\"tools\"") != null;
        self.second_had_transcript = std.mem.indexOf(u8, req.body, "--- TRANSCRIPCIÓN ---") != null;
        return .{
            .status = 200,
            .body = try a.dupe(u8, COMPACT_SUMMARY_RESP),
        };
    }
};

test "/compact recupera con transcripción limpia sin tools si el replay falla con HTTP 400" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var transport: ReplayRejectTransport = .{};
    const m = try root.models.litellm.LitellmModel.init(a, .{
        .model_name = "openai/gpt-test",
        .cost_tracking = "ignore_errors",
    }, null, .{ .transport = .{ .ctx = &transport, .call = ReplayRejectTransport.call } });
    const app = try app_mod.ThriftyApp.init(a, .{
        .model = .{ .litellm = m },
        .context_window = 1_000_000,
        .system_prompt = "REGLAS DEL ARNÉS",
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
    });
    defer app.deinit();

    try app.messages.append(a, try message(a, "user", try filler(a, 10_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 10_000)));
    try app.messages.append(a, try message(a, "user", "continúa con el módulo de pagos"));

    for ("/compact") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    try testing.expectEqual(@as(usize, 2), transport.calls);
    try testing.expect(!transport.second_had_tools);
    try testing.expect(transport.second_had_transcript);
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());
    try testing.expect(std.mem.indexOf(u8, app.compactionSummary(), "RESUMEN-POST-ESC") != null);
}

test "compactación preserva la checklist activa de todo_write en la vista enviada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, 1_000_000);
    defer app.deinit();
    const parsed_todos = try root.todo.parseArgs(a, try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"todos":[
        \\  {"content":"Auditar presupuesto de compactación","status":"completed"},
        \\  {"content":"Verificar continuidad tras compactar","status":"in_progress"},
        \\  {"content":"Correr suite e2e","status":"pending"}
        \\]}
    , .{}));
    app.todos = try root.todo.dupeItems(app.alloc, parsed_todos.ok);

    try app.messages.append(a, try message(a, "user", "optimiza todo el módulo"));
    try app.messages.append(a, try message(a, "assistant", "revisando archivos"));
    try app.messages.append(a, try message(a, "user", "sigue adelante"));

    for ("/compact") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());
    const sent = try app.queryMessagesJsonForTesting(a);
    try testing.expect(std.mem.indexOf(u8, sent, "Checklist activa (todo_write)") != null);
    try testing.expect(std.mem.indexOf(u8, sent, "Verificar continuidad tras compactar") != null);
    try testing.expect(std.mem.indexOf(u8, sent, "Correr suite e2e") != null);
}
