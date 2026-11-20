//! UTF-8 sin asserts para bytes que vienen de fuera (salida de comandos,
//! cortes de plantillas, texto del modelo).
//!
//! `std.unicode.utf8Decode` hace `assert` si el slice es más corto que la
//! secuencia que anuncia su primer byte (utf8Decode2/3/4): una salida que
//! termina a mitad de un carácter tumbaba el proceso. Todo lo de aquí valida
//! antes de mirar y nunca sale de `s`.
//!
//! Semántica de los bytes inválidos: la de Python
//! `bytes.decode("utf-8", errors="replace")`, que es lo que hace
//! mini-swe-agent con la salida de los comandos. Cada «subparte máxima»
//! inválida (Unicode §3.9) cuenta como UN carácter y se sustituye por U+FFFD.
const std = @import("std");
const Value = std.json.Value;

/// U+FFFD (REPLACEMENT CHARACTER) codificado.
pub const replacement = "\xEF\xBF\xBD";

/// Largo de la secuencia UTF-8 VÁLIDA que empieza en `s[i]` (1 para ASCII),
/// o null si ahí no empieza un carácter completo y bien formado: byte de
/// continuación suelto, secuencia truncada, overlong, surrogate o > U+10FFFF.
pub fn validSeqLen(s: []const u8, i: usize) ?u3 {
    const c = s[i];
    if (c < 0x80) return 1;
    const n = std.unicode.utf8ByteSequenceLength(c) catch return null;
    if (i + n > s.len) return null;
    if (!std.unicode.utf8ValidateSlice(s[i .. i + n])) return null;
    return n;
}

/// Largo de la subparte máxima inválida que empieza en `s[i]`: el byte
/// inicial más las continuaciones que todavía podían cerrar una secuencia
/// (con los rangos especiales del 2.º byte de E0, ED, F0 y F4). Los bytes
/// que nunca inician nada (80-C1, F5-FF) son una subparte de 1.
pub fn invalidRunLen(s: []const u8, i: usize) usize {
    var need: usize = 0;
    var lo: u8 = 0x80;
    var hi: u8 = 0xBF;
    switch (s[i]) {
        0xC2...0xDF => need = 1,
        0xE0 => {
            need = 2;
            lo = 0xA0;
        },
        0xE1...0xEC, 0xEE, 0xEF => need = 2,
        0xED => {
            need = 2;
            hi = 0x9F;
        },
        0xF0 => {
            need = 3;
            lo = 0x90;
        },
        0xF1...0xF3 => need = 3,
        0xF4 => {
            need = 3;
            hi = 0x8F;
        },
        else => return 1,
    }
    var j: usize = 1;
    while (j <= need and i + j < s.len) : (j += 1) {
        const b = s[i + j];
        const ok = if (j == 1) b >= lo and b <= hi else b >= 0x80 and b <= 0xBF;
        if (!ok) break;
    }
    return j;
}

/// Bytes del «carácter» que empieza en `s[i]`: la secuencia válida o, si no
/// lo es, su subparte inválida (que Python cuenta como un U+FFFD).
pub fn step(s: []const u8, i: usize) usize {
    if (validSeqLen(s, i)) |n| return n;
    return invalidRunLen(s, i);
}

/// Copia de `s` como UTF-8 válido: igual a `s` si ya lo era; si no, cada
/// subparte inválida pasa a U+FFFD (el `errors="replace"` de Python).
pub fn sanitizeDupe(alloc: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(s)) return try alloc.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, s.len + 8);
    var i: usize = 0;
    while (i < s.len) {
        if (validSeqLen(s, i)) |n| {
            try out.appendSlice(alloc, s[i .. i + n]);
            i += n;
        } else {
            try out.appendSlice(alloc, replacement);
            i += invalidRunLen(s, i);
        }
    }
    return try out.toOwnedSlice(alloc);
}

/// `len()` de Python sobre el texto decodificado con errors="replace".
pub fn countCodepoints(s: []const u8) usize {
    for (s) |b| {
        if (b >= 0x80) break;
    } else return s.len;
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (count += 1) i += step(s, i);
    return count;
}

/// Offset en bytes del carácter número `n` (o `s.len` si hay menos).
pub fn byteOffsetOfCodepoint(s: []const u8, n: usize) usize {
    var i: usize = 0;
    var k: usize = 0;
    while (k < n and i < s.len) : (k += 1) i += step(s, i);
    return @min(i, s.len);
}

/// Primera frontera de carácter en `idx` o después: salta los bytes de
/// continuación para que `s[result..]` no empiece a mitad de un carácter.
pub fn forwardBoundary(s: []const u8, idx: usize) usize {
    var i = idx;
    while (i < s.len and (s[i] & 0xC0) == 0x80) i += 1;
    return i;
}

/// Última frontera de carácter en `idx` o antes: `s[0..result]` no termina
/// a mitad de un carácter.
pub fn backwardBoundary(s: []const u8, idx: usize) usize {
    var i = @min(idx, s.len);
    while (i > 0 and i < s.len and (s[i] & 0xC0) == 0x80) i -= 1;
    return i;
}

pub fn sanitizeValue(alloc: std.mem.Allocator, value: *Value) anyerror!void {
    switch (value.*) {
        .string => |text| {
            const fixed = try sanitizeDupe(alloc, text);
            value.* = .{ .string = fixed };
        },
        .array => |*array| {
            for (array.items) |*item| try sanitizeValue(alloc, item);
        },
        .object => |*object| {
            var it = object.iterator();
            while (it.next()) |entry| try sanitizeValue(alloc, entry.value_ptr);
        },
        else => {},
    }
}

fn byteArrayText(alloc: std.mem.Allocator, value: *Value) ?[]u8 {
    if (value.* != .array or value.array.items.len == 0) return null;
    const bytes = alloc.alloc(u8, value.array.items.len) catch return null;
    for (value.array.items, 0..) |item, index| {
        if (item != .integer or item.integer < 0 or item.integer > 255) {
            alloc.free(bytes);
            return null;
        }
        bytes[index] = @intCast(item.integer);
    }
    const text = sanitizeDupe(alloc, bytes) catch {
        alloc.free(bytes);
        return null;
    };
    alloc.free(bytes);
    return text;
}

fn reviveField(alloc: std.mem.Allocator, object: *std.json.ObjectMap, key: []const u8) void {
    const value = object.getPtr(key) orelse return;
    if (byteArrayText(alloc, value)) |text| value.* = .{ .string = text };
}

/// Sesiones legacy: JSON.stringify de JavaScript convirtió textos UTF-8
/// inválidos en arreglos de bytes. Reviva sólo los campos que el protocolo
/// espera como texto; los usage/response numéricos quedan intactos.
pub fn reviveByteArrays(alloc: std.mem.Allocator, message: *Value) void {
    if (message.* != .object) return;
    reviveField(alloc, &message.object, "content");
    if (message.object.getPtr("content")) |content| {
        if (content.* == .array) {
            for (content.array.items) |*part| {
                if (part.* != .object) continue;
                reviveField(alloc, &part.object, "text");
            }
        }
    }
    const extra = message.object.getPtr("extra") orelse return;
    if (extra.* != .object) return;
    reviveField(alloc, &extra.object, "raw_output");
    reviveField(alloc, &extra.object, "raw_content");
}
