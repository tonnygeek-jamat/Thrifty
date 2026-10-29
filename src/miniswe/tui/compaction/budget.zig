//! Presupuesto de compactación: CUÁNDO compactar y CUÁNTO conservar.
//!
//! La decisión es explícita en tokens, no un porcentaje suelto de la ventana
//! (TOKEN_SAVING_NOTES de fx, plan item 5): un modelo de 1M no debe esperar a
//! 800K para recortar. La regla es
//!
//!     compactar_en = min(tope_del_escalón, 80% de la ventana)
//!
//! con tope 400K para ventanas de 1M o más y 200K para el resto. Así:
//!
//!     1M   -> 400K      300K -> 200K      250K -> 200K
//!     200K -> 160K      128K -> 102K
//!
//! Sin ventana conocida no hay umbral y no se compacta: el statusline sigue
//! publicando sólo lo usado, sin denominador inventado.
const std = @import("std");

/// Ventana a partir de la cual aplica el tope grande.
pub const big_window_tokens: usize = 1_000_000;
/// Tope de compactación para ventanas de 1M o más.
pub const big_threshold_tokens: usize = 400_000;
/// Tope de compactación para el resto de ventanas.
pub const small_threshold_tokens: usize = 200_000;
/// Compartir de la ventana para modelos cuyo 80% es menor que el tope.
pub const window_percent: usize = 80;
/// Por debajo de esto la ventana es demasiado chica para compactar con sentido.
pub const min_threshold_tokens: usize = 32_000;
/// Piso de lo que se conserva intacto tras compactar.
pub const min_keep_tokens: usize = 8_000;
/// Presupuesto de entrada del turno de resumen (lo que se le manda al modelo).
pub const default_summary_input_tokens: usize = 30_000;

/// Token en el que arranca la compactación automática, o null si no aplica.
pub fn thresholdFor(context_window: ?usize) ?usize {
    const window = context_window orelse return null;
    if (window == 0) return null;
    const cap: usize = if (window >= big_window_tokens)
        big_threshold_tokens
    else
        small_threshold_tokens;
    const percent_limit = window / 100 * window_percent;
    const threshold = @min(cap, percent_limit);
    if (threshold < min_threshold_tokens) return null;
    return threshold;
}

/// Tokens que se conservan literales después de compactar: 20% de la ventana,
/// y nunca más de la mitad del punto de compactación (fx: `after_percent` 20
/// acotado por `threshold / 2`). Compactar profundo de una vez evita romper el
/// cache del proveedor cada pocos turnos.
pub fn keepBudgetFor(context_window: usize, threshold: usize) usize {
    if (context_window == 0) return min_keep_tokens;
    const twenty = context_window / 5;
    const half = threshold / 2;
    return @max(@min(twenty, half), min_keep_tokens);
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
};

test "umbral: 1M compacta en 400K (no en el 80% de la ventana)" {
    try std.testing.expectEqual(@as(?usize, 400_000), thresholdFor(1_000_000));
    try std.testing.expectEqual(@as(?usize, 400_000), thresholdFor(2_000_000));
}

test "umbral: ventanas medianas compactan en 200K" {
    try std.testing.expectEqual(@as(?usize, 200_000), thresholdFor(300_000));
    try std.testing.expectEqual(@as(?usize, 200_000), thresholdFor(250_000));
    try std.testing.expectEqual(@as(?usize, 200_000), thresholdFor(262_144));
}

test "umbral: ventanas chicas usan el 80% de su ventana" {
    try std.testing.expectEqual(@as(?usize, 160_000), thresholdFor(200_000));
    try std.testing.expectEqual(@as(?usize, 102_400), thresholdFor(128_000));
}

test "umbral: sin ventana o ventana ridícula no compacta" {
    try std.testing.expectEqual(@as(?usize, null), thresholdFor(null));
    try std.testing.expectEqual(@as(?usize, null), thresholdFor(0));
    try std.testing.expectEqual(@as(?usize, null), thresholdFor(32_000));
    try std.testing.expectEqual(@as(?usize, null), thresholdFor(1_000));
}

test "conservar: 20% de la ventana acotado a la mitad del umbral" {
    // 1M: min(200K, 200K) = 200K.
    try std.testing.expectEqual(@as(usize, 200_000), keepBudgetFor(1_000_000, 400_000));
    // 250K: min(50K, 100K) = 50K.
    try std.testing.expectEqual(@as(usize, 50_000), keepBudgetFor(250_000, 200_000));
    // 128K: min(25.6K, 51.2K) = 25.6K.
    try std.testing.expectEqual(@as(usize, 25_600), keepBudgetFor(128_000, 102_400));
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
