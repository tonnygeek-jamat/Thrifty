//! Texto del último error de un modelo HTTP, con memoria PROPIA.
//!
//! Antes los modelos guardaban `provider_error_text` (y el de auth y costo)
//! como un slice del allocator del query: la compactación pasaba una arena
//! temporal, la liberaba y el texto quedaba apuntando a memoria muerta. Y como
//! nunca se limpiaba, un 503 ya recuperado explicaba un SyntaxError de otro
//! turno. El Slot copia el texto en un buffer del propio modelo (que vive con
//! el modelo) y trunca sin error si no cabe, sin cortar un carácter UTF-8.
const std = @import("std");

pub fn Slot(comptime cap: usize) type {
    return struct {
        const Self = @This();

        buf: [cap]u8 = undefined,
        len: usize = 0,

        pub const capacity = cap;

        pub fn get(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
        }

        /// Copia `text`, truncado a la capacidad.
        pub fn set(self: *Self, text: []const u8) void {
            const t = prefixFit(text, cap);
            @memcpy(self.buf[0..t.len], t);
            self.len = t.len;
        }

        /// Formatea en el buffer; lo que no cabe se descarta.
        pub fn print(self: *Self, comptime fmt: []const u8, args: anytype) void {
            var w: std.Io.Writer = .fixed(&self.buf);
            w.print(fmt, args) catch {
                self.len = completeUtf8Len(self.buf[0..w.end]);
                return;
            };
            self.len = w.end;
        }

        /// `prefix ++ body ++ suffix`, recortando SOLO el cuerpo para que el
        /// sufijo (la pista de la clave) quepa entero.
        pub fn setWithSuffix(self: *Self, prefix: []const u8, body: []const u8, suffix: []const u8) void {
            const fixed_len = prefix.len + suffix.len;
            if (fixed_len >= cap) return self.set(prefix);
            const b = prefixFit(body, cap - fixed_len);
            @memcpy(self.buf[0..prefix.len], prefix);
            @memcpy(self.buf[prefix.len..][0..b.len], b);
            @memcpy(self.buf[prefix.len + b.len ..][0..suffix.len], suffix);
            self.len = prefix.len + b.len + suffix.len;
        }
    };
}

/// Prefijo de `text` de a lo sumo `max` bytes sin partir un carácter UTF-8.
fn prefixFit(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// Largo de `s` sin la secuencia UTF-8 incompleta del final (un corte por
/// falta de espacio puede dejar medio carácter).
fn completeUtf8Len(s: []const u8) usize {
    var i = s.len;
    var back: usize = 0;
    while (i > 0 and back < 4) {
        i -= 1;
        back += 1;
        const b = s[i];
        if ((b & 0xC0) == 0x80) continue;
        const need = std.unicode.utf8ByteSequenceLength(b) catch return i;
        return if (need > back) i else s.len;
    }
    return s.len;
}

test "Slot: set, print y truncado sin partir UTF-8" {
    var s: Slot(8) = .{};
    try std.testing.expectEqualStrings("", s.get());
    s.set("hola");
    try std.testing.expectEqualStrings("hola", s.get());
    s.print("HTTP {d}: {s}", .{ 503, "x" });
    try std.testing.expectEqualStrings("HTTP 503", s.get());
    s.print("{s}", .{"abcdefgñ"});
    try std.testing.expectEqualStrings("abcdefg", s.get());
    s.clear();
    try std.testing.expectEqualStrings("", s.get());
    var t: Slot(12) = .{};
    t.setWithSuffix("A: ", "cuerpo-largo", ".!");
    try std.testing.expectEqualStrings("A: cuerpo-.!", t.get());
}
