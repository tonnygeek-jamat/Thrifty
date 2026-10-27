//! Clon de minisweagent/models/utils/openai_multimodal.py.
const std = @import("std");
const Value = std.json.Value;
const regexlite = @import("../regexlite.zig");

pub const default_multimodal_regex = "(?s)<MSWEA_MULTIMODAL_CONTENT><CONTENT_TYPE>(.+?)</CONTENT_TYPE>(.+?)</MSWEA_MULTIMODAL_CONTENT>";

pub fn expandMultimodalContent(alloc: std.mem.Allocator, content: Value, pattern: []const u8) !Value {
    if (pattern.len == 0) return content;
    switch (content) {
        .string => |s| return expandString(alloc, s, pattern),
        .array => |arr| {
            var out = std.json.Array.init(alloc);
            for (arr.items) |item| {
                try out.append(try expandMultimodalContent(alloc, item, pattern));
            }
            return .{ .array = out };
        },
        .object => |obj| {
            if (obj.get("content") == null) return content;
            var copy: std.json.ObjectMap = .empty;
            var it = obj.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "content")) continue;
                try copy.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
            const expanded = try expandMultimodalContent(alloc, obj.get("content").?, pattern);
            try copy.put(alloc, "content", expanded);
            return .{ .object = copy };
        },
        else => return content,
    }
}

fn expandString(alloc: std.mem.Allocator, content: []const u8, pattern: []const u8) !Value {
    const matches = regexlite.findAll(alloc, pattern, content) catch return blk: {
        var arr = std.json.Array.init(alloc);
        try arr.append(.{ .string = try alloc.dupe(u8, content) });
        break :blk Value{ .array = arr };
    };
    var result = std.json.Array.init(alloc);
    if (matches.len == 0) {
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "type", .{ .string = "text" });
        try o.put(alloc, "text", .{ .string = try alloc.dupe(u8, content) });
        try result.append(.{ .object = o });
        return .{ .array = result };
    }
    var last_end: usize = 0;
    for (matches) |m| {
        if (m.whole.start > last_end) {
            var o: std.json.ObjectMap = .empty;
            try o.put(alloc, "type", .{ .string = "text" });
            try o.put(alloc, "text", .{ .string = try alloc.dupe(u8, content[last_end..m.whole.start]) });
            try result.append(.{ .object = o });
        }
        const g1 = if (m.groups.len >= 1) m.groups[0] orelse m.whole else m.whole;
        const g2 = if (m.groups.len >= 2) m.groups[1] orelse m.whole else m.whole;
        const content_type = std.mem.trim(u8, content[g1.start..g1.end], " \t\n\r\x0b\x0c");
        const extracted = std.mem.trim(u8, content[g2.start..g2.end], " \t\n\r\x0b\x0c");
        if (std.mem.eql(u8, content_type, "image_url")) {
            var o: std.json.ObjectMap = .empty;
            try o.put(alloc, "type", .{ .string = "image_url" });
            var url_obj: std.json.ObjectMap = .empty;
            try url_obj.put(alloc, "url", .{ .string = try alloc.dupe(u8, extracted) });
            try o.put(alloc, "image_url", .{ .object = url_obj });
            try result.append(.{ .object = o });
        }
        last_end = m.whole.end;
    }
    if (last_end < content.len) {
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "type", .{ .string = "text" });
        try o.put(alloc, "text", .{ .string = try alloc.dupe(u8, content[last_end..]) });
        try result.append(.{ .object = o });
    }
    return .{ .array = result };
}
