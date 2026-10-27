//! Helpers de mensajes {role, content, extra} (los dicts de mensaje de mini-swe-agent).
const std = @import("std");
const Value = std.json.Value;

pub fn make(alloc: std.mem.Allocator, role: []const u8, content: []const u8, extra: ?Value) std.mem.Allocator.Error!Value {
    var m: std.json.ObjectMap = .empty;
    try m.put(alloc, "role", .{ .string = try alloc.dupe(u8, role) });
    try m.put(alloc, "content", .{ .string = try alloc.dupe(u8, content) });
    if (extra) |x| try m.put(alloc, "extra", try @import("serialize.zig").deepCopy(alloc, x));
    return .{ .object = m };
}

pub fn roleOf(m: Value) []const u8 {
    if (m == .object) {
        if (m.object.get("role")) |r| {
            if (r == .string) return r.string;
        }
    }
    return "";
}

pub fn contentOf(m: Value) Value {
    if (m == .object) {
        return m.object.get("content") orelse .{ .null = {} };
    }
    return .{ .null = {} };
}

pub fn extraOf(m: Value) ?Value {
    if (m == .object) return m.object.get("extra");
    return null;
}

pub fn actionsOf(m: Value) []const Value {
    const extra = extraOf(m) orelse return &[_]Value{};
    if (extra != .object) return &[_]Value{};
    const actions = extra.object.get("actions") orelse return &[_]Value{};
    if (actions != .array) return &[_]Value{};
    return actions.array.items;
}

pub fn isExit(m: Value) bool {
    return std.mem.eql(u8, roleOf(m), "exit");
}
