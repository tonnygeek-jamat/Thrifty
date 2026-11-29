//! CONTRATO integration:compaction-cache — cómo viaja la petición de resumen
//! de una compactación según lo que el cache del proveedor puede dar.
//!
//! Con el cache vivo y el corte donde el proveedor todavía tiene el prefijo,
//! el resumen reusa el tramo literal (se paga a precio de lectura y el modelo
//! lo ve entero). Cuando las mediciones dicen que no puede pegar, va la
//! transcripción recortada: en las sesiones reales el prefijo literal en frío
//! costó 1.02M tokens escritos en cache para nadie (auditoría 2026-11-12).
//!
//! El modelo es determinista y recuerda el request que recibió: aquí se mira
//! QUÉ se le pide. Que la transcripción salga sin puntos de cache lo fija
//! `integration:cache-call-config` contra un gateway falso.
const std = @import("std");
const testing = std.testing;
const root = @import("miniswe");
const tui = root.tui;
const app_mod = tui.app;
const budget = tui.compaction.budget;

const claude = "claude-opus-5-5";
const glm = "zai/glm-5.3-flash";

fn message(alloc: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "role", .{ .string = role });
    try obj.put(alloc, "content", .{ .string = content });
    return .{ .object = obj };
}

fn filler(alloc: std.mem.Allocator, len: usize) ![]const u8 {
    const buf = try alloc.alloc(u8, len);
    @memset(buf, 'x');
    return buf;
}

/// App con un límite explícito de 64K (compacta en 51.2K, conserva 12.8K) y
/// el system prompt del arnés en el mensaje 0.
fn newApp(alloc: std.mem.Allocator, model_name: []const u8) !*app_mod.ThriftyApp {
    return app_mod.ThriftyApp.init(alloc, .{
        .reply_values = &.{},
        .model_name = model_name,
        .model_label = model_name,
        .context_window = 64_000,
        .system_prompt = "REGLAS DEL ARNÉS: usa bash",
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(alloc, .{}) },
    });
}

/// Modelo que responde un resumen fijo y recuerda los mensajes que recibió.
fn summaryModel(alloc: std.mem.Allocator) !*root.models.test_models.DeterministicModel {
    var outs = std.json.Array.init(alloc);
    try outs.append(try root.models.test_models.makeOutput(alloc, "## Objetivo\nRESUMEN DEL MODELO", .{ .array = std.json.Array.init(alloc) }, 0));
    return root.models.test_models.DeterministicModel.init(alloc, .{ .outputs = outs.items });
}

/// Estimación de lo que viaja en la próxima petición.
fn sentEstimate(app: *app_mod.ThriftyApp) u64 {
    const items = app.messages.items;
    if (app.compaction_state.active()) {
        const from = @min(app.compaction_state.first_kept, items.len);
        return budget.estimateMessagesTokens(items[from..]) + budget.estimateTextTokens(app.compactionSummary());
    }
    return budget.estimateMessagesTokens(items);
}

/// Un paso de ~2K tokens: el asistente (con lo que midió el proveedor en el
/// request que lo produjo) y su resultado. `hit`: si ese request leyó del
/// cache lo que ya se había enviado. Devuelve el índice del asistente.
fn appendStep(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp, hit: bool, timestamp: f64) !usize {
    const prompt = sentEstimate(app);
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
    try extra.put(alloc, "prompt_tokens", .{ .integer = @intCast(prompt) });
    try extra.put(alloc, "completion_tokens", .{ .integer = 10 });
    try extra.put(alloc, "cached_tokens", .{ .integer = if (hit) @as(i64, @intCast(prompt -| 40)) else 0 });
    try extra.put(alloc, "timestamp", .{ .float = timestamp });
    var assistant: std.json.ObjectMap = .empty;
    try assistant.put(alloc, "role", .{ .string = "assistant" });
    try assistant.put(alloc, "content", .{ .string = "" });
    try assistant.put(alloc, "tool_calls", .{ .array = calls });
    try assistant.put(alloc, "extra", .{ .object = extra });
    const index = app.messages.items.len;
    try app.messages.append(alloc, .{ .object = assistant });

    var tool: std.json.ObjectMap = .empty;
    try tool.put(alloc, "role", .{ .string = "tool" });
    try tool.put(alloc, "tool_call_id", .{ .string = id });
    try tool.put(alloc, "content", .{ .string = try filler(alloc, 8_000) });
    try app.messages.append(alloc, .{ .object = tool });
    return index;
}

/// Un turno largo de `count` pasos; el primero arranca el cache y los demás
/// lo leen. Devuelve el índice del asistente de cada paso.
fn appendTurn(alloc: std.mem.Allocator, app: *app_mod.ThriftyApp, count: usize, timestamp: f64) ![]usize {
    const indexes = try alloc.alloc(usize, count);
    try app.messages.append(alloc, try message(alloc, "user", "revisa los cobros recurrentes"));
    for (indexes, 0..) |*slot, n| slot.* = try appendStep(alloc, app, n > 0, timestamp);
    return indexes;
}

fn roleOf(msg: std.json.Value) []const u8 {
    return msg.object.get("role").?.string;
}

fn textOf(msg: std.json.Value) []const u8 {
    const content = msg.object.get("content") orelse return "";
    return if (content == .string) content.string else "";
}

/// El request reusa el prefijo literal: cabeza del arnés, mensajes tal cual
/// y la directiva al final.
fn expectReplay(sent: []const std.json.Value) !void {
    try testing.expect(sent.len >= 3);
    try testing.expectEqualStrings("system", roleOf(sent[0]));
    try testing.expectEqualStrings("REGLAS DEL ARNÉS: usa bash", textOf(sent[0]));
    const last = sent[sent.len - 1];
    try testing.expectEqualStrings("user", roleOf(last));
    try testing.expect(std.mem.startsWith(u8, textOf(last), "Resume la conversación anterior"));
    for (sent) |m| try testing.expect(std.mem.indexOf(u8, textOf(m), "--- TRANSCRIPCIÓN ---") == null);
}

/// El request es la transcripción recortada: un solo mensaje, de pocos tokens.
fn expectTranscript(sent: []const std.json.Value) !void {
    try testing.expectEqual(@as(usize, 1), sent.len);
    const text = textOf(sent[0]);
    try testing.expect(std.mem.startsWith(u8, text, "Resume la conversación anterior"));
    try testing.expect(std.mem.indexOf(u8, text, "--- TRANSCRIPCIÓN ---") != null);
    // El presupuesto de la transcripción (30K tokens), no el tramo entero.
    try testing.expect(budget.estimateTextTokens(text) <= 32_000);
}

test "resumen: sesión activa y corte después del arranque del cache → prefijo literal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, claude);
    defer app.deinit();
    // La última llamada fue hace 5 segundos: el cache sigue vivo.
    _ = try appendTurn(a, app, 30, root.fsutil.nowF64() - 5);
    try testing.expect(app.shouldAutoCompact());

    const model = try summaryModel(a);
    try testing.expect(try app.runCompaction(model.interface(), null));
    try expectReplay(model.base.last_messages);
    // El tramo viaja literal: un resultado de herramienta entero, no su muestra.
    try testing.expectEqual(@as(usize, 8_000), textOf(model.base.last_messages[3]).len);
    try testing.expect(std.mem.indexOf(u8, app.compactionSummary(), "RESUMEN DEL MODELO") != null);
}

test "resumen: el cache venció (pausa mayor que su vida) → transcripción, no el tramo entero" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, claude);
    defer app.deinit();
    // El usuario vuelve 20 minutos después (Anthropic: 5 min). fvq5rr77 ×3
    // mandó aquí 583 386 tokens y escribió 577 098 en cache.
    _ = try appendTurn(a, app, 30, root.fsutil.nowF64() - 1_200);

    const model = try summaryModel(a);
    try testing.expect(try app.runCompaction(model.interface(), null));
    try expectTranscript(model.base.last_messages);
    // La compactación se hace igual y con el resumen del modelo.
    try testing.expectEqual(@as(u32, 1), app.compactionGenerations());
    try testing.expect(std.mem.indexOf(u8, app.compactionSummary(), "RESUMEN DEL MODELO") != null);
    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "(modelo") != null);
}

test "resumen: el cache se reinició casi al final → no hay corte que pegue sin tirar lo conservado → transcripción" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, claude);
    defer app.deinit();
    const now = root.fsutil.nowF64();
    _ = try appendTurn(a, app, 29, now - 5);
    // La última llamada no leyó nada del cache (cambió el effort, o es la
    // primera tras medianoche): los puntos de cache empiezan en su cola.
    const cold = try appendStep(a, app, false, now - 5);

    // Lo que conservaría la pasada sin mirar el cache.
    var twin = try newApp(a, claude);
    defer twin.deinit();
    _ = try appendTurn(a, twin, 29, now - 5);
    _ = try appendStep(a, twin, false, now - 5);
    try testing.expect(try twin.runCompaction(null, null));
    const budget_cut = twin.compaction_state.first_kept;
    try testing.expect(budget_cut < cold);

    const model = try summaryModel(a);
    try testing.expect(try app.runCompaction(model.interface(), null));
    // Adelantar el corte hasta el reinicio dejaría un solo paso: se respeta
    // el corte del presupuesto y el resumen va como transcripción.
    try testing.expectEqual(budget_cut, app.compaction_state.first_kept);
    try expectTranscript(model.base.last_messages);
}

test "resumen: el cache se reinició poco después del corte → el corte se adelanta y el resumen pega" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = root.fsutil.nowF64();

    // 26 pasos (~52K): el tramo a resumir cabe holgado en la ventana aunque
    // el corte se adelante un paso.
    const steps = 26;
    // Corte del presupuesto, sin mirar el cache.
    var twin = try newApp(a, claude);
    defer twin.deinit();
    const twin_steps = try appendTurn(a, twin, steps, now - 5);
    try testing.expect(try twin.runCompaction(null, null));
    const budget_cut = twin.compaction_state.first_kept;
    const kept_by_budget = budget.estimateMessagesTokens(twin.messages.items[budget_cut..]);
    // El paso que sigue al corte del presupuesto.
    var reset_step: usize = 0;
    for (twin_steps, 0..) |index, n| {
        if (index > budget_cut) {
            reset_step = n;
            break;
        }
    }
    try testing.expect(reset_step > 0);

    // La misma sesión, pero el cache se reinició justo en ese paso.
    var app = try newApp(a, claude);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", "revisa los cobros recurrentes"));
    var reset_index: usize = 0;
    for (0..steps) |n| {
        const index = try appendStep(a, app, n > 0 and n != reset_step, now - 5);
        if (n == reset_step) reset_index = index;
    }
    try testing.expectEqual(twin_steps[reset_step], reset_index);

    const model = try summaryModel(a);
    try testing.expect(try app.runCompaction(model.interface(), null));
    // El corte quedó en el reinicio del cache: un paso más tarde que el del
    // presupuesto. Conserva menos, nunca más, y no menos de la mitad.
    try testing.expectEqual(reset_index, app.compaction_state.first_kept);
    const kept = budget.estimateMessagesTokens(app.messages.items[reset_index..]);
    try testing.expect(kept <= kept_by_budget);
    try testing.expect(kept * 2 >= kept_by_budget);
    try expectReplay(model.base.last_messages);
}

test "resumen: recompactar sin haber enviado nada con la vista nueva → transcripción" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = root.fsutil.nowF64();

    var app = try newApp(a, claude);
    defer app.deinit();
    _ = try appendTurn(a, app, 30, now - 5);
    const first = try summaryModel(a);
    try testing.expect(try app.runCompaction(first.interface(), null));
    try expectReplay(first.base.last_messages);

    // Llegan más mensajes pero ningún request salió todavía con el resumen:
    // el proveedor no conoce la vista nueva.
    try app.messages.append(a, try message(a, "assistant", try filler(a, 80_000)));
    try app.messages.append(a, try message(a, "user", "otra petición"));
    const second = try summaryModel(a);
    try testing.expect(try app.runCompaction(second.interface(), null));
    try testing.expectEqual(@as(u32, 2), app.compactionGenerations());
    try expectTranscript(second.base.last_messages);
}

test "resumen: un proveedor que cachea por prefijo pega aunque el corte caiga antes del último reinicio" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = root.fsutil.nowF64();

    var app = try newApp(a, glm);
    defer app.deinit();
    _ = try appendTurn(a, app, 29, now - 5);
    // z.ai desalojó el cache en la última llamada y lo volvió a escribir
    // entero: cualquier prefijo de ese request vuelve a estar disponible.
    _ = try appendStep(a, app, false, now - 5);

    const model = try summaryModel(a);
    try testing.expect(try app.runCompaction(model.interface(), null));
    try expectReplay(model.base.last_messages);
}

test "resumen: en z.ai el cache vence a los ~15 minutos → transcripción" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = root.fsutil.nowF64();

    var warm = try newApp(a, glm);
    defer warm.deinit();
    // 10 minutos: en Anthropic ya venció, en z.ai todavía no.
    _ = try appendTurn(a, warm, 30, now - 600);
    const warm_model = try summaryModel(a);
    try testing.expect(try warm.runCompaction(warm_model.interface(), null));
    try expectReplay(warm_model.base.last_messages);

    var cold = try newApp(a, glm);
    defer cold.deinit();
    _ = try appendTurn(a, cold, 30, now - 1_200);
    const cold_model = try summaryModel(a);
    try testing.expect(try cold.runCompaction(cold_model.interface(), null));
    try expectTranscript(cold_model.base.last_messages);
}

test "resumen: sin mediciones del proveedor va como siempre, por prefijo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var app = try newApp(a, claude);
    defer app.deinit();
    try app.messages.append(a, try message(a, "user", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "assistant", try filler(a, 30_000)));
    try app.messages.append(a, try message(a, "user", "petición nueva"));

    const model = try summaryModel(a);
    try testing.expect(try app.runCompaction(model.interface(), null));
    try expectReplay(model.base.last_messages);
}

// ---------- Volver de una pausa: NO se ofrece compactar ni se compacta solo ----------

test "pausa: con el cache vencido y contexto bajo 300K envía directo sin ofrecer compactar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const replies = [_]std.json.Value{try message(a, "assistant", "respuesta-tras-pausa")};
    var app = try app_mod.ThriftyApp.init(a, .{
        .reply_values = &replies,
        .model_name = claude,
        .model_label = claude,
        .context_window = 1_000_000,
        .system_prompt = "REGLAS DEL ARNÉS: usa bash",
        .env = .{ .local = try root.environments.local.LocalEnvironment.init(a, .{}) },
    });
    defer app.deinit();
    // ~60K de contexto; la última llamada fue hace 20 minutos (cache vencido).
    _ = try appendTurn(a, app, 30, root.fsutil.nowF64() - 1_200);
    try testing.expect(!app.shouldAutoCompact());

    for ("sigue con lo de ayer") |b| try app.ingestByte(b);
    try app.ingestByte('\r');

    try testing.expectEqual(@as(u32, 0), app.compactionGenerations());
    const text = try app.transcriptTextForTesting(a);
    try testing.expect(std.mem.indexOf(u8, text, "¿Compactar antes de enviar?") == null);
    try testing.expect(std.mem.indexOf(u8, text, "probablemente expiró") != null);
    try testing.expect(std.mem.indexOf(u8, text, "respuesta-tras-pausa") != null);
}
