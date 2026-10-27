//! Vista de consulta: el historial que se ENVÍA al modelo cuando hay un
//! resumen de compactación vigente.
//!
//! `app.messages` conserva la conversación completa (la transcripción visible
//! no se toca nunca). Aquí se arma la lista que va al proveedor:
//!
//!     [mensaje con el resumen] ++ messages[first_kept..]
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

    // Todo el historial quedó compactado: sólo viaja el resumen.
    if (cut >= messages.len) {
        const only = try alloc.alloc(std.json.Value, 1);
        only[0] = try userMessage(alloc, block);
        return only;
    }

    const first = messages[cut];
    const mergeable = slice.roleOf(first) == .user and contentTextOf(first) != null;

    const out = try alloc.alloc(std.json.Value, 1 + messages.len - cut - @as(usize, if (mergeable) 1 else 0));
    if (mergeable) {
        const merged = try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ block, contentTextOf(first).? });
        out[0] = try userMessage(alloc, merged);
        @memcpy(out[1..], messages[cut + 1 ..]);
    } else {
        out[0] = try userMessage(alloc, block);
        @memcpy(out[1..], messages[cut..]);
    }
    return out;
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
