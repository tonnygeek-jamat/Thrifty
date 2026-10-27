//! Clon de minisweagent/models/utils/cache_control.py, con una desviación
//! deliberada: además del punto de cache al final de la conversación (lo que
//! hace el original), se marca también el final del system prompt del arnés.
//! Son 2 de los 4 puntos que admite Anthropic; el de la cabeza es el que
//! conserva el prefijo estable cuando la cola se reescribe.
const std = @import("std");
const Value = std.json.Value;
const serialize = @import("../serialize.zig");

pub const Mode = enum { default_end };

pub fn parseMode(s: ?[]const u8) error{InvalidCacheControlMode}!?Mode {
    const v = s orelse return null;
    if (std.mem.eql(u8, v, "default_end")) return .default_end;
    return error.InvalidCacheControlMode;
}

fn ephemeral(alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "type", .{ .string = "ephemeral" });
    return .{ .object = o };
}

fn clearCacheControl(alloc: std.mem.Allocator, entry: *Value) std.mem.Allocator.Error!void {
    if (entry.* == .object) {
        const content_ptr = entry.object.getPtr("content");
        if (content_ptr) |cp| {
            if (cp.* == .array and cp.array.items.len > 0) {
                if (cp.array.items[0] == .object) {
                    _ = cp.array.items[0].object.orderedRemove("cache_control");
                }
            }
        }
        _ = entry.object.orderedRemove("cache_control");
    }
    _ = alloc;
}

fn isSystemEntry(entry: Value) bool {
    if (entry != .object) return false;
    const role = entry.object.get("role") orelse return false;
    if (role != .string) return false;
    return std.mem.eql(u8, role.string, "system");
}

fn contentText(entry: Value) ?[]const u8 {
    const content = entry.object.get("content") orelse return null;
    if (content == .null) return null;
    if (content == .string) return content.string;
    if (content == .array and content.array.items.len == 1) {
        const first = content.array.items[0];
        if (first == .object) {
            if (first.object.get("text")) |t| {
                if (t == .string) return t.string;
            }
        }
    }
    return "";
}

fn setCacheControlOnEntry(alloc: std.mem.Allocator, entry: *Value) std.mem.Allocator.Error!void {
    if (entry.* != .object) return;
    const content = entry.object.get("content") orelse {
        try entry.object.put(alloc, "cache_control", try ephemeral(alloc));
        return;
    };
    if (content == .null) {
        try entry.object.put(alloc, "cache_control", try ephemeral(alloc));
        return;
    }
    if (content != .array) {
        var block: std.json.ObjectMap = .empty;
        try block.put(alloc, "type", .{ .string = "text" });
        try block.put(alloc, "text", .{ .string = try alloc.dupe(u8, contentText(entry.*) orelse "") });
        try block.put(alloc, "cache_control", try ephemeral(alloc));
        var arr = std.json.Array.init(alloc);
        try arr.append(.{ .object = block });
        try entry.object.put(alloc, "content", .{ .array = arr });
    } else {
        const cp = entry.object.getPtr("content").?;
        if (cp.array.items.len > 0 and cp.array.items[0] == .object) {
            try cp.array.items[0].object.put(alloc, "cache_control", try ephemeral(alloc));
        }
    }
    const role = entry.object.get("role");
    if (role != null and role.? == .string and std.mem.eql(u8, role.?.string, "tool")) {
        const cp = entry.object.getPtr("content").?;
        if (cp.array.items.len > 0 and cp.array.items[0] == .object) {
            _ = cp.array.items[0].object.orderedRemove("cache_control");
        }
        try entry.object.put(alloc, "cache_control", try ephemeral(alloc));
    }
}

pub fn setCacheControl(
    alloc: std.mem.Allocator,
    messages: []const Value,
    mode: ?Mode,
    last_n_messages_offset: u32,
) std.mem.Allocator.Error![]Value {
    _ = last_n_messages_offset; // deprecado sin efecto
    if (mode == null) {
        var out = try alloc.alloc(Value, messages.len);
        for (messages, 0..) |m, i| out[i] = m;
        return out;
    }
    var out: std.ArrayList(Value) = .empty;
    var i: usize = messages.len;
    while (i > 0) {
        i -= 1;
        var entry = try serialize.deepCopy(alloc, messages[i]);
        try clearCacheControl(alloc, &entry);
        if (i == messages.len - 1) {
            try setCacheControlOnEntry(alloc, &entry);
        }
        try out.append(alloc, entry);
    }
    // invertir (estaban en orden inverso)
    var a: usize = 0;
    var b: usize = out.items.len;
    while (a + 1 < b) {
        const tmp = out.items[a];
        out.items[a] = out.items[b - 1];
        out.items[b - 1] = tmp;
        a += 1;
        b -= 1;
    }
    // Cabeza: el system prompt del arnés es política estable. Marcar también
    // su final le da al proveedor un punto de cache que SOBREVIVE cuando la
    // cola se reescribe (poda de imágenes, compactación, /clear); con sólo el
    // punto de la cola, ese prefijo se vuelve a escribir entero. Anthropic
    // admite hasta 4 puntos por petición: aquí se usan 2. Si el system es el
    // único mensaje, la marca de cola ya lo cubre.
    if (out.items.len > 1 and isSystemEntry(out.items[0])) {
        try setCacheControlOnEntry(alloc, &out.items[0]);
    }
    return out.items;
}
