//! Presupuesto de compactación: CUÁNDO compactar y CUÁNTO conservar.
//!
//! La regla es del usuario y no depende del modelo:
//!
//! - `/compact` trabaja en cualquier momento en que haya pasos o turnos
//!   anteriores que resumir (sin piso artificial) y deja hasta ~20K literales.
//! - La automática corre al rebasar 300K, con cualquier modelo, y deja ~100K
//!   literales (bajando de golpe por debajo del escalón caro de 200K sin
//!   perder el hilo reciente).
//! - Sólo un límite REAL conocido la adelanta: el que el usuario fijó a mano
//!   (`MSWEA_CONTEXT_WINDOW`, `model.context_window`) o el que dio el
//!   proveedor al rechazar un request por tamaño. Entonces corre al 80% de
//!   ese límite. La ventana que declara el catálogo NO cuenta.
//!
//!     sin límite real -> 300K      límite 1M   -> 300K
//!     límite 300K     -> 240K      límite 64K  -> 51.2K
//!
//! Todo lo anterior va en tokens DEL PROVEEDOR. El corte se camina sobre la
//! estimación de caracteres/4, así que lo que se conserva se convierte con
//! `Correction.toEstimate` antes de planear (un proveedor que cuenta 1.9× —
//! Fable 5.2 — conservaba 380K reales creyendo conservar 200K).
const std = @import("std");

/// Punto de la compactación automática, con cualquier modelo.
pub const auto_threshold_tokens: usize = 300_000;
/// Con un límite real conocido, la automática corre a este porcentaje de él.
pub const limit_percent: usize = 80;
/// `/compact` trabaja sin piso artificial siempre que exista conversación previa.
pub const manual_min_context_tokens: usize = 0;
/// Lo que `/compact` conserva literal cuando el historial lo supera (como pi: `keepRecentTokens`).
pub const manual_keep_tokens: usize = 20_000;
/// Piso de lo que se conserva intacto tras compactar en modo automático/overflow.
pub const min_keep_tokens: usize = 8_000;
/// Presupuesto de entrada del turno de resumen (lo que se le manda al modelo).
pub const default_summary_input_tokens: usize = 30_000;

/// Token en el que arranca la compactación automática. `real_limit` es el
/// límite real conocido (config explícita o rechazo del proveedor), nunca la
/// ventana del catálogo; `null` o 0 = no se conoce.
pub fn thresholdFor(real_limit: ?usize) usize {
    const limit = real_limit orelse return auto_threshold_tokens;
    if (limit == 0) return auto_threshold_tokens;
    const percent_limit = if (limit >= 100) limit / 100 * limit_percent else limit * limit_percent / 100;
    return @max(@min(auto_threshold_tokens, percent_limit), 1);
}

/// Tokens que la automática conserva literales: 20% del límite real y nunca
/// más de un tercio del punto de compactación (100K de 300K). Compactar
/// profundo de una vez baja por debajo del escalón caro de 200K y evita
/// romper el cache del proveedor cada pocos turnos.
pub fn keepBudgetFor(real_limit: ?usize, threshold: usize) usize {
    const cap = threshold / 3;
    const limit = real_limit orelse 0;
    if (limit == 0) return @max(cap, min_keep_tokens);
    return @max(@min(limit / 5, cap), min_keep_tokens);
}

/// Estimación conservadora de tokens para un texto: caracteres / 4, con piso
/// de 1 para cualquier texto no vacío (el sesgo va hacia compactar antes).
pub fn estimateTextTokens(text: []const u8) usize {
    if (text.len == 0) return 0;
    return (text.len + 3) / 4;
}

/// Estimación de un valor JSON completo (contenido de mensajes y argumentos).
pub fn estimateValueTokens(value: std.json.Value) usize {
    return switch (value) {
        .string => |s| estimateTextTokens(s),
        .array => |a| blk: {
            var total: usize = 0;
            for (a.items) |item| total += estimateValueTokens(item);
            break :blk total;
        },
        .object => |o| blk: {
            var total: usize = 0;
            var it = o.iterator();
            while (it.next()) |entry| {
                total += estimateTextTokens(entry.key_ptr.*);
                total += estimateValueTokens(entry.value_ptr.*);
            }
            break :blk total;
        },
        else => 0,
    };
}

/// Sobrecoste fijo por mensaje (rol, delimitadores, ids de tool call).
pub const message_overhead_tokens: usize = 4;
pub const fixed_image_tokens: usize = 800;

pub fn estimateContentTokens(content: std.json.Value) usize {
    switch (content) {
        .string => |s| {
            if (std.mem.startsWith(u8, s, "data:image/")) return fixed_image_tokens;
            return estimateTextTokens(s);
        },
        .array => |arr| {
            var total: usize = 0;
            for (arr.items) |part| {
                if (part == .object) {
                    if (part.object.get("type")) |t| {
                        if (t == .string and std.mem.eql(u8, t.string, "image_url")) {
                            total += fixed_image_tokens;
                            continue;
                        }
                    }
                    if (part.object.get("text")) |t| {
                        if (t == .string) {
                            total += estimateTextTokens(t.string);
                            continue;
                        }
                    }
                    if (part.object.get("image_url") != null) {
                        total += fixed_image_tokens;
                        continue;
                    }
                }
                total += estimateValueTokens(part);
            }
            return total;
        },
        else => return estimateValueTokens(content),
    }
}

pub fn estimateMessageTokens(msg: std.json.Value) usize {
    if (msg != .object) return message_overhead_tokens + estimateValueTokens(msg);
    var total: usize = message_overhead_tokens;
    var it = msg.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        // extra (raw_output, response, etc.) NEVER travels to the API
        if (std.mem.eql(u8, key, "extra")) continue;
        if (std.mem.eql(u8, key, "content")) {
            total += estimateTextTokens(key);
            total += estimateContentTokens(entry.value_ptr.*);
        } else {
            total += estimateTextTokens(key);
            total += estimateValueTokens(entry.value_ptr.*);
        }
    }
    return total;
}

pub fn estimateMessagesTokens(messages: []const std.json.Value) usize {
    var total: usize = 0;
    for (messages) |msg| total += estimateMessageTokens(msg);
    return total;
}

/// Ratio entre lo que el proveedor contó y lo que estimamos. La estimación
/// mide en caracteres/4; cada proveedor cuenta distinto, así que se corrige
/// con la última medición real antes de decidir.
pub const Correction = struct {
    estimated: usize = 0,
    measured: usize = 0,

    pub fn active(self: Correction) bool {
        return self.estimated > 0 and self.measured > 0;
    }

    /// `tokens` estimados llevados a la escala del proveedor: si el proveedor
    /// contó el doble de lo que estimamos, la cola nueva pesará el doble.
    pub fn apply(self: Correction, tokens: usize) usize {
        if (!self.active()) return tokens;
        const scaled = @as(u128, tokens) * self.measured / self.estimated;
        return std.math.cast(usize, scaled) orelse std.math.maxInt(usize);
    }

    /// El camino inverso: `tokens` del proveedor llevados a la escala de la
    /// estimación. Los presupuestos de la regla (conservar 200K, conservar
    /// 20K) están en tokens del proveedor y el corte se camina en estimados.
    pub fn toEstimate(self: Correction, tokens: usize) usize {
        if (!self.active()) return tokens;
        const scaled = @as(u128, tokens) * self.estimated / self.measured;
        return std.math.cast(usize, scaled) orelse std.math.maxInt(usize);
    }
};

test "umbral: sin límite real conocido son 300K con cualquier modelo" {
    try std.testing.expectEqual(@as(usize, 300_000), thresholdFor(null));
    try std.testing.expectEqual(@as(usize, 300_000), thresholdFor(0));
}

test "umbral: un límite real de 375K o más también compacta en 300K" {
    try std.testing.expectEqual(@as(usize, 300_000), thresholdFor(1_000_000));
    try std.testing.expectEqual(@as(usize, 300_000), thresholdFor(2_000_000));
    try std.testing.expectEqual(@as(usize, 300_000), thresholdFor(500_000));
    try std.testing.expectEqual(@as(usize, 300_000), thresholdFor(375_000));
}

test "umbral: un límite real menor adelanta la compactación al 80%" {
    try std.testing.expectEqual(@as(usize, 240_000), thresholdFor(300_000));
    try std.testing.expectEqual(@as(usize, 200_000), thresholdFor(250_000));
    try std.testing.expectEqual(@as(usize, 209_680), thresholdFor(262_144));
    try std.testing.expectEqual(@as(usize, 160_000), thresholdFor(200_000));
    try std.testing.expectEqual(@as(usize, 102_400), thresholdFor(128_000));
    try std.testing.expectEqual(@as(usize, 25_600), thresholdFor(32_000));
}

test "umbral: un límite ridículo no da un umbral de cero" {
    try std.testing.expectEqual(@as(usize, 40), thresholdFor(50));
    try std.testing.expectEqual(@as(usize, 1), thresholdFor(1));
}

test "conservar: 20% del límite real acotado a un tercio del umbral" {
    // 1M con umbral 300K: min(200K, 100K) = 100K.
    try std.testing.expectEqual(@as(usize, 100_000), keepBudgetFor(1_000_000, 300_000));
    // 250K con umbral 200K: min(50K, 66.6K) = 50K.
    try std.testing.expectEqual(@as(usize, 50_000), keepBudgetFor(250_000, 200_000));
    // 128K con umbral 102.4K: min(25.6K, 34.1K) = 25.6K.
    try std.testing.expectEqual(@as(usize, 25_600), keepBudgetFor(128_000, 102_400));
}

test "conservar: sin límite real es un tercio del umbral (100K de 300K)" {
    try std.testing.expectEqual(@as(usize, 100_000), keepBudgetFor(null, 300_000));
    try std.testing.expectEqual(@as(usize, 100_000), keepBudgetFor(0, 300_000));
}

test "conservar: nunca por debajo del piso" {
    try std.testing.expectEqual(min_keep_tokens, keepBudgetFor(40_000, 32_000));
    try std.testing.expectEqual(min_keep_tokens, keepBudgetFor(0, 0));
}

test "corrección: lleva la estimación a la escala del proveedor" {
    const correction = Correction{ .estimated = 1000, .measured = 2000 };
    try std.testing.expect(correction.active());
    try std.testing.expectEqual(@as(usize, 2000), correction.apply(1000));
    const inactive = Correction{};
    try std.testing.expect(!inactive.active());
    try std.testing.expectEqual(@as(usize, 123), inactive.apply(123));
}

test "corrección: lleva tokens del proveedor a la escala de la estimación" {
    const correction = Correction{ .estimated = 1000, .measured = 2000 };
    try std.testing.expectEqual(@as(usize, 500), correction.toEstimate(1000));
    // Ida y vuelta: lo que se conserva vuelve a pesar lo mismo en el proveedor.
    try std.testing.expectEqual(@as(usize, 200_000), correction.apply(correction.toEstimate(200_000)));
    try std.testing.expectEqual(@as(usize, 123), (Correction{}).toEstimate(123));
}

test "estimación: texto y mensajes" {
    try std.testing.expectEqual(@as(usize, 0), estimateTextTokens(""));
    try std.testing.expectEqual(@as(usize, 1), estimateTextTokens("ab"));
    var filler: [100]u8 = undefined;
    @memset(&filler, 'x');
    try std.testing.expectEqual(@as(usize, 25), estimateTextTokens(&filler));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var extra: std.json.ObjectMap = .empty;
    var huge_output: [1000]u8 = undefined;
    @memset(&huge_output, 'o');
    try extra.put(a, "raw_output", .{ .string = &huge_output });

    var msg_with_extra: std.json.ObjectMap = .empty;
    try msg_with_extra.put(a, "role", .{ .string = "user" });
    try msg_with_extra.put(a, "content", .{ .string = "hello" });
    try msg_with_extra.put(a, "extra", .{ .object = extra });

    var msg_without_extra: std.json.ObjectMap = .empty;
    try msg_without_extra.put(a, "role", .{ .string = "user" });
    try msg_without_extra.put(a, "content", .{ .string = "hello" });

    // estimateMessageTokens ignores `extra`
    try std.testing.expectEqual(
        estimateMessageTokens(.{ .object = msg_without_extra }),
        estimateMessageTokens(.{ .object = msg_with_extra }),
    );
}
