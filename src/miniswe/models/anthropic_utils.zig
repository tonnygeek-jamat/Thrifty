//! Clon de minisweagent/models/utils/anthropic_utils.py.
const std = @import("std");
const Value = std.json.Value;
const serialize = @import("../serialize.zig");

fn blockType(block: Value) []const u8 {
    if (block == .object) {
        if (block.object.get("type")) |t| {
            if (t == .string) return t.string;
        }
    }
    return "";
}

fn isThinking(block: Value) bool {
    return std.mem.eql(u8, blockType(block), "thinking") or std.mem.eql(u8, blockType(block), "redacted_thinking");
}

pub fn reorderAnthropicThinkingBlocks(alloc: std.mem.Allocator, messages: []const Value) std.mem.Allocator.Error![]Value {
    var out = try alloc.alloc(Value, messages.len);
    for (messages, 0..) |m, i| {
        var copy = try serialize.deepCopy(alloc, m);
        if (copy == .object) {
            const role = copy.object.get("role");
            if (role != null and role.? == .string and std.mem.eql(u8, role.?.string, "assistant")) {
                const content = copy.object.get("content") orelse {
                    out[i] = copy;
                    continue;
                };
                if (content == .array) {
                    var thinking: std.ArrayList(Value) = .empty;
                    var redacted: std.ArrayList(Value) = .empty;
                    var rest: std.ArrayList(Value) = .empty;
                    for (content.array.items) |block| {
                        const bt = blockType(block);
                        if (std.mem.eql(u8, bt, "thinking")) {
                            try thinking.append(alloc, block);
                        } else if (std.mem.eql(u8, bt, "redacted_thinking")) {
                            try redacted.append(alloc, block);
                        } else {
                            try rest.append(alloc, block);
                        }
                    }
                    if (thinking.items.len + redacted.items.len > 0) {
                        var new_content = std.json.Array.init(alloc);
                        try new_content.appendSlice(thinking.items);
                        try new_content.appendSlice(redacted.items);
                        try new_content.appendSlice(rest.items);
                        if (rest.items.len == 0) {
                            var empty_text: std.json.ObjectMap = .empty;
                            try empty_text.put(alloc, "type", .{ .string = "text" });
                            try empty_text.put(alloc, "text", .{ .string = "" });
                            try new_content.append(.{ .object = empty_text });
                        }
                        try copy.object.put(alloc, "content", .{ .array = new_content });
                    }
                }
            }
        }
        out[i] = copy;
    }
    return out;
}
