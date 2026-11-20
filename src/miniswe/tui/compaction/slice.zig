//! Qué parte del historial se compacta y dónde se corta.
//!
//! El corte cae en una FRONTERA: un mensaje real del usuario (se prefiere:
//! conserva turnos enteros) o, a mitad de un turno largo, el mensaje del
//! asistente que abre un paso. De ahí salen dos invariantes gratis:
//!
//! 1. Ningún par tool_call/resultado se parte (los resultados van siempre
//!    después de su asistente, así que se van completos o se quedan completos).
//! 2. La conversación que sigue empieza por una petición o por un paso
//!    completo, nunca por un resultado de herramienta huérfano.
//!
//! Se camina hacia atrás acumulando tamaño hasta juntar el presupuesto a
//! conservar; lo que queda detrás del corte es lo que se resume.
//!
//! Lo que recibe este módulo es lo que SE ENVÍA: tras una compactación
//! anterior el tramo ya no empieza en la cabeza de la conversación sino en el
//! corte previo, que puede ser un paso del asistente. Un tramo así no trae
//! ningún mensaje del usuario y aun así es conversación que se puede resumir
//! (sesión fvq5rr77, 2026-11-11: 223 mensajes de puros pasos que la guarda
//! vieja rechazaba con «no hay frontera de turno o paso válida»).
const std = @import("std");
const budget = @import("budget.zig");

pub const Role = enum { user, assistant, tool, other };

pub fn roleOf(msg: std.json.Value) Role {
    if (msg != .object) return .other;
    const role = msg.object.get("role") orelse return .other;
    if (role != .string) return .other;
    if (std.mem.eql(u8, role.string, "user")) return .user;
    if (std.mem.eql(u8, role.string, "assistant")) return .assistant;
    if (std.mem.eql(u8, role.string, "tool")) return .tool;
    return .other;
}

/// Extrae el texto completo del `content` de un mensaje (string o todos los
/// bloques `text` de un array multimodal, separados por `\n`). El llamador es
/// dueño del slice devuelto.
pub fn collectContentText(alloc: std.mem.Allocator, msg: std.json.Value) ![]u8 {
    if (msg != .object) return alloc.dupe(u8, "");
    const content = msg.object.get("content") orelse return alloc.dupe(u8, "");
    return switch (content) {
        .string => |s| alloc.dupe(u8, s),
        .array => |a| blk: {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            for (a.items) |part| {
                if (part != .object) continue;
                const t = part.object.get("text") orelse continue;
                if (t != .string or t.string.len == 0) continue;
                if (out.items.len > 0) try out.append(alloc, '\n');
                try out.appendSlice(alloc, t.string);
            }
            break :blk try out.toOwnedSlice(alloc);
        },
        else => alloc.dupe(u8, ""),
    };
}

/// ¿Es un mensaje genuino de usuario (y no un FormatError ni salida cruda)?
pub fn isRealUserTurn(msg: std.json.Value) bool {
    if (roleOf(msg) != .user) return false;
    if (msg == .object) {
        if (msg.object.get("extra")) |extra| {
            if (extra == .object) {
                if (extra.object.get("raw_output") != null) return false;
                if (extra.object.get("interrupt_type") != null) return false;
            }
        }
        if (msg.object.get("content")) |c| {
            if (c == .string) {
                if (std.mem.startsWith(u8, c.string, "Tool call error:")) return false;
                if (std.mem.startsWith(u8, c.string, "<tool_call_error>")) return false;
                if (std.mem.startsWith(u8, c.string, "Every response needs at least one")) return false;
            }
        }
    }
    return true;
}

pub const Plan = struct {
    /// Índice del primer mensaje que se conserva tal cual.
    first_kept: usize,
    /// Mensajes que van al resumen.
    dropped_messages: usize,
    /// Tokens estimados que se van al resumen.
    dropped_tokens: usize,
    /// Tokens estimados que se conservan literales.
    kept_tokens: usize,

    pub fn reductionPercent(self: Plan) u8 {
        const total = self.dropped_tokens +| self.kept_tokens;
        if (total == 0) return 0;
        return @intCast(self.dropped_tokens *| 100 / total);
    }
};

/// El corte que deja como mucho `keep_budget` tokens literales: el primer
/// mensaje del usuario que cabe o, si el último turno no cabe entero, el
/// primer paso suyo que cabe. `null` cuando el historial ya cabe entero,
/// cuando ninguna frontera cabe en el presupuesto (ver `choose`) o cuando
/// delante del corte sólo queda la cabeza política.
pub fn plan(messages: []const std.json.Value, keep_budget: usize) ?Plan {
    if (messages.len < 2) return null;

    var accumulated: usize = 0;
    var index = messages.len;
    var user_candidate: ?usize = null;
    var step_candidate: ?usize = null;
    while (index > 0) {
        index -= 1;
        accumulated += budget.estimateMessageTokens(messages[index]);
        if (accumulated > keep_budget) break;
        const r = roleOf(messages[index]);
        if (r == .user and isRealUserTurn(messages[index])) {
            user_candidate = index;
        } else if (r == .assistant and user_candidate == null) {
            step_candidate = index;
        }
    }

    const first_kept = user_candidate orelse step_candidate orelse return null;
    return planAt(messages, first_kept);
}

/// ¿Hay conversación en el tramo? Un turno real del usuario o un paso del
/// asistente. La cabeza política (system prompt) no lo es: la vista la
/// reenvía literal, así que "resumirla" gastaría una llamada sin quitar nada.
fn hasConversation(messages: []const std.json.Value) bool {
    for (messages) |msg| {
        if (isRealUserTurn(msg)) return true;
        if (roleOf(msg) == .assistant) return true;
    }
    return false;
}

/// Plan con el corte en `first_kept`, o null si no descarta conversación.
fn planAt(messages: []const std.json.Value, first_kept: usize) ?Plan {
    // Cortar en 0 significa "no se tira nada": el turno de resumen costaría
    // sin ahorrar un solo token.
    if (first_kept == 0 or first_kept > messages.len) return null;
    if (!hasConversation(messages[0..first_kept])) return null;

    var dropped_tokens: usize = 0;
    for (messages[0..first_kept]) |msg| dropped_tokens += budget.estimateMessageTokens(msg);
    var kept_tokens: usize = 0;
    for (messages[first_kept..]) |msg| kept_tokens += budget.estimateMessageTokens(msg);

    return Plan{
        .first_kept = first_kept,
        .dropped_messages = first_kept,
        .dropped_tokens = dropped_tokens,
        .kept_tokens = kept_tokens,
    };
}

/// Recuperación de overflow: si ningún corte cabe en el presupuesto, conserva
/// el ÚLTIMO paso completo (assistant + sus tool results). Un turno largo ya
/// no queda irrecuperable por no haber otra frontera de usuario dentro del
/// 10% de la ventana.
pub fn planLatestBoundary(messages: []const std.json.Value) ?Plan {
    if (messages.len < 2) return null;
    var boundary: ?usize = null;
    for (messages, 0..) |msg, index| {
        if (index == 0) continue;
        const role = roleOf(msg);
        if ((role == .user and isRealUserTurn(msg)) or role == .assistant) boundary = index;
    }
    const first_kept = boundary orelse return null;
    const result = planAt(messages, first_kept) orelse return null;
    if (result.dropped_tokens == 0) return null;
    return result;
}

/// El corte de una pasada: el que cabe en lo que se conserva y, si ninguno
/// cabe (el último paso solo ya rebasa el presupuesto), el último paso
/// completo. `null` sólo cuando no hay nada que resumir: lo enviado ya cabe
/// entero, o delante del último paso no queda conversación.
pub fn choose(messages: []const std.json.Value, keep_budget: usize) ?Plan {
    if (budget.estimateMessagesTokens(messages) <= keep_budget) return null;
    return plan(messages, keep_budget) orelse planLatestBoundary(messages);
}

/// El corte en la primera frontera en o después de `min_index` (un mensaje
/// real del usuario o un paso del asistente). Sirve para adelantar un corte
/// hasta donde el cache del proveedor todavía tiene el prefijo: cortar más
/// tarde conserva menos, nunca más. `null` si no queda frontera o si delante
/// de ella no hay conversación.
pub fn planFrom(messages: []const std.json.Value, min_index: usize) ?Plan {
    var index = @max(min_index, 1);
    while (index < messages.len) : (index += 1) {
        const role = roleOf(messages[index]);
        if ((role == .user and isRealUserTurn(messages[index])) or role == .assistant) {
            return planAt(messages, index);
        }
    }
    return null;
}

/// Cortes por debajo de esta reducción no compensan la llamada de resumen ni
/// el rompimiento del prefijo de cache del proveedor.
pub const min_reduction_percent: u8 = 20;

pub fn worthCompacting(plan_result: Plan) bool {
    return plan_result.reductionPercent() >= min_reduction_percent;
}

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

test "corte: sólo en frontera de usuario y nunca parte un par tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    // Turno 1: usuario + assistant(tool) + tool result
    try items.append(a, try message(a, "user", try filler(a, 400, 'x')));
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'y')));
    try items.append(a, try message(a, "tool", try filler(a, 400, 'z')));
    // Turno 2: usuario + assistant final
    try items.append(a, try message(a, "user", try filler(a, 400, 'w')));
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'v')));

    // Presupuesto que alcanza exactamente para el último turno.
    const last_turn_tokens = budget.estimateMessageTokens(items.items[3]) +
        budget.estimateMessageTokens(items.items[4]);
    const result = plan(items.items, last_turn_tokens) orelse return error.ExpectedPlan;
    try std.testing.expectEqual(@as(usize, 3), result.first_kept);
    try std.testing.expectEqual(Role.user, roleOf(items.items[result.first_kept]));
    try std.testing.expectEqual(@as(usize, 3), result.dropped_messages);
}

test "corte: historial que ya cabe no produce plan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "corto"));
    try items.append(a, try message(a, "assistant", "corto"));
    try std.testing.expectEqual(@as(?Plan, null), plan(items.items, 1_000_000));
}

test "corte: todo cabría salvo que el primer mensaje es el único usuario" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", try filler(a, 4000, 'u')));
    try items.append(a, try message(a, "assistant", try filler(a, 4000, 'a')));
    // El único mensaje de usuario es el primero: cortar en 0 no ahorra nada.
    try std.testing.expectEqual(@as(?Plan, null), plan(items.items, 100));
}

test "corte: un solo mensaje no es compactable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", try filler(a, 100, 'x')));
    try std.testing.expectEqual(@as(?Plan, null), plan(items.items, 1));
}

test "corte: un tramo que arranca en un paso (corte previo a mitad de turno) se compacta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'a')));
    try items.append(a, try message(a, "tool", try filler(a, 400, 't')));
    try items.append(a, try message(a, "user", try filler(a, 400, 'u')));
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'b')));

    const keep = budget.estimateMessageTokens(items.items[2]) + budget.estimateMessageTokens(items.items[3]);
    const result = plan(items.items, keep) orelse return error.ExpectedPlan;
    try std.testing.expectEqual(@as(usize, 2), result.first_kept);
    try std.testing.expectEqual(@as(usize, 2), result.dropped_messages);
}

test "corte: la cabeza política sola no se resume, ni con presupuesto ni sin él" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "system", try filler(a, 4000, 's')));
    try items.append(a, try message(a, "user", try filler(a, 400, 'u')));
    try std.testing.expectEqual(@as(?Plan, null), plan(items.items, 200));
    try std.testing.expectEqual(@as(?Plan, null), planLatestBoundary(items.items));
    try std.testing.expectEqual(@as(?Plan, null), choose(items.items, 200));
}

test "elegir corte: el presupuestado si cabe, el último paso si no, nada si ya cabe todo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", try filler(a, 400, 'u')));
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'a')));
    try items.append(a, try message(a, "tool", try filler(a, 400, 't')));
    try items.append(a, try message(a, "assistant", try filler(a, 400, 'b')));
    try items.append(a, try message(a, "tool", try filler(a, 4000, 'z')));

    // Ya cabe todo: nada que resumir.
    try std.testing.expectEqual(@as(?Plan, null), choose(items.items, 1_000_000));
    // Cabe el último paso: corte presupuestado en su asistente.
    const last_step = budget.estimateMessageTokens(items.items[3]) + budget.estimateMessageTokens(items.items[4]);
    try std.testing.expectEqual(@as(usize, 3), (choose(items.items, last_step) orelse return error.ExpectedPlan).first_kept);
    // No cabe ni el último paso: se conserva igual, completo.
    try std.testing.expectEqual(@as(usize, 3), (choose(items.items, 10) orelse return error.ExpectedPlan).first_kept);
    // Un solo paso enviado: no hay nada delante que resumir.
    try std.testing.expectEqual(@as(?Plan, null), choose(items.items[3..], 10));
}

test "corte de overflow: conserva el último paso aunque no quepa en el presupuesto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", try filler(a, 4000, 'u')));
    try items.append(a, try message(a, "assistant", try filler(a, 4000, 'a')));
    try items.append(a, try message(a, "tool", try filler(a, 4000, 't')));
    try items.append(a, try message(a, "assistant", try filler(a, 4000, 'b')));

    const result = planLatestBoundary(items.items) orelse return error.ExpectedOverflowPlan;
    try std.testing.expectEqual(@as(usize, 3), result.first_kept);
    try std.testing.expectEqual(Role.assistant, roleOf(items.items[result.first_kept]));
    try std.testing.expect(result.kept_tokens > 0);
}

test "reducción mínima: por debajo del 20% no compensa" {
    try std.testing.expect(!worthCompacting(.{ .first_kept = 1, .dropped_messages = 1, .dropped_tokens = 10, .kept_tokens = 90 }));
    try std.testing.expect(worthCompacting(.{ .first_kept = 1, .dropped_messages = 1, .dropped_tokens = 90, .kept_tokens = 10 }));
    try std.testing.expect(!worthCompacting(.{ .first_kept = 0, .dropped_messages = 0, .dropped_tokens = 0, .kept_tokens = 0 }));
}
