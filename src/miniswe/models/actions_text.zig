//! Clon de minisweagent/models/utils/actions_text.py (formato v1).
const std = @import("std");
const Value = std.json.Value;
const template = @import("../template.zig");
const regexlite = @import("../regexlite.zig");
const multimodal = @import("openai_multimodal.zig");
const fsutil = @import("../fsutil.zig");

pub const DEFAULT_ACTION_REGEX = "(?s)```mswea_bash_command\\s*\\n(.*?)\\n```";
pub const DEFAULT_FORMAT_ERROR_TEMPLATE = "Please always provide EXACTLY ONE action in triple backticks, found {{actions|length}} actions.";

pub const ParseResult = union(enum) {
    actions: []Value,
    format_error: Value,
};

pub fn parseRegexActions(
    alloc: std.mem.Allocator,
    content: []const u8,
    action_regex: []const u8,
    format_error_template: []const u8,
    template_kwargs: ?Value,
) !ParseResult {
    const matches = try regexlite.findAll(alloc, action_regex, content);
    var action_strs: std.ArrayList([]const u8) = .empty;
    for (matches) |m| {
        const span = if (m.groups.len >= 1) m.groups[0] orelse m.whole else m.whole;
        try action_strs.append(alloc, pythonStrip(content[span.start..span.end]));
    }
    if (action_strs.items.len != 1) {
        const error_msg = try std.fmt.allocPrint(alloc, "Expected exactly 1 action, found {d}.", .{action_strs.items.len});
        var vars: std.json.ObjectMap = .empty;
        if (template_kwargs) |kw| {
            if (kw == .object) {
                var it = kw.object.iterator();
                while (it.next()) |e| try vars.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
        }
        var arr = std.json.Array.init(alloc);
        for (action_strs.items) |s| try arr.append(.{ .string = s });
        try vars.put(alloc, "error", .{ .string = error_msg });
        try vars.put(alloc, "actions", .{ .array = arr });
        const rendered = try template.render(alloc, format_error_template, .{ .object = vars });
        var extra: std.json.ObjectMap = .empty;
        try extra.put(alloc, "interrupt_type", .{ .string = "FormatError" });
        try extra.put(alloc, "n_actions", .{ .integer = @intCast(action_strs.items.len) });
        try extra.put(alloc, "model_response", .{ .string = try alloc.dupe(u8, content) });
        var fe: std.json.ObjectMap = .empty;
        try fe.put(alloc, "role", .{ .string = "user" });
        try fe.put(alloc, "content", .{ .string = rendered });
        try fe.put(alloc, "extra", .{ .object = extra });
        return .{ .format_error = .{ .object = fe } };
    }
    var actions = try alloc.alloc(Value, 1);
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", .{ .string = action_strs.items[0] });
    actions[0] = .{ .object = o };
    return .{ .actions = actions };
}

pub fn pythonStrip(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
}

pub fn formatObservationMessages(
    alloc: std.mem.Allocator,
    outputs: []const Value,
    observation_template: []const u8,
    template_vars: ?Value,
    multimodal_regex: []const u8,
) ![]Value {
    var results: std.ArrayList(Value) = .empty;
    for (outputs) |output| {
        var vars: std.json.ObjectMap = .empty;
        if (template_vars) |tv| {
            if (tv == .object) {
                var it = tv.object.iterator();
                while (it.next()) |e| try vars.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
        }
        try vars.put(alloc, "output", output);
        const content = try template.render(alloc, observation_template, .{ .object = vars });
        var extra: std.json.ObjectMap = .empty;
        try extra.put(alloc, "raw_output", strOrEmpty(get(output, "output")));
        try extra.put(alloc, "returncode", get(output, "returncode") orelse .{ .null = {} });
        try extra.put(alloc, "timestamp", .{ .float = fsutil.nowF64() });
        try extra.put(alloc, "exception_info", get(output, "exception_info") orelse .{ .null = {} });
        if (get(output, "extra")) |ox| {
            if (ox == .object) {
                var it = ox.object.iterator();
                while (it.next()) |e| try extra.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
        }
        var msg: std.json.ObjectMap = .empty;
        try msg.put(alloc, "role", .{ .string = "user" });
        try msg.put(alloc, "content", .{ .string = content });
        try msg.put(alloc, "extra", .{ .object = extra });
        var msg_v = Value{ .object = msg };
        if (multimodal_regex.len > 0) {
            msg_v = try multimodal.expandMultimodalContent(alloc, msg_v, multimodal_regex);
        }
        try results.append(alloc, msg_v);
    }
    return results.items;
}

pub fn get(v: Value, key: []const u8) ?Value {
    if (v == .object) return v.object.get(key);
    return null;
}

pub fn strOrEmpty(v: ?Value) Value {
    if (v) |x| {
        if (x == .string) return x;
    }
    return .{ .string = "" };
}
