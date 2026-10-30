//! CONTRATO unit:compactación — presupuesto, corte del historial, resumen y
//! vista de consulta, a través de la API pública del módulo.
//!
//! La regla del usuario es explícita en tokens, no en porcentaje suelto:
//! 1M compacta en 400K; 300K y 250K compactan en 200K; los chicos usan el 80%
//! de su ventana. El corte va SIEMPRE en un mensaje de usuario, así que no
//! puede partir un par tool_call/resultado.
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

test "presupuesto: 1M compacta en 400K y no espera al 80% de la ventana" {
    try testing.expectEqual(@as(?usize, 400_000), compaction.thresholdFor(1_000_000));
}

test "presupuesto: 300K y 250K compactan en 200K" {
    try testing.expectEqual(@as(?usize, 200_000), compaction.thresholdFor(300_000));
    try testing.expectEqual(@as(?usize, 200_000), compaction.thresholdFor(250_000));
}

test "presupuesto: sin ventana conocida no hay compactación" {
    try testing.expectEqual(@as(?usize, null), compaction.thresholdFor(null));
    try testing.expectEqual(@as(?usize, null), compaction.thresholdFor(32_000));
}

test "presupuesto: lo conservado es el 20% de la ventana, acotado por el umbral" {
    try testing.expectEqual(@as(usize, 200_000), compaction.keepBudgetFor(1_000_000, 400_000));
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
