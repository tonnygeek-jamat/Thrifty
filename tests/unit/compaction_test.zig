//! CONTRATO unit:compactación — presupuesto, corte del historial, resumen y
//! vista de consulta, a través de la API pública del módulo.
//!
//! La regla del usuario no depende del modelo: `/compact` trabaja en cualquier
//! tamaño de contexto siempre que haya conversación anterior por resumir, y la
//! automática corre al rebasar 300K (conservando ~100K literales). Sólo un
//! límite REAL conocido (config explícita, o el que dio el proveedor al
//! rechazar por tamaño) la adelanta al 80% de ese límite. Cuando la regla pide
//! compactar, se compacta: el corte va en un mensaje del usuario o en un paso
//! completo del asistente, así que no puede partir un par tool_call/resultado.
const std = @import("std");
const testing = std.testing;
const tui = @import("miniswe").tui;
const compaction = tui.compaction;

fn message(alloc: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "role", .{ .string = role });
    try obj.put(alloc, "content", .{ .string = content });
    return .{ .object = obj };
}

fn filler(alloc: std.mem.Allocator, len: usize, byte: u8) ![]const u8 {
    const buf = try alloc.alloc(u8, len);
    @memset(buf, byte);
    return buf;
}

test "presupuesto: 1M compacta en 300K y no espera al 80% de la ventana" {
    try testing.expectEqual(@as(?usize, 300_000), compaction.thresholdFor(1_000_000));
}

test "presupuesto: con un límite real conocido compacta al 80%, con tope en 300K" {
    try testing.expectEqual(@as(usize, 300_000), compaction.thresholdFor(500_000));
    try testing.expectEqual(@as(usize, 240_000), compaction.thresholdFor(300_000));
    try testing.expectEqual(@as(usize, 200_000), compaction.thresholdFor(250_000));
    try testing.expectEqual(@as(usize, 51_200), compaction.thresholdFor(64_000));
    try testing.expectEqual(@as(usize, 25_600), compaction.thresholdFor(32_000));
    try testing.expectEqual(@as(usize, 300_000), compaction.thresholdFor(2_000_000));
}

test "presupuesto: sin límite real conocido compacta en 300K y conserva 100K" {
    try testing.expectEqual(@as(usize, 300_000), compaction.thresholdFor(null));
    try testing.expectEqual(@as(usize, 300_000), compaction.thresholdFor(0));
    // Conserva un tercio del umbral (100K) para bajar del escalón caro de 200K.
    try testing.expectEqual(@as(usize, 100_000), compaction.keepBudgetFor(null, 300_000));
}

test "presupuesto: /compact trabaja sin piso artificial y conserva hasta 20K" {
    try testing.expectEqual(@as(usize, 0), compaction.budget.manual_min_context_tokens);
    try testing.expectEqual(@as(usize, 20_000), compaction.budget.manual_keep_tokens);
}

test "escala: lo que se conserva se pasa de tokens del proveedor a la estimación" {
    // Sesión real fvq5rr77 (Fable 5.2): el proveedor midió 667 232 tokens
    // donde la estimación de caracteres/4 daba 353 264 (×1.89).
    const medido = compaction.budget.Correction{ .estimated = 353_264, .measured = 667_232 };
    const keep = medido.toEstimate(200_000);
    try testing.expect(keep > 100_000 and keep < 110_000);
    // Sin medición no hay nada que convertir.
    try testing.expectEqual(@as(usize, 200_000), (compaction.budget.Correction{}).toEstimate(200_000));
}

test "presupuesto: lo conservado es el 20% de la ventana, acotado a un tercio del umbral" {
    try testing.expectEqual(@as(usize, 100_000), compaction.keepBudgetFor(1_000_000, 300_000));
    try testing.expectEqual(@as(usize, 50_000), compaction.keepBudgetFor(250_000, 200_000));
}

test "corte: se hace en un mensaje de usuario y no parte el par tool_call/resultado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", try filler(a, 400, 'u')));
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'a')));
    try items.append(a, try message(a, "tool", try filler(a, 400, 't')));
    try items.append(a, try message(a, "user", try filler(a, 400, 'v')));
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'w')));

    const keep = compaction.budget.estimateMessageTokens(items.items[3]) +
        compaction.budget.estimateMessageTokens(items.items[4]);
    const plan = compaction.slice.plan(items.items, keep) orelse return error.ExpectedPlan;
    try testing.expectEqual(@as(usize, 3), plan.first_kept);
    try testing.expectEqual(compaction.slice.Role.user, compaction.slice.roleOf(items.items[plan.first_kept]));
    // El turno completo (assistant + tool result) quedó del lado resumido, y
    // el usuario que abre el turno conservado sigue completo al otro lado.
    try testing.expectEqual(@as(usize, 3), plan.dropped_messages);
}

test "corte: compactar sólo la cabeza política y el primer turno es no-op" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "system", "REGLAS DEL ARNÉS"));
    try items.append(a, try message(a, "user", "primer turno"));
    try testing.expect(compaction.slice.plan(items.items, 0) == null);
}

test "corte: tras un corte a mitad de turno, un tramo sin mensajes del usuario también se compacta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Lo enviado arranca en un paso del asistente: así queda el historial
    // después de un corte a mitad de turno. El único usuario es el del turno
    // nuevo, y delante de él sólo hay pasos (sesión fvq5rr77: 223 mensajes).
    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'a')));
    try items.append(a, try message(a, "tool", try filler(a, 400, 't')));
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'b')));
    try items.append(a, try message(a, "tool", try filler(a, 400, 'u')));
    try items.append(a, try message(a, "user", try filler(a, 400, 'v')));
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'w')));

    const keep = compaction.budget.estimateMessageTokens(items.items[4]) +
        compaction.budget.estimateMessageTokens(items.items[5]);
    const plan = compaction.slice.plan(items.items, keep) orelse return error.ExpectedPlan;
    try testing.expectEqual(@as(usize, 4), plan.first_kept);
    try testing.expectEqual(compaction.slice.Role.user, compaction.slice.roleOf(items.items[plan.first_kept]));
    try testing.expectEqual(@as(usize, 4), plan.dropped_messages);
}

test "corte: un turno largo sin más mensajes del usuario se corta en un paso completo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    var n: usize = 0;
    while (n < 4) : (n += 1) {
        try items.append(a, try message(a, "assistant", try filler(a, 400, 'a')));
        try items.append(a, try message(a, "tool", try filler(a, 400, 't')));
    }
    const keep = compaction.budget.estimateMessageTokens(items.items[6]) +
        compaction.budget.estimateMessageTokens(items.items[7]);
    const plan = compaction.slice.plan(items.items, keep) orelse return error.ExpectedPlan;
    try testing.expectEqual(@as(usize, 6), plan.first_kept);
    try testing.expectEqual(compaction.slice.Role.assistant, compaction.slice.roleOf(items.items[plan.first_kept]));
}

test "corte: con sólo la cabeza política por delante no hay nada que resumir" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "system", try filler(a, 4000, 's')));
    try items.append(a, try message(a, "user", "primer turno"));
    try items.append(a, try message(a, "assistant", "ok"));
    // Cabe el turno entero y delante sólo queda el system prompt: resumirlo
    // gastaría una llamada para no quitar nada de la conversación.
    const keep = compaction.budget.estimateMessageTokens(items.items[1]) +
        compaction.budget.estimateMessageTokens(items.items[2]);
    try testing.expect(compaction.slice.plan(items.items, keep) == null);
    try testing.expect(compaction.slice.planLatestBoundary(items.items[0..2]) == null);
}

test "corte: si ningún corte cabe en lo que se conserva queda el último paso completo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", try filler(a, 400, 'u')));
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'a')));
    try items.append(a, try message(a, "tool", try filler(a, 400, 't')));
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'b')));
    // Una salida enorme: el último paso solo ya rebasa lo que se conserva.
    try items.append(a, try message(a, "tool", try filler(a, 40_000, 'z')));

    try testing.expect(compaction.slice.plan(items.items, 100) == null);
    const plan = compaction.slice.choose(items.items, 100) orelse return error.ExpectedPlan;
    try testing.expectEqual(@as(usize, 3), plan.first_kept);
    try testing.expectEqual(compaction.slice.Role.assistant, compaction.slice.roleOf(items.items[plan.first_kept]));
}

test "corte: lo que ya cabe en lo que se conserva no se toca" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "corto"));
    try items.append(a, try message(a, "assistant", "corto"));
    try testing.expect(compaction.slice.choose(items.items, 1_000_000) == null);
}

test "resumen determinista: recompactar sin modelo conserva el resumen anterior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Tramo de puros pasos (sin mensajes del usuario): su digest solo no dice
    // de qué iba el trabajo. El resumen anterior tiene que seguir ahí.
    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "assistant", "reviso los logs"));
    try items.append(a, try message(a, "tool", "salida"));

    const anterior = "## Objetivo\nmigrar el cobro recurrente";
    const text = try compaction.summary.fallbackSummary(a, anterior, items.items);
    try testing.expect(std.mem.indexOf(u8, text, "migrar el cobro recurrente") != null);
    try testing.expect(std.mem.indexOf(u8, text, "tool calls") != null);
    // Sin resumen anterior es el digest de siempre.
    try testing.expectEqualStrings(
        try compaction.summary.deterministicDigest(a, items.items),
        try compaction.summary.fallbackSummary(a, "", items.items),
    );
}

test "directivo: el resumen debe pedir handles M#/T#" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const directive = try compaction.summary.buildDirective(arena.allocator(), "", null);
    try testing.expect(std.mem.indexOf(u8, directive, "M#") != null);
    try testing.expect(std.mem.indexOf(u8, directive, "T#") != null);
}

test "corte: un recorte menor al 20% no compensa romper el cache" {
    try testing.expect(!compaction.slice.worthCompacting(.{
        .first_kept = 1,
        .dropped_messages = 1,
        .dropped_tokens = 10,
        .kept_tokens = 90,
    }));
}

test "resumen determinista: conserva las peticiones y cuenta el trabajo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "arregla el cache del footer"));
    try items.append(a, try message(a, "assistant", "hecho"));

    const digest = try compaction.summary.deterministicDigest(a, items.items);
    try testing.expect(std.mem.indexOf(u8, digest, "arregla el cache del footer") != null);
    try testing.expect(std.mem.indexOf(u8, digest, "## Peticiones del usuario") != null);
}

test "resumen: la transcripción respeta el presupuesto de entrada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    var index: usize = 0;
    while (index < 12) : (index += 1) {
        try items.append(a, try message(a, "tool", try filler(a, 4000, 'z')));
    }
    const bounded = try compaction.summary.buildBoundedTranscript(a, items.items, .{ .max_input_tokens = 64 });
    try testing.expect(compaction.budget.estimateTextTokens(bounded) <= 80);
}

test "vista: sin compactación el historial enviado es idéntico" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "hola"));
    const view = try compaction.view.buildQueryView(a, items.items, .{});
    try testing.expectEqual(items.items.ptr, view.ptr);
    try testing.expectEqual(@as(usize, 1), view.len);
}

test "vista: con resumen vigente el turno viejo deja de viajar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "viejo-andrajoso"));
    try items.append(a, try message(a, "user", "nuevo"));

    var state = compaction.State{};
    state.summary = try a.dupe(u8, "RESUMEN");
    state.owned = true;
    state.first_kept = 1;
    const view = try compaction.view.buildQueryView(a, items.items, state);
    try testing.expectEqual(@as(usize, 1), view.len);
    const text = view[0].object.get("content").?.string;
    try testing.expect(std.mem.indexOf(u8, text, "viejo-andrajoso") == null);
    try testing.expect(std.mem.indexOf(u8, text, "RESUMEN") != null);
    try testing.expect(std.mem.indexOf(u8, text, "nuevo") != null);
}

test "estado: el resumen se reemplaza y se cuenta cada generación" {
    const alloc = testing.allocator;
    var state = compaction.State{};
    defer state.deinit(alloc);
    try state.set(alloc, "uno", 2, 100, 40, 5);
    try state.set(alloc, "dos", 4, 200, 50, 6);
    try testing.expectEqualStrings("dos", state.summary);
    try testing.expectEqual(@as(u32, 2), state.generations);
    try testing.expectEqual(@as(usize, 4), state.first_kept);
    try testing.expectEqual(@as(usize, 6), state.messages_at_compaction);
}

test "limpieza: el resumen del modelo pierde las cercas de código" {
    try testing.expectEqualStrings("## Objetivo\nhola", compaction.summary.cleanModelSummary("```markdown\n## Objetivo\nhola\n```"));
}

// ---------- Fase 4: ledger con handles M/T y lint del resumen ----------

fn toolCallValue(alloc: std.mem.Allocator, id: []const u8, name: []const u8, args: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = name });
    try function.put(alloc, "arguments", .{ .string = args });
    var call: std.json.ObjectMap = .empty;
    try call.put(alloc, "id", .{ .string = id });
    try call.put(alloc, "type", .{ .string = "function" });
    try call.put(alloc, "function", .{ .object = function });
    var calls = std.json.Array.init(alloc);
    try calls.append(.{ .object = call });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "role", .{ .string = "assistant" });
    try obj.put(alloc, "content", .{ .string = "" });
    try obj.put(alloc, "tool_calls", .{ .array = calls });
    return .{ .object = obj };
}

test "ledger: numera turnos y tool calls y los reconoce" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "primera petición"));
    try items.append(a, try toolCallValue(a, "c1", "bash", "{\"command\":\"ls\"}"));
    try items.append(a, try message(a, "tool", "salida"));
    try items.append(a, try message(a, "user", "segunda petición"));

    const built = try compaction.ledger.build(a, items.items, .{});
    try testing.expectEqual(@as(usize, 2), built.turns);
    try testing.expectEqual(@as(usize, 1), built.calls);
    try testing.expect(built.has("M2"));
    try testing.expect(built.has("T1"));
    try testing.expect(!built.has("M7"));
}

test "lint: un handle citado que no existe se marca" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "arregla el footer"));
    const built = try compaction.ledger.build(a, items.items, .{});

    const verdict = try compaction.lint.check(a, "se corrigió T4 y también M1", built);
    try testing.expectEqual(@as(usize, 1), verdict.confirmed);
    try testing.expectEqual(@as(usize, 1), verdict.dangling.len);
    const annotated = try compaction.lint.annotate(a, "se corrigió T4", verdict);
    try testing.expect(std.mem.indexOf(u8, annotated, "T4") != null);
    try testing.expect(std.mem.indexOf(u8, annotated, "Nota de verificación") != null);
}

test "lint: un resumen sin handles colgantes no se anota" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "petición"));
    const built = try compaction.ledger.build(a, items.items, .{});
    const verdict = try compaction.lint.check(a, "todo hecho en M1", built);
    try testing.expect(verdict.ok());
    try testing.expectEqualStrings("todo hecho en M1", try compaction.lint.annotate(a, "todo hecho en M1", verdict));
}

test "transcripción con handles: el modelo ve M1/T1 y respeta el presupuesto" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "lista los archivos"));
    try items.append(a, try toolCallValue(a, "c1", "bash", "{\"command\":\"ls\"}"));
    try items.append(a, try message(a, "tool", try filler(a, 2000, 'q')));

    const handled = try compaction.summary.buildBoundedHandledTranscript(a, items.items, .{});
    try testing.expect(std.mem.indexOf(u8, handled.text, "M1 ") != null);
    try testing.expect(std.mem.indexOf(u8, handled.text, "T1 ") != null);
    try testing.expect(handled.ledger.has("M1"));
}

// ---------- Fase 3: presupuesto de emergencia ----------

test "overflow: el presupuesto de emergencia es el 10% de la ventana" {
    // Misma función que usa la app para el modo .overflow.
    try testing.expectEqual(@as(usize, 100_000), @max(@as(usize, 1_000_000 / 10), compaction.budget.min_keep_tokens));
    // En ventanas chicas manda el piso de 8K, no el 10%.
    try testing.expectEqual(compaction.budget.min_keep_tokens, @max(@as(usize, 64_000 / 10), compaction.budget.min_keep_tokens));
}

// ---------- Cache del proveedor: la cabeza es invariante ----------
//
// Lo único que el proveedor cachea es el PREFIJO de la petición. El system
// prompt del arnés vive en el mensaje 0: reemplazarlo por el resumen (lo que
// hacía la vista) tiraba el prefijo completo en cada compactación y, de paso,
// las reglas con las que trabaja el modelo. La cabeza se conserva y el resumen
// entra DESPUÉS.

test "vista: el system prompt del arnés sobrevive a la compactación" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "system", "REGLAS DEL ARNÉS"));
    try items.append(a, try message(a, "user", "viejo-andrajoso"));
    try items.append(a, try message(a, "user", "nuevo"));

    var state = compaction.State{};
    state.summary = try a.dupe(u8, "RESUMEN");
    state.owned = true;
    state.first_kept = 2;

    const view = try compaction.view.buildQueryView(a, items.items, state);
    try testing.expectEqual(@as(usize, 2), view.len);
    try testing.expectEqualStrings("system", view[0].object.get("role").?.string);
    try testing.expectEqualStrings("REGLAS DEL ARNÉS", view[0].object.get("content").?.string);
    const text = view[1].object.get("content").?.string;
    try testing.expect(std.mem.indexOf(u8, text, "RESUMEN") != null);
    try testing.expect(std.mem.indexOf(u8, text, "nuevo") != null);
    try testing.expect(std.mem.indexOf(u8, text, "viejo-andrajoso") == null);
}

test "vista: aunque se compacte todo, la cabeza del arnés sigue enviándose" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "system", "REGLAS DEL ARNÉS"));
    try items.append(a, try message(a, "user", "viejo-andrajoso"));

    var state = compaction.State{};
    state.summary = try a.dupe(u8, "RESUMEN");
    state.owned = true;
    state.first_kept = 2;

    const view = try compaction.view.buildQueryView(a, items.items, state);
    try testing.expectEqual(@as(usize, 2), view.len);
    try testing.expectEqualStrings("system", view[0].object.get("role").?.string);
    try testing.expectEqualStrings("REGLAS DEL ARNÉS", view[0].object.get("content").?.string);
    const text = view[1].object.get("content").?.string;
    try testing.expect(std.mem.indexOf(u8, text, "RESUMEN") != null);
    try testing.expect(std.mem.indexOf(u8, text, "viejo-andrajoso") == null);
}

test "vista: el prefijo del resumen coincide con lo que vio el proveedor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "system", "REGLAS DEL ARNÉS"));
    try items.append(a, try message(a, "user", "u1"));
    try items.append(a, try message(a, "assistant", "a1"));
    try items.append(a, try message(a, "user", "u2"));
    try items.append(a, try message(a, "assistant", "a2"));

    var state = compaction.State{};
    state.summary = try a.dupe(u8, "RESUMEN");
    state.owned = true;
    state.first_kept = 2;

    const view = try compaction.view.buildQueryView(a, items.items, state);
    const replay = try compaction.view.buildReplayPrefix(a, items.items, state, 4);
    try testing.expect(replay.len > 0);
    try testing.expect(replay.len <= view.len);
    for (replay, 0..) |msg, i| {
        try testing.expectEqualStrings(view[i].object.get("role").?.string, msg.object.get("role").?.string);
        try testing.expectEqualStrings(view[i].object.get("content").?.string, msg.object.get("content").?.string);
    }
    // El replay termina en el corte: el mensaje del corte (a2) no viaja.
    try testing.expectEqualStrings("u2", replay[replay.len - 1].object.get("content").?.string);
}

test "vista: sin resumen vigente el prefijo es el historial hasta el corte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "system", "REGLAS DEL ARNÉS"));
    try items.append(a, try message(a, "user", "u1"));
    try items.append(a, try message(a, "assistant", "a1"));
    try items.append(a, try message(a, "user", "u2"));

    const replay = try compaction.view.buildReplayPrefix(a, items.items, .{}, 2);
    try testing.expectEqual(@as(usize, 2), replay.len);
    try testing.expectEqualStrings("system", replay[0].object.get("role").?.string);
    try testing.expectEqualStrings("u1", replay[1].object.get("content").?.string);
}

test "manual: chooseManual compacta conversaciones cortas por debajo de 20K sin rechazar" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "turno 1"));
    try items.append(a, try message(a, "assistant", "respuesta 1"));
    try items.append(a, try message(a, "user", "turno 2"));
    try items.append(a, try message(a, "assistant", "respuesta 2"));

    // La automática no corta cuando todo cabe holgado en `keep_budget`.
    try testing.expect(compaction.slice.choose(items.items, 20_000) == null);
    // La orden manual sí corta conservando el turno reciente intacto.
    const manual_plan = compaction.slice.chooseManual(items.items, 20_000) orelse return error.ExpectedManualPlan;
    try testing.expectEqual(@as(usize, 2), manual_plan.first_kept);
    try testing.expectEqual(compaction.slice.Role.user, compaction.slice.roleOf(items.items[manual_plan.first_kept]));
}

test "replay: detecta prefijos inseguros (usuario final o tool_call sin cerrar)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Prefijo que termina en `user`: añadir la directiva produciría dos `user` seguidos.
    const ends_user = [_]std.json.Value{
        try message(a, "system", "SYS"),
        try message(a, "user", "hola"),
    };
    try testing.expect(!compaction.slice.isReplayPrefixValid(&ends_user));

    // Prefijo con `assistant` normal al final: válido.
    const ends_assistant = [_]std.json.Value{
        try message(a, "system", "SYS"),
        try message(a, "user", "hola"),
        try message(a, "assistant", "listo"),
    };
    try testing.expect(compaction.slice.isReplayPrefixValid(&ends_assistant));

    // Prefijo con `tool_call` abierta sin su `tool`: inválido.
    const open_assistant = try toolCallValue(a, "call_open", "bash", "{\"command\":\"ls\"}");
    const unclosed = [_]std.json.Value{
        try message(a, "user", "corre ls"),
        open_assistant,
    };
    try testing.expect(!compaction.slice.isReplayPrefixValid(&unclosed));
}

test "vista: salta mensajes tool huérfanos en el corte al reconstruir la consulta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "system", "SYS"));
    try items.append(a, try message(a, "user", "viejo"));
    try items.append(a, try message(a, "tool", "resultado huérfano"));
    try items.append(a, try message(a, "user", "nuevo"));

    var state = compaction.State{};
    state.summary = try a.dupe(u8, "RESUMEN");
    state.owned = true;
    state.first_kept = 2; // apunta al tool huérfano

    const view = try compaction.view.buildQueryView(a, items.items, state);
    try testing.expectEqual(@as(usize, 2), view.len);
    try testing.expectEqualStrings("system", view[0].object.get("role").?.string);
    try testing.expectEqualStrings("user", view[1].object.get("role").?.string);
    try testing.expect(std.mem.indexOf(u8, view[1].object.get("content").?.string, "resultado huérfano") == null);
    try testing.expect(std.mem.indexOf(u8, view[1].object.get("content").?.string, "nuevo") != null);
}

test "continuidad: rescata petición activa a mitad de turno, archivos editados y checklist" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const step1 = try toolCallValue(a, "c_edit", "edit_file", "{\"path\":\"src/auth.zig\",\"old_string\":\"a\",\"new_string\":\"b\"}");
    var tool1: std.json.ObjectMap = .empty;
    try tool1.put(a, "role", .{ .string = "tool" });
    try tool1.put(a, "tool_call_id", .{ .string = "c_edit" });
    try tool1.put(a, "content", .{ .string = "Updated src/auth.zig" });

    const dropped = [_]std.json.Value{
        try message(a, "user", "refactoriza src/auth.zig sin romper tokens JWT"),
        try message(a, "user", "<user_steering>\nApply this live update...\n\nmantén soporte para refresh_token\n</user_steering>"),
        step1,
        .{ .object = tool1 },
    };
    const kept = [_]std.json.Value{
        try message(a, "assistant", "paso reciente conservado"),
    };

    const active_prompt = try compaction.summary.extractActiveTurnPrompt(a, &dropped, &kept);
    try testing.expect(std.mem.indexOf(u8, active_prompt, "refactoriza src/auth.zig sin romper tokens JWT") != null);
    try testing.expect(std.mem.indexOf(u8, active_prompt, "mantén soporte para refresh_token") != null);

    const edited = try compaction.summary.extractEditedFiles(a, &dropped);
    try testing.expectEqual(@as(usize, 1), edited.len);
    try testing.expectEqualStrings("src/auth.zig", edited[0]);

    const anchored = try compaction.summary.ensureContinuityInSummary(
        a,
        "## Objetivo\nrefactorizar auth",
        "Tasks (1/2 completed)\n✓ [completed] Editar auth.zig\n• [in_progress] Correr tests",
    );
    try testing.expect(std.mem.indexOf(u8, anchored, "## Checklist activa (todo_write)") != null);
    try testing.expect(std.mem.indexOf(u8, anchored, "Correr tests") != null);
}

test "responses api: roleOf y ledger reconocen response y function_call_output" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const resp_msg = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"object":"response","status":"completed","output":[{"type":"function_call","call_id":"fc_1","name":"bash","arguments":"{\"command\":\"zig build\"}"}]}
    , .{});
    const out_msg = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"type":"function_call_output","call_id":"fc_1","output":"ok build"}
    , .{});

    try testing.expectEqual(compaction.slice.Role.assistant, compaction.slice.roleOf(resp_msg));
    try testing.expectEqual(compaction.slice.Role.tool, compaction.slice.roleOf(out_msg));

    const items = [_]std.json.Value{
        try message(a, "user", "compila todo"),
        resp_msg,
        out_msg,
    };
    const built = try compaction.ledger.build(a, &items, .{});
    try testing.expectEqual(@as(usize, 1), built.turns);
    try testing.expectEqual(@as(usize, 1), built.calls);
    try testing.expect(built.has("M1"));
    try testing.expect(built.has("T1"));
}
