//! Dominio de lista de tareas (`todo_write`) por sesión.
//!
//! Inspirado en `@deepseek-ai/dsh-tool-todo`: reemplazo completo de lista en
//! cada escritura ("whole-list replace, last-write-wins"), sin IDs ni parches
//! parciales. Cada entrada tiene únicamente `content` (una línea imperativa
//! corta) y `status` (`pending` | `in_progress` | `completed`).
const std = @import("std");
const todo_types = @import("tui/shared/todo_types.zig");
const Value = std.json.Value;

pub const max_items: usize = 64;

pub const Status = todo_types.Status;
pub const Item = todo_types.Item;
pub const Counts = todo_types.Counts;
pub const Summary = todo_types.Summary;
pub const countItems = todo_types.countItems;
pub const summarize = todo_types.summarize;

pub const ParseResult = union(enum) {
    ok: []Item,
    err: []const u8,
};

pub fn dupeItems(alloc: std.mem.Allocator, src: []const Item) ![]Item {
    const out = try alloc.alloc(Item, src.len);
    var initialized: usize = 0;
    errdefer {
        for (out[0..initialized]) |item| alloc.free(item.content);
        alloc.free(out);
    }
    for (src, out) |s, *d| {
        d.* = .{
            .content = try alloc.dupe(u8, s.content),
            .status = s.status,
        };
        initialized += 1;
    }
    return out;
}

pub fn freeItems(alloc: std.mem.Allocator, items: []const Item) void {
    for (items) |item| alloc.free(item.content);
    alloc.free(items);
}

/// Normaliza el texto de una tarea a una sola línea limpia sin caracteres de
/// control (incluidos ESC/NUL) ni espacios extremos.
pub fn normalizeContent(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pending_space = false;
    for (raw) |byte| {
        if (byte <= 0x20 or byte == 0x7f) {
            if (out.items.len > 0) pending_space = true;
            continue;
        }
        if (pending_space) {
            try out.append(alloc, ' ');
            pending_space = false;
        }
        try out.append(alloc, byte);
    }
    return out.toOwnedSlice(alloc);
}

/// Valida los argumentos del tool call `todo_write` y construye la lista
/// canónica de tareas.
pub fn parseArgs(alloc: std.mem.Allocator, args: ?Value) !ParseResult {
    const root_val = args orelse {
        return .{ .err = "Invalid todo_write arguments: expected JSON object with 'todos' array." };
    };
    if (root_val != .object) {
        return .{ .err = "Invalid todo_write arguments: expected JSON object with 'todos' array." };
    }
    var root_it = root_val.object.iterator();
    while (root_it.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, "todos")) {
            return .{ .err = try std.fmt.allocPrint(
                alloc,
                "Invalid todo_write arguments: unknown property '{s}' (only 'todos' is allowed).",
                .{entry.key_ptr.*},
            ) };
        }
    }
    const todos_val = root_val.object.get("todos") orelse {
        return .{ .err = "Invalid todo_write arguments: missing required 'todos' array." };
    };
    if (todos_val != .array) {
        return .{ .err = "Invalid todo_write arguments: 'todos' must be an array." };
    }
    if (todos_val.array.items.len > max_items) {
        return .{ .err = try std.fmt.allocPrint(
            alloc,
            "Invalid todo_write arguments: at most {d} items are allowed (got {d}).",
            .{ max_items, todos_val.array.items.len },
        ) };
    }

    var items: std.ArrayList(Item) = .empty;
    errdefer {
        for (items.items) |it| alloc.free(it.content);
        items.deinit(alloc);
    }

    for (todos_val.array.items, 0..) |raw_item, idx| {
        if (raw_item != .object) {
            return .{ .err = try std.fmt.allocPrint(
                alloc,
                "Invalid todo_write arguments: item {d} must be an object with 'content' and 'status'.",
                .{idx},
            ) };
        }
        var item_it = raw_item.object.iterator();
        while (item_it.next()) |entry| {
            const k = entry.key_ptr.*;
            if (!std.mem.eql(u8, k, "content") and !std.mem.eql(u8, k, "status")) {
                return .{ .err = try std.fmt.allocPrint(
                    alloc,
                    "Invalid todo_write arguments: unknown property '{s}' in item {d} (only 'content' and 'status' are allowed).",
                    .{ k, idx },
                ) };
            }
        }
        const content_val = raw_item.object.get("content") orelse {
            return .{ .err = try std.fmt.allocPrint(
                alloc,
                "Invalid todo_write arguments: item {d} is missing 'content'.",
                .{idx},
            ) };
        };
        if (content_val != .string or std.mem.indexOfScalar(u8, content_val.string, 0) != null) {
            return .{ .err = try std.fmt.allocPrint(
                alloc,
                "Invalid todo_write arguments: item {d} 'content' must be a string.",
                .{idx},
            ) };
        }
        const status_val = raw_item.object.get("status") orelse {
            return .{ .err = try std.fmt.allocPrint(
                alloc,
                "Invalid todo_write arguments: item {d} is missing 'status'.",
                .{idx},
            ) };
        };
        if (status_val != .string) {
            return .{ .err = try std.fmt.allocPrint(
                alloc,
                "Invalid todo_write arguments: item {d} 'status' must be pending, in_progress, or completed.",
                .{idx},
            ) };
        }
        const status = Status.parse(status_val.string) orelse {
            return .{ .err = try std.fmt.allocPrint(
                alloc,
                "Invalid todo_write arguments: item {d} has invalid status '{s}' (expected pending, in_progress, or completed).",
                .{ idx, status_val.string },
            ) };
        };
        const clean = try normalizeContent(alloc, content_val.string);
        if (clean.len == 0) {
            alloc.free(clean);
            return .{ .err = "Invalid todo: `content` must be a non-empty string." };
        }
        for (items.items) |existing| {
            if (std.mem.eql(u8, existing.content, clean)) {
                const msg = try std.fmt.allocPrint(
                    alloc,
                    "Invalid todos: duplicate content \"{s}\".",
                    .{clean},
                );
                alloc.free(clean);
                return .{ .err = msg };
            }
        }
        try items.append(alloc, .{ .content = clean, .status = status });
    }

    return .{ .ok = try items.toOwnedSlice(alloc) };
}

pub fn toJsonValue(alloc: std.mem.Allocator, items: []const Item) !Value {
    var arr = std.json.Array.init(alloc);
    try arr.ensureTotalCapacity(items.len);
    for (items) |item| {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(alloc, "content", .{ .string = try alloc.dupe(u8, item.content) });
        try obj.put(alloc, "status", .{ .string = item.status.asStr() });
        try arr.append(.{ .object = obj });
    }
    return .{ .array = arr };
}

pub fn fromAction(alloc: std.mem.Allocator, action: Value) !?[]Item {
    if (action != .object) return null;
    const tw = action.object.get("todo_write") orelse return null;
    if (tw != .array) return null;
    var items: std.ArrayList(Item) = .empty;
    errdefer {
        for (items.items) |it| alloc.free(it.content);
        items.deinit(alloc);
    }
    for (tw.array.items) |raw_item| {
        if (raw_item != .object) return null;
        const c = raw_item.object.get("content") orelse return null;
        const s = raw_item.object.get("status") orelse return null;
        if (c != .string or s != .string) return null;
        const status = Status.parse(s.string) orelse return null;
        try items.append(alloc, .{
            .content = try alloc.dupe(u8, c.string),
            .status = status,
        });
    }
    return try items.toOwnedSlice(alloc);
}

pub fn isTodoAction(action: Value) bool {
    if (action != .object) return false;
    const tw = action.object.get("todo_write") orelse return false;
    return tw == .array;
}

pub fn formatObservation(alloc: std.mem.Allocator, items: []const Item) ![]u8 {
    const counts = countItems(items);
    return std.fmt.allocPrint(
        alloc,
        "Updated todo list: {d} pending, {d} in progress, {d} completed.",
        .{ counts.pending, counts.in_progress, counts.completed },
    );
}

pub fn formatCommandLabel(alloc: std.mem.Allocator, items: []const Item) ![]u8 {
    if (items.len == 0) return alloc.dupe(u8, "todo_write (clear)");
    const summary = summarize(items);
    if (summary.active_content) |active| {
        return std.fmt.allocPrint(alloc, "todo_write ({d}/{d} · {s})", .{ summary.done, summary.total, active });
    }
    return std.fmt.allocPrint(alloc, "todo_write ({d}/{d} completed)", .{ summary.done, summary.total });
}

pub fn formatDetailBlock(alloc: std.mem.Allocator, items: []const Item) ![]u8 {
    if (items.len == 0) return alloc.dupe(u8, "Tasks (cleared)");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const counts = countItems(items);
    try out.print(alloc, "Tasks ({d}/{d} completed)\n", .{ counts.completed, counts.total() });
    for (items, 0..) |item, i| {
        if (i > 0) try out.append(alloc, '\n');
        try out.print(alloc, "{s} [{s}] {s}", .{ item.status.glyph(), item.status.asStr(), item.content });
    }
    return out.toOwnedSlice(alloc);
}

test "parseArgs validates whole-list todo_write snapshot and rejects malformed inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const valid_json =
        \\{"todos":[
        \\  {"content":"  Inspect toolcall parser\n  ","status":"completed"},
        \\  {"content":"Wire\tfooter   panel","status":"in_progress"},
        \\  {"content":"Run unit tests","status":"pending"}
        \\]}
    ;
    const parsed_val = try std.json.parseFromSliceLeaky(Value, a, valid_json, .{});
    const res = try parseArgs(a, parsed_val);
    switch (res) {
        .err => return error.UnexpectedError,
        .ok => |items| {
            try std.testing.expectEqual(@as(usize, 3), items.len);
            try std.testing.expectEqualStrings("Inspect toolcall parser", items[0].content);
            try std.testing.expectEqual(Status.completed, items[0].status);
            try std.testing.expectEqualStrings("Wire footer panel", items[1].content);
            try std.testing.expectEqual(Status.in_progress, items[1].status);
            const obs = try formatObservation(a, items);
            try std.testing.expectEqualStrings("Updated todo list: 1 pending, 1 in progress, 1 completed.", obs);
        },
    }

    const dup_json =
        \\{"todos":[{"content":"Step A","status":"pending"},{"content":"  Step   A ","status":"in_progress"}]}
    ;
    const dup_res = try parseArgs(a, try std.json.parseFromSliceLeaky(Value, a, dup_json, .{}));
    try std.testing.expect(dup_res == .err);
    try std.testing.expect(std.mem.indexOf(u8, dup_res.err, "duplicate content") != null);

    const empty_content = try parseArgs(a, try std.json.parseFromSliceLeaky(Value, a, "{\"todos\":[{\"content\":\"   \",\"status\":\"pending\"}]}", .{}));
    try std.testing.expect(empty_content == .err);

    const extra_key = try parseArgs(a, try std.json.parseFromSliceLeaky(Value, a, "{\"todos\":[{\"content\":\"A\",\"status\":\"pending\",\"id\":1}]}", .{}));
    try std.testing.expect(extra_key == .err);
}
