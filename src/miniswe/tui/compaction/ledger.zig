//! Handles del historial compactado (ledger de fx).
//!
//! Cada mensaje de usuario recibe un handle `M1, M2, ...` y cada tool call un
//! `T1, T2, ...`. El turno de resumen ve la transcripción CON handles, así que
//! puede escribir "se corrigió T7 tras M3" y una lectura posterior puede
//! comprobar que T7 y M3 existieron de verdad (`lint.zig`).
//!
//! Los handles son posicionales y estables dentro de una pasada de
//! compactación: se numeran en orden de aparición sobre el tramo resumido.
const std = @import("std");
const slice = @import("slice.zig");
const utf8safe = @import("../../utf8safe.zig");

pub const Kind = enum {
    /// Mensaje del usuario: abre un turno.
    turn,
    /// Respuesta de texto del assistant (evidencia final, literal).
    reply,
    /// Tool call del assistant.
    call,
    /// Resultado de herramienta.
    result,
};

pub const Entry = struct {
    /// "M3", "T7"; vacío para las entradas sin handle.
    handle: []const u8 = "",
    kind: Kind,
    /// Línea ya recortada, sin el handle ni el prefijo de rol.
    text: []const u8,
};

pub const Ledger = struct {
    entries: []Entry = &.{},
    turns: usize = 0,
    calls: usize = 0,

    pub fn empty() Ledger {
        return .{};
    }

    /// ¿Existe este handle en el tramo? Compara sin distinguir mayúsculas.
    pub fn has(self: Ledger, handle: []const u8) bool {
        for (self.entries) |entry| {
            if (entry.handle.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(entry.handle, handle)) return true;
        }
        return false;
    }
};

pub const BuildOptions = struct {
    user_chars: usize = 400,
    assistant_chars: usize = 600,
    call_chars: usize = 120,
    result_chars: usize = 200,
};

fn flattenClip(alloc: std.mem.Allocator, text: []const u8, limit: usize) ![]const u8 {
    const slice_len = utf8safe.backwardBoundary(text, @min(text.len, limit));
    var out = try alloc.alloc(u8, slice_len);
    for (text[0..slice_len], 0..) |c, i| {
        out[i] = if (c == '\n' or c == '\r') ' ' else c;
    }
    return out;
}

/// Construye el ledger del tramo que se va a resumir.
pub fn build(
    alloc: std.mem.Allocator,
    messages: []const std.json.Value,
    options: BuildOptions,
) !Ledger {
    var entries: std.ArrayList(Entry) = .empty;
    errdefer entries.deinit(alloc);
    var turns: usize = 0;
    var calls: usize = 0;

    for (messages) |msg| {
        switch (slice.roleOf(msg)) {
            .user => {
                const text = try slice.collectContentText(alloc, msg);
                defer alloc.free(text);
                if (text.len == 0) continue;
                turns += 1;
                const clipped = try flattenClip(alloc, text, options.user_chars);
                defer alloc.free(clipped);
                try entries.append(alloc, .{
                    .handle = try std.fmt.allocPrint(alloc, "M{d}", .{turns}),
                    .kind = .turn,
                    .text = try std.fmt.allocPrint(alloc, "U: {s}{s}", .{
                        clipped,
                        if (clipped.len < text.len) "…" else "",
                    }),
                });
            },
            .assistant => {
                const text = try slice.collectContentText(alloc, msg);
                defer alloc.free(text);
                if (text.len > 0) {
                    const clipped = try flattenClip(alloc, text, options.assistant_chars);
                    defer alloc.free(clipped);
                    try entries.append(alloc, .{
                        .kind = .reply,
                        .text = try std.fmt.allocPrint(alloc, "A: {s}{s}", .{
                            clipped,
                            if (clipped.len < text.len) "…" else "",
                        }),
                    });
                }
                const calls_value = if (msg == .object) msg.object.get("tool_calls") else null;
                if (calls_value) |cv| {
                    if (cv == .array) {
                        for (cv.array.items) |call| {
                            if (call != .object) continue;
                            const fn_obj = call.object.get("function") orelse continue;
                            if (fn_obj != .object) continue;
                            const name = fn_obj.object.get("name") orelse continue;
                            if (name != .string) continue;
                            var args_text: []const u8 = "";
                            var free_args = false;
                            if (fn_obj.object.get("arguments")) |args| {
                                if (args == .string) {
                                    args_text = try flattenClip(alloc, args.string, options.call_chars);
                                    free_args = true;
                                }
                            }
                            defer if (free_args) alloc.free(args_text);
                            calls += 1;
                            try entries.append(alloc, .{
                                .handle = try std.fmt.allocPrint(alloc, "T{d}", .{calls}),
                                .kind = .call,
                                .text = try std.fmt.allocPrint(alloc, "{s} {s}", .{ name.string, args_text }),
                            });
                        }
                    }
                }
                const resp_output = if (msg == .object) msg.object.get("output") else null;
                if (resp_output) |ro| {
                    if (ro == .array) {
                        for (ro.array.items) |item| {
                            if (item != .object) continue;
                            const kind = item.object.get("type") orelse continue;
                            if (kind != .string or !std.mem.eql(u8, kind.string, "function_call")) continue;
                            const name = item.object.get("name") orelse continue;
                            if (name != .string) continue;
                            var args_text: []const u8 = "";
                            var free_args = false;
                            if (item.object.get("arguments")) |args| {
                                if (args == .string) {
                                    args_text = try flattenClip(alloc, args.string, options.call_chars);
                                    free_args = true;
                                }
                            }
                            defer if (free_args) alloc.free(args_text);
                            calls += 1;
                            try entries.append(alloc, .{
                                .handle = try std.fmt.allocPrint(alloc, "T{d}", .{calls}),
                                .kind = .call,
                                .text = try std.fmt.allocPrint(alloc, "{s} {s}", .{ name.string, args_text }),
                            });
                        }
                    }
                }
            },
            .tool => {
                const text = try slice.collectContentText(alloc, msg);
                defer alloc.free(text);
                if (text.len == 0) continue;
                const clipped = try flattenClip(alloc, text, options.result_chars);
                defer alloc.free(clipped);
                try entries.append(alloc, .{
                    .kind = .result,
                    .text = try std.fmt.allocPrint(alloc, "-> {s}{s}", .{
                        clipped,
                        if (clipped.len < text.len) "…" else "",
                    }),
                });
            },
            .other => {},
        }
    }
    return Ledger{ .entries = try entries.toOwnedSlice(alloc), .turns = turns, .calls = calls };
}

fn message(alloc: std.mem.Allocator, role: []const u8, content: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "role", .{ .string = role });
    try obj.put(alloc, "content", .{ .string = content });
    return .{ .object = obj };
}

test "ledger: numera turnos y tool calls por separado" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var function: std.json.ObjectMap = .empty;
    try function.put(a, "name", .{ .string = "bash" });
    try function.put(a, "arguments", .{ .string = "{\"command\":\"ls\"}" });
    var call: std.json.ObjectMap = .empty;
    try call.put(a, "id", .{ .string = "c1" });
    try call.put(a, "function", .{ .object = function });
    var calls = std.json.Array.init(a);
    try calls.append(.{ .object = call });
    var assistant: std.json.ObjectMap = .empty;
    try assistant.put(a, "role", .{ .string = "assistant" });
    try assistant.put(a, "content", .{ .string = "" });
    try assistant.put(a, "tool_calls", .{ .array = calls });

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "primera"));
    try items.append(a, .{ .object = assistant });
    try items.append(a, try message(a, "tool", "salida"));
    try items.append(a, try message(a, "user", "segunda"));

    const ledger = try build(a, items.items, .{});
    try std.testing.expectEqual(@as(usize, 2), ledger.turns);
    try std.testing.expectEqual(@as(usize, 1), ledger.calls);
    try std.testing.expect(ledger.has("M1"));
    try std.testing.expect(ledger.has("M2"));
    try std.testing.expect(ledger.has("T1"));
    try std.testing.expect(ledger.has("m1")); // sin distinguir mayúsculas
    try std.testing.expect(!ledger.has("T9"));
    try std.testing.expectEqual(@as(usize, 4), ledger.entries.len);
}

test "ledger: el turno conserva el texto del usuario recortado" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "arregla el footer"));
    const ledger = try build(a, items.items, .{});
    try std.testing.expectEqualStrings("M1", ledger.entries[0].handle);
    try std.testing.expect(std.mem.indexOf(u8, ledger.entries[0].text, "arregla el footer") != null);
}

test "ledger: aplana saltos de línea para que cada entrada sea una sola línea" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var items: std.ArrayList(std.json.Value) = .empty;
    try items.append(a, try message(a, "user", "linea 1\nlinea 2\r\nlinea 3"));
    const ledger = try build(a, items.items, .{});
    try std.testing.expectEqual(@as(usize, 1), ledger.turns);
    try std.testing.expect(std.mem.indexOfScalar(u8, ledger.entries[0].text, '\n') == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, ledger.entries[0].text, '\r') == null);
    try std.testing.expect(std.mem.indexOf(u8, ledger.entries[0].text, "linea 1 linea 2  linea 3") != null);
}
