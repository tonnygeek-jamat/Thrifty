//! Razón de denegación de permiso desde el JSON del resultado. TALLADO
//! desde fx: src/core/tooling/tool_result_errors.zig (archivo fx completo:
//! 900 líneas). PLAN_CARCASA C5.
//!
//! Se conserva VERBATIM toolPermissionDenialReason (fx:289-321): es lo único
//! que transcript/runtime.zig consume. Se talla el resto de fx (serialización
//! de fallos de ejecución, clasificación automática): arnés de fx.

const std = @import("std");
const types = @import("../shared/types.zig");

pub fn toolPermissionDenialReason(output: []const u8) ?types.ToolPermissionDenialReason {
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, output, .{}) catch return null;
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |object| object,
        else => return null,
    };
    const error_value = switch (root.get("error") orelse return null) {
        .object => |object| object,
        else => return null,
    };
    const type_value = switch (error_value.get("type") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    const review_held = std.mem.eql(u8, type_value, "tool_review_held");
    if (!review_held and !std.mem.eql(u8, type_value, "tool_permission_denied")) return null;
    const reason_value = switch (error_value.get("reason") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    const reason = std.meta.stringToEnum(
        types.ToolPermissionDenialReason,
        reason_value,
    ) orelse return null;
    const review_reason = switch (reason) {
        .review_caution, .review_evidence_incomplete, .review_unavailable => true,
        .user_denied, .auto_denied, .policy_denied, .permission_required => false,
    };
    if (review_held != review_reason) return null;
    return reason;
}
