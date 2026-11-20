//! CONTRATO unit:compaction-cache — cuándo la petición de resumen de una
//! compactación puede leerse del cache del proveedor.
//!
//! El resumen reusa el prefijo literal de la conversación para pagarse a
//! precio de cache. En las sesiones reales (auditoría 2026-11-12) eso pasó en
//! 1 de 5 compactaciones; las otras 4 pagaron el prefijo entero y además lo
//! ESCRIBIERON en cache (1.02M tokens que nadie vuelve a leer). La razón, caso
//! por caso: el prefijo sólo pega si el corte cae después de la última vez
//! que el cache se reinició (una pausa más larga que su vida, la compactación
//! anterior, un cambio de effort o de modelo).
const std = @import("std");
const testing = std.testing;
const miniswe = @import("miniswe");
const compaction = miniswe.tui.compaction;
const cache_fit = compaction.cache_fit;

fn message(a: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "role", .{ .string = role });
    try obj.put(a, "content", .{ .string = content });
    return .{ .object = obj };
}

/// Respuesta del asistente con lo que midió el proveedor.
fn call(a: std.mem.Allocator, prompt: i64, cached: i64, timestamp: f64) !std.json.Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(a, "prompt_tokens", .{ .integer = prompt });
    try extra.put(a, "completion_tokens", .{ .integer = 10 });
    try extra.put(a, "cached_tokens", .{ .integer = cached });
    try extra.put(a, "timestamp", .{ .float = timestamp });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "role", .{ .string = "assistant" });
    try obj.put(a, "content", .{ .string = "paso" });
    try obj.put(a, "extra", .{ .object = extra });
    return .{ .object = obj };
}

const anthropic: cache_fit.Provider = .{ .expiry_s = 300, .breakpoints = true };
const prefix_auto: cache_fit.Provider = .{ .expiry_s = 900, .breakpoints = false };
const unknown: cache_fit.Provider = .{ .expiry_s = null, .breakpoints = false };

test "foto: sin llamadas medidas no se sabe nada" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "hola"));
    try items.append(a, try message(a, "assistant", "qué tal"));
    const snap = cache_fit.snapshot(items.items);
    try testing.expect(snap.last == null);
    try testing.expectEqual(@as(usize, 0), snap.reset_index);
}

test "foto: el cache arranca en la primera llamada y se reinicia donde el prefijo ya enviado no pegó" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "arranca"));
    try items.append(a, try call(a, 2_000, 0, 100)); // 1: primera llamada, cache vacío
    try items.append(a, try message(a, "tool", "salida"));
    try items.append(a, try call(a, 10_000, 1_990, 110)); // 3: pegó todo lo anterior; lo demás es nuevo
    try items.append(a, try message(a, "tool", "salida"));
    try items.append(a, try call(a, 12_000, 9_990, 120)); // 5: normal
    {
        const snap = cache_fit.snapshot(items.items);
        // Un paso que agrega mucho contenido NO es un reinicio: lo que ya se
        // había enviado (2 000) sí pegó.
        try testing.expectEqual(@as(usize, 1), snap.reset_index);
        try testing.expectEqual(@as(usize, 5), snap.last.?.index);
        try testing.expectEqual(@as(f64, 120), snap.last.?.timestamp.?);
    }
    // El usuario vuelve tras una pausa: se reescribe todo (fvq5rr77, seq 433:
    // 579 266 de prompt, 1 737 en cache).
    try items.append(a, try message(a, "user", "sigue"));
    try items.append(a, try call(a, 12_500, 1_737, 20_000)); // 7: frío
    try items.append(a, try message(a, "tool", "salida"));
    try items.append(a, try call(a, 13_000, 12_498, 20_010)); // 9: normal
    const snap = cache_fit.snapshot(items.items);
    try testing.expectEqual(@as(usize, 7), snap.reset_index);
    try testing.expectEqual(@as(usize, 9), snap.last.?.index);
}

test "foto: tras compactar el prompt baja y el cache vuelve a empezar ahí" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "arranca"));
    try items.append(a, try call(a, 2_000, 0, 100));
    try items.append(a, try message(a, "tool", "salida"));
    try items.append(a, try call(a, 391_277, 374_669, 200));
    try items.append(a, try message(a, "tool", "salida"));
    // Primera llamada con la vista compactada: 281 043 de prompt, sólo el
    // system en cache (fvq5rr77, seq 224).
    try items.append(a, try call(a, 281_043, 1_737, 300));
    try testing.expectEqual(@as(usize, 5), cache_fit.snapshot(items.items).reset_index);
}

test "prefijo: pega si el cache sigue vivo y el corte cae después del último reinicio" {
    const snap: cache_fit.Snapshot = .{ .last = .{ .index = 40, .prompt = 400_000, .cached = 399_000, .timestamp = 1_000 }, .reset_index = 12 };
    // Sesión activa, corte después del reinicio: pega.
    try testing.expect(cache_fit.replayCanHit(snap, anthropic, 1_060, 20, 0));
    try testing.expect(cache_fit.replayCanHit(snap, anthropic, 1_060, 12, 0));
    // Corte ANTES del reinicio: los puntos de cache de esa zona ya no existen
    // (fvq5rr77 ×2: 112 735 tokens escritos para nada).
    try testing.expect(!cache_fit.replayCanHit(snap, anthropic, 1_060, 11, 0));
    // La compactación anterior cambió la vista en el mensaje 30: un corte
    // anterior no tiene punto que leer; uno posterior sí.
    try testing.expect(!cache_fit.replayCanHit(snap, anthropic, 1_060, 20, 30));
    try testing.expect(cache_fit.replayCanHit(snap, anthropic, 1_060, 30, 30));
}

test "prefijo: si no se envió nada desde que cambió la vista, el proveedor no la conoce" {
    // Última llamada medida en el mensaje 40; la vista cambió en el 45 (se
    // compactó y todavía no salió ningún request con el resumen nuevo).
    const snap: cache_fit.Snapshot = .{ .last = .{ .index = 40, .prompt = 400_000, .cached = 399_000, .timestamp = 1_000 }, .reset_index = 12 };
    try testing.expect(!cache_fit.replayCanHit(snap, anthropic, 1_060, 45, 45));
    try testing.expect(!cache_fit.replayCanHit(snap, prefix_auto, 1_060, 45, 45));
    // Con una llamada ya hecha sobre la vista nueva vuelve a poder pegar.
    const after: cache_fit.Snapshot = .{ .last = .{ .index = 47, .prompt = 200_000, .cached = 199_000, .timestamp = 1_000 }, .reset_index = 45 };
    try testing.expect(cache_fit.replayCanHit(after, anthropic, 1_060, 46, 45));
    try testing.expect(cache_fit.replayCanHit(after, prefix_auto, 1_060, 46, 45));
}

test "prefijo: con el cache vencido no pega, esté donde esté el corte" {
    const snap: cache_fit.Snapshot = .{ .last = .{ .index = 40, .prompt = 583_386, .cached = 580_000, .timestamp = 1_000 }, .reset_index = 2 };
    // 5 minutos en Anthropic.
    try testing.expect(cache_fit.replayCanHit(snap, anthropic, 1_299, 20, 0));
    try testing.expect(!cache_fit.replayCanHit(snap, anthropic, 1_300, 20, 0));
    // ~15 minutos en z.ai.
    try testing.expect(cache_fit.replayCanHit(snap, prefix_auto, 1_800, 20, 0));
    try testing.expect(!cache_fit.replayCanHit(snap, prefix_auto, 1_900, 20, 0));
}

test "prefijo: un proveedor que cachea por prefijo no depende de dónde cae el corte" {
    const snap: cache_fit.Snapshot = .{ .last = .{ .index = 40, .prompt = 100_000, .cached = 99_000, .timestamp = 1_000 }, .reset_index = 30 };
    try testing.expect(cache_fit.replayCanHit(snap, prefix_auto, 1_060, 5, 0));
    try testing.expect(!cache_fit.replayCanHit(snap, anthropic, 1_060, 5, 0));
}

test "prefijo: sin mediciones o sin vida de cache conocida se manda como siempre" {
    // Sin ninguna llamada medida no hay con qué decidir.
    try testing.expect(cache_fit.replayCanHit(.{}, anthropic, 1_000_000, 5, 0));
    // Proveedor del que no se conoce la vida del cache: aunque haya pasado un día.
    const snap: cache_fit.Snapshot = .{ .last = .{ .index = 40, .prompt = 100_000, .cached = 99_000, .timestamp = 1_000 }, .reset_index = 2 };
    try testing.expect(cache_fit.replayCanHit(snap, unknown, 90_000, 5, 0));
    // Llamada sin hora: tampoco se puede decir que venció.
    const no_clock: cache_fit.Snapshot = .{ .last = .{ .index = 40, .prompt = 100_000, .cached = 99_000, .timestamp = null }, .reset_index = 2 };
    try testing.expect(cache_fit.replayCanHit(no_clock, anthropic, 90_000, 5, 0));
}

test "corte para el cache: la primera frontera en o después de un índice" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "u1")); // 0
    try items.append(a, try message(a, "assistant", "a1")); // 1
    try items.append(a, try message(a, "tool", "t1")); // 2
    try items.append(a, try message(a, "tool", "t1b")); // 3
    try items.append(a, try message(a, "assistant", "a2")); // 4
    try items.append(a, try message(a, "tool", "t2")); // 5
    try items.append(a, try message(a, "user", "u2")); // 6
    try items.append(a, try message(a, "assistant", "a3")); // 7

    // Un resultado de herramienta no es frontera: el corte sube al paso que sigue.
    try testing.expectEqual(@as(usize, 4), compaction.slice.planFrom(items.items, 2).?.first_kept);
    try testing.expectEqual(@as(usize, 4), compaction.slice.planFrom(items.items, 4).?.first_kept);
    try testing.expectEqual(@as(usize, 6), compaction.slice.planFrom(items.items, 5).?.first_kept);
    // El plan reparte los tokens como cualquier otro.
    const plan = compaction.slice.planFrom(items.items, 5).?;
    try testing.expectEqual(@as(usize, 6), plan.dropped_messages);
    try testing.expect(plan.dropped_tokens > 0 and plan.kept_tokens > 0);
    // El corte más temprano posible es 1 (cortar en 0 no descarta nada), y
    // pasado el final no queda frontera.
    try testing.expectEqual(@as(usize, 1), compaction.slice.planFrom(items.items, 0).?.first_kept);
    try testing.expect(compaction.slice.planFrom(items.items, 8) == null);
}

// ---------- La transcripción aprovecha su presupuesto ----------
//
// Cuando el resumen no puede leerse del cache va como transcripción. Con el
// recorte fijo de siempre (200 caracteres por resultado) un tramo de 40K
// tokens quedaba en menos de 2K: el modelo resumía casi a ciegas.

fn filler(a: std.mem.Allocator, len: usize, byte: u8) ![]const u8 {
    const buf = try a.alloc(u8, len);
    @memset(buf, byte);
    return buf;
}

fn toolCall(a: std.mem.Allocator, id: []const u8, command: []const u8) !std.json.Value {
    var function: std.json.ObjectMap = .empty;
    try function.put(a, "name", .{ .string = "bash" });
    try function.put(a, "arguments", .{ .string = try std.fmt.allocPrint(a, "{{\"command\":\"{s}\"}}", .{command}) });
    var one: std.json.ObjectMap = .empty;
    try one.put(a, "id", .{ .string = id });
    try one.put(a, "type", .{ .string = "function" });
    try one.put(a, "function", .{ .object = function });
    var calls = std.json.Array.init(a);
    try calls.append(.{ .object = one });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "role", .{ .string = "assistant" });
    try obj.put(a, "content", .{ .string = "" });
    try obj.put(a, "tool_calls", .{ .array = calls });
    return .{ .object = obj };
}

test "transcripción ajustada: un tramo chico viaja casi entero, no en 200 caracteres por resultado" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "revisa por qué falla el cobro recurrente de la suscripción 193087"));
    try items.append(a, try toolCall(a, "c1", "cat src/recurring-charge.service.ts"));
    // 3 000 caracteres de salida con el dato que importa al final.
    const output = try std.fmt.allocPrint(a, "{s}DATO-AL-FINAL-DE-LA-SALIDA", .{try filler(a, 3_000, 'x')});
    try items.append(a, try message(a, "tool", output));

    const tight = try compaction.summary.buildBoundedHandledTranscript(a, items.items, .{});
    const fitted = try compaction.summary.buildFittedHandledTranscript(a, items.items, 30_000);
    // El recorte de siempre pierde el dato; la ajustada lo conserva.
    try testing.expect(std.mem.indexOf(u8, tight.text, "DATO-AL-FINAL-DE-LA-SALIDA") == null);
    try testing.expect(std.mem.indexOf(u8, fitted.text, "DATO-AL-FINAL-DE-LA-SALIDA") != null);
    try testing.expect(std.mem.indexOf(u8, fitted.text, "suscripción 193087") != null);
    // Mismos handles que el modelo puede citar.
    try testing.expect(fitted.ledger.has("M1"));
    try testing.expect(fitted.ledger.has("T1"));
    try testing.expect(std.mem.indexOf(u8, fitted.text, "M1 ") != null);
}

test "transcripción ajustada: nunca pasa del presupuesto y baja de peldaño cuando hace falta" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "petición inicial del usuario"));
    var n: usize = 0;
    while (n < 60) : (n += 1) {
        try items.append(a, try toolCall(a, try std.fmt.allocPrint(a, "c{d}", .{n}), "ls"));
        try items.append(a, try message(a, "tool", try filler(a, 8_000, 'z')));
    }
    // 60 resultados de 8 000 caracteres = ~120K tokens de tramo.
    const roomy = try compaction.summary.buildFittedHandledTranscript(a, items.items, 30_000);
    const tiny = try compaction.summary.buildFittedHandledTranscript(a, items.items, 2_000);
    const tight = try compaction.summary.buildBoundedHandledTranscript(a, items.items, .{});
    try testing.expect(compaction.budget.estimateTextTokens(roomy.text) <= 30_000);
    try testing.expect(compaction.budget.estimateTextTokens(tiny.text) <= 2_100);
    // Con presupuesto de sobra lleva bastante más que el recorte de siempre.
    try testing.expect(roomy.text.len > tight.text.len * 2);
    // La petición del usuario sobrevive en todos los peldaños.
    try testing.expect(std.mem.indexOf(u8, roomy.text, "petición inicial del usuario") != null);
}
