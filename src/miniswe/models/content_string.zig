//! Clon de minisweagent/models/utils/content_string.py.
const std = @import("std");
const Value = std.json.Value;
const template = @import("../template.zig");

fn formatToolCall(alloc: std.mem.Allocator, args_str: []const u8) anyerror![]const u8 {
    if (std.json.parseFromSliceLeaky(Value, alloc, args_str, .{})) |args| {
        if (args == .object) {
            if (args.object.get("command")) |cmd| {
                if (cmd == .string) {
                    return std.fmt.allocPrint(alloc, "```\n{s}\n```", .{cmd.string});
                }
            }
        }
    } else |_| {}
    return std.fmt.allocPrint(alloc, "```\n{s}\n```", .{args_str});
}

fn formatObservation(alloc: std.mem.Allocator, content: []const u8) anyerror![]const u8 {
    if (std.json.parseFromSliceLeaky(Value, alloc, content, .{})) |data| {
        if (data == .object and data.object.get("returncode") != null) {
            var lines: std.ArrayList([]const u8) = .empty;
            var it = data.object.iterator();
            while (it.next()) |e| {
                try lines.append(alloc, try std.fmt.allocPrint(alloc, "<{s}>", .{e.key_ptr.*}));
                try lines.append(alloc, try template.fmtValue(alloc, e.value_ptr.*));
            }
            var buf: std.ArrayList(u8) = .empty;
            for (lines.items, 0..) |ln, n| {
                if (n > 0) try buf.append(alloc, '\n');
                try buf.appendSlice(alloc, ln);
            }
            return buf.items;
        }
        return content;
    } else |_| {
        return content;
    }
}

pub fn getContentString(alloc: std.mem.Allocator, message: Value) anyerror![]const u8 {
    var texts: std.ArrayList([]const u8) = .empty;
    if (message != .object) return "";
    if (message.object.get("content")) |content| {
        switch (content) {
            .string => |s| try texts.append(alloc, try formatObservation(alloc, s)),
            .array => |arr| {
                for (arr.items) |item| {
                    if (item != .object) continue;
                    const t = item.object.get("type") orelse continue;
                    if (t != .string) continue;
                    if (std.mem.eql(u8, t.string, "tool_use")) {
                        const dumped = try template.tojson(alloc, item.object.get("input") orelse .{ .object = std.json.ObjectMap.empty });
                        try texts.append(alloc, try formatToolCall(alloc, dumped));
                    } else if (std.mem.eql(u8, t.string, "tool_result")) {
                        const rc = item.object.get("content") orelse continue;
                        if (rc == .string) {
                            try texts.append(alloc, try formatObservation(alloc, rc.string));
                        }
                    } else if (item.object.get("text")) |text| {
                        if (text == .string) try texts.append(alloc, text.string);
                    }
                }
            },
            else => {},
        }
    }
    if (message.object.get("tool_calls")) |tool_calls| {
        if (tool_calls == .array) {
            for (tool_calls.array.items) |tc| {
                if (tc != .object) continue;
                const f = tc.object.get("function") orelse continue;
                if (f != .object) continue;
                const args = f.object.get("arguments") orelse continue;
                if (args == .string) {
                    try texts.append(alloc, try formatToolCall(alloc, args.string));
                }
            }
        }
    }
    if (message.object.get("output")) |output| {
        switch (output) {
            .string => |s| try texts.append(alloc, try formatObservation(alloc, s)),
            .array => |arr| {
                for (arr.items) |item| {
                    if (item != .object) continue;
                    const t = item.object.get("type") orelse continue;
                    if (t != .string) continue;
                    if (std.mem.eql(u8, t.string, "message")) {
                        const inner = item.object.get("content") orelse continue;
                        if (inner != .array) continue;
                        for (inner.array.items) |c| {
                            if (c != .object) continue;
                            if (c.object.get("text")) |text| {
                                if (text == .string) try texts.append(alloc, text.string);
                            }
                        }
                    } else if (std.mem.eql(u8, t.string, "function_call")) {
                        const args = item.object.get("arguments") orelse continue;
                        if (args == .string) {
                            try texts.append(alloc, try formatToolCall(alloc, args.string));
                        }
                    }
                }
            },
            else => {},
        }
    }
    var buf: std.ArrayList(u8) = .empty;
    var first = true;
    for (texts.items) |t| {
        if (t.len == 0) continue;
        if (!first) try buf.appendSlice(alloc, "\n\n");
        try buf.appendSlice(alloc, t);
        first = false;
    }
    return buf.items;
}
