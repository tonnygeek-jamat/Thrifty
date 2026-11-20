//! Verificación del resumen contra el ledger (lint de fx).
//!
//! El modelo escribe el resumen citando handles (`T7`, `M3`). Aquí se
//! comprueban SOLO los handles: si el resumen cita uno que no existe en el
//! tramo resumido, se marca. No se intenta validar la prosa — marcar lo que
//! no se puede confirmar es más útil que fingir que todo cuadra.
const std = @import("std");
const ledger_mod = @import("ledger.zig");

pub const Verdict = struct {
    /// Handles citados que no existen en el ledger, en orden de aparición.
    dangling: []const []const u8 = &.{},
    /// Handles válidos citados.
    confirmed: usize = 0,

    pub fn ok(self: Verdict) bool {
        return self.dangling.len == 0;
    }
};

fn isWordChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// Recolecta los handles `M<dígitos>` / `T<dígitos>` citados en el texto.
/// Un handle debe aparecer como palabra: `MAX3` no cuenta como `M3`.
pub fn citedHandles(alloc: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |h| alloc.free(h);
        out.deinit(alloc);
    }
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        const is_prefix = byte == 'M' or byte == 'T' or byte == 'm' or byte == 't';
        if (!is_prefix) {
            index += 1;
            continue;
        }
        // Frontera izquierda: no puede venir pegado a otra letra/número/_.
        const left_ok = index == 0 or !isWordChar(text[index - 1]);
        if (!left_ok) {
            index += 1;
            continue;
        }
        var end = index + 1;
        while (end < text.len and text[end] >= '0' and text[end] <= '9') end += 1;
        const digits = text[index + 1 .. end];
        if (digits.len == 0) {
            index += 1;
            continue;
        }
        // Frontera derecha: no puede seguir letra, número ni '_' (`M3a`, `M3_foo`).
        const right_ok = end >= text.len or !isWordChar(text[end]);
        if (right_ok) {
            const handle = try std.fmt.allocPrint(alloc, "{c}{s}", .{
                std.ascii.toUpper(byte),
                digits,
            });
            errdefer alloc.free(handle);
            var seen = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing, handle)) {
                    seen = true;
                    break;
                }
            }
            if (seen) {
                alloc.free(handle);
            } else {
                try out.append(alloc, handle);
            }
        }
        index = end;
    }
    return out.toOwnedSlice(alloc);
}

pub fn check(
    alloc: std.mem.Allocator,
    summary_text: []const u8,
    ledger: ledger_mod.Ledger,
) !Verdict {
    const cited = try citedHandles(alloc, summary_text);
    var dangling: std.ArrayList([]const u8) = .empty;
    errdefer dangling.deinit(alloc);
    var confirmed: usize = 0;
    for (cited) |handle| {
        if (ledger.has(handle)) {
            confirmed += 1;
        } else {
            try dangling.append(alloc, handle);
        }
    }
    return Verdict{ .dangling = try dangling.toOwnedSlice(alloc), .confirmed = confirmed };
}

/// Añade la nota de verificación al resumen. Sin handles colgantes devuelve
/// el resumen tal cual: un resumen limpio no se ensucia.
pub fn annotate(
    alloc: std.mem.Allocator,
    summary_text: []const u8,
    verdict: Verdict,
) ![]const u8 {
    if (verdict.ok()) return summary_text;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, summary_text);
    try out.appendSlice(alloc, "\n\n## Nota de verificación\nHandles citados que no existen en el tramo resumido: ");
    for (verdict.dangling, 0..) |handle, index| {
        if (index > 0) try out.appendSlice(alloc, ", ");
        try out.appendSlice(alloc, handle);
    }
    try out.appendSlice(alloc, "\n");
    return out.toOwnedSlice(alloc);
}

test "lint: separa handles válidos de colgantes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const entries = [_]ledger_mod.Entry{
        .{ .handle = "M1", .kind = .turn, .text = "U: hola" },
        .{ .handle = "T2", .kind = .call, .text = "bash ls" },
    };
    const ledger = ledger_mod.Ledger{ .entries = @constCast(&entries), .turns = 1, .calls = 1 };
    const verdict = try check(a, "se arregló T2 tras M1, y M9 no existe", ledger);
    try std.testing.expectEqual(@as(usize, 2), verdict.confirmed);
    try std.testing.expectEqual(@as(usize, 1), verdict.dangling.len);
    try std.testing.expectEqualStrings("M9", verdict.dangling[0]);
}

test "lint: no inventa handles en palabras que los contienen" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cited = try citedHandles(a, "MAX3 y M3a y tm5 no son handles; M3 sí");
    try std.testing.expectEqual(@as(usize, 1), cited.len);
    try std.testing.expectEqualStrings("M3", cited[0]);
}

test "lint: un resumen limpio no se anota" {
    const verdict = Verdict{};
    try std.testing.expectEqualStrings("resumen", try annotate(std.testing.allocator, "resumen", verdict));
}

test "lint: la nota lista los handles colgantes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const verdict = Verdict{ .dangling = @constCast(&[_][]const u8{ "M9", "T4" }) };
    const annotated = try annotate(a, "resumen", verdict);
    try std.testing.expect(std.mem.indexOf(u8, annotated, "M9, T4") != null);
    try std.testing.expect(std.mem.indexOf(u8, annotated, "Nota de verificación") != null);
}
