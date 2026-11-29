//! Clasificador y buffer de respuestas CSI de medición de grilla (`resize_grid_query`)
//! y estado incremental de `XTVERSION` tardío.
const std = @import("std");

/// Ver ThriftyApp.late_xtversion.
pub const LateXtversion = struct {
    state: enum { none, saw_esc_p, saw_gt, in_reply, in_reply_esc } = .none,
    name: [64]u8 = undefined,
    name_len: usize = 0,
    held: usize = 0,
};

/// Respuesta a `resize_grid_query`: `CSI R ; 1 R` y `CSI R ; C R` seguidas
/// (la misma fila R: la última de la grilla; C: su última columna). Lo que
/// no encaja sigue a la entrada normal.
pub const GridReply = struct {
    active: bool = false,
    deadline_ms: i64 = 0,
    /// Pasó el plazo: la respuesta que llegue se traga, ya no mide.
    late: bool = false,
    buf: [40]u8 = undefined,
    len: usize = 0,

    pub const Size = struct { rows: u16, cols: u16 };
    pub const Result = union(enum) {
        pending,
        done: Size,
        /// Bytes que no eran la respuesta (memoria de `out`).
        forward: []const u8,
    };

    pub fn feed(self: *GridReply, byte: u8, out: []u8) Result {
        if (self.len == self.buf.len) return self.flush(out, byte);
        self.buf[self.len] = byte;
        self.len += 1;
        return switch (classifyGridReply(self.buf[0..self.len])) {
            .prefix => .pending,
            .complete => |size| blk: {
                self.active = false;
                self.len = 0;
                break :blk .{ .done = size };
            },
            .invalid => self.forwardInvalid(out),
        };
    }

    /// Lo retenido no era la respuesta: sale, salvo el sufijo más largo que
    /// todavía puede empezarla (ronda 5). Un Esc del usuario seguido de la
    /// respuesta llega como «ESC ESC [ …»: soltar los dos ESC partía la
    /// respuesta y el decoder leía el Esc y la respuesta como UNA tecla
    /// (el Esc se perdía y el caret nunca se medía).
    pub fn forwardInvalid(self: *GridReply, out: []u8) Result {
        var keep_from: usize = self.len;
        var k: usize = 1;
        while (k < self.len) : (k += 1) {
            if (classifyGridReply(self.buf[k..self.len]) == .prefix) {
                keep_from = k;
                break;
            }
        }
        const n = @min(keep_from, out.len);
        @memcpy(out[0..n], self.buf[0..n]);
        const rest = self.len - keep_from;
        std.mem.copyForwards(u8, self.buf[0..rest], self.buf[keep_from..self.len]);
        self.len = rest;
        return .{ .forward = out[0..n] };
    }

    /// Solo ESC retenidos (uno, a lo más dos): ver ThriftyApp.takeHeldEscapes.
    pub fn holdsOnlyEscapes(self: *const GridReply) bool {
        if (self.len == 0) return false;
        for (self.buf[0..self.len]) |b| if (b != 0x1b) return false;
        return true;
    }

    /// Suelta lo retenido (y `extra`) como entrada; sigue esperando.
    pub fn flush(self: *GridReply, out: []u8, extra: ?u8) Result {
        var n: usize = @min(self.len, out.len);
        @memcpy(out[0..n], self.buf[0..n]);
        if (extra) |b| {
            if (n < out.len) {
                out[n] = b;
                n += 1;
            }
        }
        self.len = 0;
        return .{ .forward = out[0..n] };
    }

    /// Vence sin respuesta: devuelve lo retenido (el que llama decide: un
    /// ESC solo es del usuario, un trozo de CPR es de la respuesta).
    pub fn expire(self: *GridReply, out: []u8) []const u8 {
        self.active = false;
        return switch (self.flush(out, null)) {
            .forward => |f| f,
            else => &.{},
        };
    }
};

pub const GridClass = union(enum) { prefix, complete: GridReply.Size, invalid };

/// `bytes` es (el principio de) `ESC [ R ; 1 R ESC [ R ; C R`.
pub fn classifyGridReply(bytes: []const u8) GridClass {
    var i: usize = 0;
    var first_row: ?u32 = null;
    var reply: usize = 0;
    while (reply < 2) : (reply += 1) {
        if (i == bytes.len) return .prefix;
        if (bytes[i] != 0x1b) return .invalid;
        i += 1;
        if (i == bytes.len) return .prefix;
        if (bytes[i] != '[') return .invalid;
        i += 1;
        const row_start = i;
        while (i < bytes.len and std.ascii.isDigit(bytes[i])) i += 1;
        if (i == bytes.len) return .prefix;
        if (i == row_start or bytes[i] != ';') return .invalid;
        const row = std.fmt.parseUnsigned(u32, bytes[row_start..i], 10) catch return .invalid;
        i += 1;
        const col_start = i;
        while (i < bytes.len and std.ascii.isDigit(bytes[i])) i += 1;
        if (i == bytes.len) return .prefix;
        if (i == col_start or bytes[i] != 'R') return .invalid;
        const col = std.fmt.parseUnsigned(u32, bytes[col_start..i], 10) catch return .invalid;
        i += 1;
        if (reply == 0) {
            if (col != 1 or row == 0) return .invalid;
            first_row = row;
        } else {
            if (row != first_row.? or col == 0 or row > std.math.maxInt(u16) or col > std.math.maxInt(u16)) return .invalid;
            if (i != bytes.len) return .invalid;
            return .{ .complete = .{ .rows = @intCast(row), .cols = @intCast(col) } };
        }
    }
    return .invalid;
}

test "grid_reply: reconoce prefijos, respuestas completas y descarta ruido" {
    switch (classifyGridReply("\x1b[24;1R\x1b[24;80R")) {
        .complete => |sz| {
            try std.testing.expectEqual(@as(u16, 24), sz.rows);
            try std.testing.expectEqual(@as(u16, 80), sz.cols);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(classifyGridReply("\x1b[24;1R\x1b[24;") == .prefix);
    try std.testing.expect(classifyGridReply("hola") == .invalid);
}
