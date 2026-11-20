//! Estado de compactación de una sesión.
//!
//! La transcripción VISIBLE nunca se toca: se guarda el resumen y el índice
//! del primer mensaje que sigue enviándose, y la vista de consulta se arma en
//! `view.zig`. Así `/resume` y la re-compactación siguen teniendo el historial
//! completo y el usuario conserva su scrollback.
const std = @import("std");
const budget = @import("budget.zig");

pub const State = struct {
    /// Resumen vigente (dueño: el allocator con el que se fijó).
    summary: []u8 = &.{},
    owned: bool = false,
    /// Primer mensaje del historial que se sigue enviando literal.
    first_kept: usize = 0,
    /// Cuántos mensajes tenía el historial al compactar. Lo medido ANTES de
    /// este punto describe una petición que ya no se envía, así que no sirve
    /// como señal de ocupación.
    messages_at_compaction: usize = 0,
    /// Cuántas veces se compactó en esta sesión.
    generations: u32 = 0,
    /// Tokens estimados antes y después de la última compactación.
    tokens_before: u64 = 0,
    tokens_after: u64 = 0,
    /// Ledger renderizado de la última compactación (handles M/T): la
    /// evidencia auditable de qué se resumió.
    records: []u8 = &.{},
    records_owned: bool = false,
    /// Ratio proveedor/estimación medido justo antes de compactar. Lo medido
    /// antes del corte ya no describe lo que se envía, pero el ratio sí sigue
    /// valiendo: con él la ocupación tras compactar se publica en tokens del
    /// proveedor hasta que llegue la primera medición nueva.
    scale: budget.Correction = .{},

    pub fn active(self: State) bool {
        return self.owned and self.summary.len > 0 and self.first_kept > 0;
    }

    pub fn deinit(self: *State, alloc: std.mem.Allocator) void {
        if (self.owned and self.summary.len > 0) alloc.free(self.summary);
        if (self.records_owned and self.records.len > 0) alloc.free(self.records);
        self.* = .{};
    }

    /// Guarda la evidencia auditable de la pasada (texto del ledger).
    pub fn setRecords(self: *State, alloc: std.mem.Allocator, text: []const u8) !void {
        const copy = try alloc.dupe(u8, text);
        if (self.records_owned and self.records.len > 0) alloc.free(self.records);
        self.records = copy;
        self.records_owned = true;
    }

    /// Fija un resumen nuevo. `summary_text` se copia: el llamador conserva
    /// la propiedad de su buffer (puede venir de una arena del query).
    pub fn set(
        self: *State,
        alloc: std.mem.Allocator,
        summary_text: []const u8,
        first_kept: usize,
        tokens_before: u64,
        tokens_after: u64,
        messages_at_compaction: usize,
    ) !void {
        const copy = try alloc.dupe(u8, summary_text);
        if (self.owned and self.summary.len > 0) alloc.free(self.summary);
        self.summary = copy;
        self.owned = true;
        self.first_kept = first_kept;
        self.messages_at_compaction = messages_at_compaction;
        self.generations += 1;
        self.tokens_before = tokens_before;
        self.tokens_after = tokens_after;
    }

    /// Un `/clear` o un cambio de sesión reinician el estado.
    pub fn reset(self: *State, alloc: std.mem.Allocator) void {
        self.deinit(alloc);
    }
};

test "estado: inactivo hasta fijar un resumen con corte válido" {
    var state = State{};
    const alloc = std.testing.allocator;
    try std.testing.expect(!state.active());

    try state.set(alloc, "resumen", 3, 1000, 400, 9);
    defer state.deinit(alloc);
    try std.testing.expect(state.active());
    try std.testing.expectEqual(@as(u32, 1), state.generations);
    try std.testing.expectEqualStrings("resumen", state.summary);
    try std.testing.expectEqual(@as(usize, 3), state.first_kept);
    try std.testing.expectEqual(@as(usize, 9), state.messages_at_compaction);
}

test "estado: fijar de nuevo reemplaza el resumen y suma generaciones" {
    const alloc = std.testing.allocator;
    var state = State{};
    try state.set(alloc, "uno", 2, 100, 40, 5);
    try state.set(alloc, "dos", 4, 200, 50, 7);
    defer state.deinit(alloc);
    try std.testing.expectEqualStrings("dos", state.summary);
    try std.testing.expectEqual(@as(u32, 2), state.generations);
    try std.testing.expectEqual(@as(usize, 4), state.first_kept);
    try std.testing.expectEqual(@as(usize, 7), state.messages_at_compaction);
}

test "estado: reset lo devuelve a inactivo" {
    const alloc = std.testing.allocator;
    var state = State{};
    try state.set(alloc, "resumen", 2, 100, 40, 6);
    state.reset(alloc);
    try std.testing.expect(!state.active());
    try std.testing.expectEqual(@as(u32, 0), state.generations);
}
