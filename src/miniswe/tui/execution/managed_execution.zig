//! Delta de salida del modelo desde JSON codificado. TALLADO desde fx:
//! src/core/execution/managed_execution.zig (archivo fx completo: 2185
//! líneas). PLAN_CARCASA C5.
//!
//! Se conserva VERBATIM modelOutputDelta (fx:111-133): es lo único que
//! transcript/runtime.zig consume (decodifica el output_delta del stream).
//! Se talla el resto de fx (el runtime de ejecución gestionada de comandos):
//! arnés de fx que el cascarón no lleva; la ejecución vive en el arnés de
//! Thrifty.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn modelOutputDelta(
    alloc: Allocator,
    encoded: []const u8,
) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        alloc,
        encoded,
        .{},
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const output_delta = switch (object.get("output_delta") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    return try alloc.dupe(u8, output_delta);
}
