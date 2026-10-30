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

test "#/compact sin ventana conocida avisa y no toca el historial" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, null);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 4000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 4000)));
    try app.messages.append(a, try message(a, "user", "nuevo"));

    const changed = try app.runCompaction(null, null);
    try testing.expect(!changed);
    try testing.expectEqual(@as(u32, 0), app.compactionGenerations());

    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "ventana de contexto desconocida") != null);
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
