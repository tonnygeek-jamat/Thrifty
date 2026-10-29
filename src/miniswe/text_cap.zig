//! Recortes de texto que viajan al modelo, en fronteras de línea y UTF-8.
const std = @import("std");
const utf8safe = @import("utf8safe.zig");
const Value = std.json.Value;

pub const observation_max_bytes: usize = 16_000;
pub const observation_head_bytes: usize = 6_000;

fn headEnd(text: []const u8, budget: usize) usize {
    var end = @min(text.len, budget);
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    if (text.len > budget) {
        const search_start = end -| @min(end, budget / 4);
        if (std.mem.lastIndexOfScalar(u8, text[search_start..end], '\n')) |nl| {
            end = search_start + nl;
        }
    }
    return end;
}

fn tailStart(text: []const u8, budget: usize) usize {
    var start = text.len -| @min(text.len, budget);
    while (start < text.len and (text[start] & 0xC0) == 0x80) start += 1;
    if (start < text.len) {
        const search_end = @min(text.len, start + budget / 4);
        if (std.mem.indexOfScalar(u8, text[start..search_end], '\n')) |nl| {
            start += nl + 1;
        }
    }
    return start;
}

pub fn capHeadTail(alloc: std.mem.Allocator, text: []const u8, budget: usize, head_budget: usize) ![]const u8 {
    if (text.len <= budget) return text;
    const head_end = headEnd(text, @min(head_budget, budget / 2));
    const tail_begin = tailStart(text, @min(budget - head_end, budget / 2));
    const omitted = tail_begin - head_end;
    return try std.fmt.allocPrint(
        alloc,
        "{s}\n... [output truncated: {d} bytes elided, total {d} bytes] ...\n{s}",
        .{ text[0..head_end], omitted, text.len, text[tail_begin..] },
    );
}

fn capStringInObject(alloc: std.mem.Allocator, object: *std.json.ObjectMap, key: []const u8) !void {
    const value = object.getPtr(key) orelse return;
    if (value.* != .string or value.string.len <= observation_max_bytes) return;
    value.* = .{ .string = try capHeadTail(alloc, value.string, observation_max_bytes, observation_head_bytes) };
}

pub fn capObservationMessages(alloc: std.mem.Allocator, messages: []Value) !void {
    for (messages) |*message| {
        if (message.* != .object) continue;
        if (message.object.getPtr("content")) |content| {
            switch (content.*) {
                .string => {
                    if (content.string.len > observation_max_bytes) {
                        content.* = .{
                            .string = try capHeadTail(alloc, content.string, observation_max_bytes, observation_head_bytes),
                        };
                    }
                },
                .array => for (content.array.items) |*part| {
                    if (part.* != .object) continue;
                    if (part.object.getPtr("text")) |text| {
                        if (text.* == .string and text.string.len > observation_max_bytes) {
                            text.* = .{
                                .string = try capHeadTail(alloc, text.string, observation_max_bytes, observation_head_bytes),
                            };
                        }
                    }
                },
                else => {},
            }
        }
        if (message.object.getPtr("extra")) |extra| {
            if (extra.* == .object) try capStringInObject(alloc, &extra.object, "raw_output");
        }
    }
}
