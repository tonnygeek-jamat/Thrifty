//! Vista de consulta: el historial que se ENVÍA al modelo cuando hay un
//! resumen de compactación vigente.
//!
//! `app.messages` conserva la conversación completa (la transcripción visible
//! no se toca nunca). Aquí se arma la lista que va al proveedor:
//!
//!     [system prompt del arnés] ++ [resumen] ++ messages[first_kept..]
//!
//! La CABEZA es política, no historia: el system prompt dice cómo trabajar y
//! el proveedor sólo cachea el PREFIJO de la petición. Reemplazarlo por el
//! resumen tiraba el cache completo en el token 0 y dejaba al modelo sin sus
//! reglas, así que se conserva tal cual y el resumen entra después.
//!
//! Si el primer mensaje conservado es del usuario, el resumen se FUNDE con él
//! en un solo mensaje: así la conversación mantiene la alternancia
//! usuario/asistente que exigen los proveedores estrictos (Anthropic) en vez
//! de mandar dos turnos de usuario seguidos.
const std = @import("std");
const state_mod = @import("state.zig");
const slice = @import("slice.zig");

pub const summary_prefix = "[Contexto compactado de la conversación anterior]\n";
pub const summary_suffix = "\n[Fin del contexto compactado]";

fn summaryBlock(alloc: std.mem.Allocator, summary_text: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ summary_prefix, summary_text, summary_suffix });
}

fn contentTextOf(msg: std.json.Value) ?[]const u8 {
    if (msg != .object) return null;
    const content = msg.object.get("content") orelse return null;
    if (content != .string) return null;
    return content.string;
}

fn userMessage(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "role", .{ .string = "user" });
    try obj.put(alloc, "content", .{ .string = text });
    return .{ .object = obj };
}

fn isSystemMessage(msg: std.json.Value) bool {
    if (msg != .object) return false;
    const role = msg.object.get("role") orelse return false;
    if (role != .string) return false;
    return std.mem.eql(u8, role.string, "system");
}

/// Cuántos mensajes de sistema encabezan la conversación (el system prompt del
/// arnés). No se compactan: son la política con la que trabaja el modelo.
fn leadingSystemCount(messages: []const std.json.Value) usize {
    var n: usize = 0;
    while (n < messages.len and isSystemMessage(messages[n])) n += 1;
    return n;
}

/// Devuelve el historial de consulta. Cuando no hay compactación vigente
/// devuelve la MISMA slice recibida: ningún camino existente cambia.
pub fn buildQueryView(
    alloc: std.mem.Allocator,
    messages: []const std.json.Value,
    state: state_mod.State,
) ![]const std.json.Value {
    if (!state.active()) return messages;
    const cut = @min(state.first_kept, messages.len);
    if (cut == 0) return messages;

    const block = try summaryBlock(alloc, state.summary);
    // La cabeza (system prompt) no entra en el corte: se reenvía literal.
    const head = leadingSystemCount(messages[0..cut]);

    // Todo el historial quedó compactado: viajan la cabeza y el resumen.
    if (cut >= messages.len) {
        const out = try alloc.alloc(std.json.Value, head + 1);
        @memcpy(out[0..head], messages[0..head]);
        out[head] = try userMessage(alloc, block);
        return out;
    }

    const first = messages[cut];
    const mergeable = slice.roleOf(first) == .user and contentTextOf(first) != null;
    const tail_start = cut + @as(usize, if (mergeable) 1 else 0);

    const out = try alloc.alloc(std.json.Value, head + 1 + messages.len - tail_start);
    @memcpy(out[0..head], messages[0..head]);
    if (mergeable) {
        const merged = try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ block, contentTextOf(first).? });
        out[head] = try userMessage(alloc, merged);
    } else {
        out[head] = try userMessage(alloc, block);
    }
    @memcpy(out[head + 1 ..], messages[tail_start..]);
    return out;
}

/// Prefijo literal que la última petición envió hasta `cut`: la cabeza del
/// arnés, el resumen vigente (si lo hay) y el tramo literal, reconstruido con
/// el MISMO constructor que la vista. Al ser un prefijo genuino de la petición
/// anterior, el turno de resumen lee el cache del proveedor en vez de pagar el
/// tramo completo como entrada nueva.
pub fn buildReplayPrefix(
    alloc: std.mem.Allocator,
    messages: []const std.json.Value,
    state: state_mod.State,
    cut: usize,
) ![]const std.json.Value {
    return buildQueryView(alloc, messages[0..@min(cut, messages.len)], state);
}

test "vista: sin compactación devuelve la misma slice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try userMessage(a, "hola"));
    const view = try buildQueryView(a, items.items, .{});
    try std.testing.expectEqual(items.items.ptr, view.ptr);
    try std.testing.expectEqual(@as(usize, 1), view.len);
}

test "vista: funde el resumen con el primer usuario conservado" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try userMessage(a, "viejo"));
    try items.append(a, try userMessage(a, "nuevo"));

    var state = state_mod.State{};
    state.summary = try a.dupe(u8, "RESUMEN");
    state.owned = true;
    state.first_kept = 1;

    const view = try buildQueryView(a, items.items, state);
    try std.testing.expectEqual(@as(usize, 1), view.len);
    const text = contentTextOf(view[0]).?;
    try std.testing.expect(std.mem.indexOf(u8, text, summary_prefix) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "RESUMEN") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "nuevo") != null);
    // El mensaje viejo ya no viaja.
    try std.testing.expect(std.mem.indexOf(u8, text, "viejo") == null);
}

test "vista: conserva el rol assistant y no funde" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var assistant: std.json.ObjectMap = .empty;
    try assistant.put(a, "role", .{ .string = "assistant" });
    try assistant.put(a, "content", .{ .string = "respuesta" });

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try userMessage(a, "viejo"));
    try items.append(a, .{ .object = assistant });

    var state = state_mod.State{};
    state.summary = try a.dupe(u8, "RESUMEN");
    state.owned = true;
    state.first_kept = 1;

    const view = try buildQueryView(a, items.items, state);
    try std.testing.expectEqual(@as(usize, 2), view.len);
    try std.testing.expectEqualStrings("assistant", view[1].object.get("role").?.string);
}

test "vista: historial totalmente compactado manda sólo el resumen" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try userMessage(a, "viejo"));

    var state = state_mod.State{};
    state.summary = try a.dupe(u8, "RESUMEN");
    state.owned = true;
    state.first_kept = 1;

    const view = try buildQueryView(a, items.items, state);
    try std.testing.expectEqual(@as(usize, 1), view.len);
    try std.testing.expect(std.mem.indexOf(u8, contentTextOf(view[0]).?, "RESUMEN") != null);
}
