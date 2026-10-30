//! Clon de minisweagent/models/utils/actions_toolcall_response.py.
const std = @import("std");
const Value = std.json.Value;
const template = @import("../template.zig");
const fsutil = @import("../fsutil.zig");
const actions_text = @import("actions_text.zig");
const actions_toolcall = @import("actions_toolcall.zig");
const ParseResult = actions_text.ParseResult;

pub fn bashToolResponseApi(alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
    var command: std.json.ObjectMap = .empty;
    try command.put(alloc, "type", .{ .string = "string" });
    try command.put(alloc, "description", .{ .string = "The bash command to execute" });
    var properties: std.json.ObjectMap = .empty;
    try properties.put(alloc, "command", .{ .object = command });
    var required = std.json.Array.init(alloc);
    try required.append(.{ .string = "command" });
    var parameters: std.json.ObjectMap = .empty;
    try parameters.put(alloc, "type", .{ .string = "object" });
    try parameters.put(alloc, "properties", .{ .object = properties });
    try parameters.put(alloc, "required", .{ .array = required });
    var tool: std.json.ObjectMap = .empty;
    try tool.put(alloc, "type", .{ .string = "function" });
    try tool.put(alloc, "name", .{ .string = "bash" });
    try tool.put(alloc, "description", .{ .string = "Execute a bash command" });
    try tool.put(alloc, "parameters", .{ .object = parameters });
    return .{ .object = tool };
}

pub fn finishReasonFromResponsesApi(alloc: std.mem.Allocator, response: Value) std.mem.Allocator.Error!?[]const u8 {
    if (response != .object) return null;
    const status = response.object.get("status") orelse return null;
    if (status != .string) return null;
    if (!std.mem.eql(u8, status.string, "incomplete")) {
        return try alloc.dupe(u8, status.string);
    }
    if (response.object.get("incomplete_details")) |d| {
        if (d == .object) {
            if (d.object.get("reason")) |r| {
                if (r == .string and std.mem.eql(u8, r.string, "max_output_tokens")) {
                    return "length";
                }
            }
        }
    }
    return try alloc.dupe(u8, status.string);
}

pub fn parseToolcallActionsResponse(
    alloc: std.mem.Allocator,
    output: []const Value,
    format_error_template: []const u8,
    template_kwargs: ?Value,
) !ParseResult {
    var tool_calls: std.ArrayList(Value) = .empty;
    for (output) |item| {
        if (item != .object) continue;
        const t = item.object.get("type") orelse continue;
        if (t == .string and std.mem.eql(u8, t.string, "function_call")) {
            try tool_calls.append(alloc, item);
        }
    }
    if (tool_calls.items.len == 0) {
        return formatError(alloc, format_error_template, template_kwargs, "No tool calls found in the response. Every response MUST include at least one tool call.", false);
    }
    var actions: std.ArrayList(Value) = .empty;
    for (tool_calls.items) |tc| {
        var error_msg: std.ArrayList(u8) = .empty;
        const name = strOf(tc.object.get("name"));
        const args_str = strOf(tc.object.get("arguments"));
        var args: ?Value = null;
        switch (try actions_toolcall.parseArgs(alloc, args_str)) {
            .ok => |v| args = v,
            .err => |e| try error_msg.appendSlice(alloc, try actions_toolcall.argsErrorText(alloc, e)),
        }
        if (!std.mem.eql(u8, name, "bash")) {
            try error_msg.appendSlice(alloc, try std.fmt.allocPrint(alloc, "Unknown tool '{s}'.", .{name}));
        }
        const command = if (args) |v| (if (v == .object) v.object.get("command") else null) else null;
        if (command == null) {
            try error_msg.appendSlice(alloc, "Missing 'command' argument in bash tool call.");
        } else if (command.? != .string) {
            try error_msg.appendSlice(alloc, "The 'command' argument in bash tool call must be a string.");
        }
        if (error_msg.items.len > 0) {
            const msg = std.mem.trim(u8, error_msg.items, " \t\n\r");
            return formatError(alloc, format_error_template, template_kwargs, msg, true);
        }
        const call_id = if (tc.object.get("call_id")) |c| (if (c == .string and c.string.len > 0) c.string else strOf(tc.object.get("id"))) else strOf(tc.object.get("id"));
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "command", command.?);
        try o.put(alloc, "tool_call_id", .{ .string = try alloc.dupe(u8, call_id) });
        try actions.append(alloc, .{ .object = o });
    }
    return .{ .actions = actions.items };
}

fn formatError(
    alloc: std.mem.Allocator,
    format_error_template: []const u8,
    template_kwargs: ?Value,
    error_text: []const u8,
    has_tool_calls: bool,
) !ParseResult {
    var vars: std.json.ObjectMap = .empty;
    if (template_kwargs) |kw| {
        if (kw == .object) {
            var it = kw.object.iterator();
            while (it.next()) |e| try vars.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
    }
    try vars.put(alloc, "error", .{ .string = try alloc.dupe(u8, error_text) });
    try vars.put(alloc, "actions", .{ .array = std.json.Array.init(alloc) });
    try vars.put(alloc, "has_tool_calls", .{ .bool = has_tool_calls });
    const rendered = try template.render(alloc, format_error_template, .{ .object = vars });
    var content_item: std.json.ObjectMap = .empty;
    try content_item.put(alloc, "type", .{ .string = "input_text" });
    try content_item.put(alloc, "text", .{ .string = rendered });
    var content_arr = std.json.Array.init(alloc);
    try content_arr.append(.{ .object = content_item });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "interrupt_type", .{ .string = "FormatError" });
    if (template_kwargs) |kw| {
        if (kw == .object) {
            if (kw.object.get("finish_reason")) |fr| try extra.put(alloc, "finish_reason", fr);
        }
    }
    var fe: std.json.ObjectMap = .empty;
    try fe.put(alloc, "type", .{ .string = "message" });
    try fe.put(alloc, "role", .{ .string = "user" });
    try fe.put(alloc, "content", .{ .array = content_arr });
    try fe.put(alloc, "extra", .{ .object = extra });
    return .{ .format_error = .{ .object = fe } };
}

fn strOf(v: ?Value) []const u8 {
    if (v) |x| {
        if (x == .string) return x.string;
    }
    return "";
}

pub fn formatToolcallObservationMessages(
    alloc: std.mem.Allocator,
    actions: []const Value,
    outputs: []const Value,
    observation_template: []const u8,
    template_vars: ?Value,
    multimodal_regex: []const u8,
) ![]Value {
    // QUIRK contratado: multimodal_regex se acepta pero NO se aplica (como en Python).
    _ = multimodal_regex;
    var results: std.ArrayList(Value) = .empty;
    for (actions, 0..) |action, i| {
        var not_executed: std.json.ObjectMap = .empty;
        try not_executed.put(alloc, "output", .{ .string = "" });
        try not_executed.put(alloc, "returncode", .{ .integer = -1 });
        try not_executed.put(alloc, "exception_info", .{ .string = "action was not executed" });
        const output: Value = if (i < outputs.len) outputs[i] else .{ .object = not_executed };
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
        try extra.put(alloc, "raw_output", rawOutput(output));
        try extra.put(alloc, "returncode", actions_text.get(output, "returncode") orelse .{ .null = {} });
        try extra.put(alloc, "timestamp", .{ .float = fsutil.nowF64() });
        try extra.put(alloc, "exception_info", actions_text.get(output, "exception_info") orelse .{ .null = {} });
        if (actions_text.get(output, "extra")) |ox| {
            if (ox == .object) {
                var it = ox.object.iterator();
                while (it.next()) |e| try extra.put(alloc, e.key_ptr.*, e.value_ptr.*);
            }
        }
        var msg: std.json.ObjectMap = .empty;
        try msg.put(alloc, "extra", .{ .object = extra });
        if (action == .object and action.object.get("tool_call_id") != null) {
            try msg.put(alloc, "type", .{ .string = "function_call_output" });
            try msg.put(alloc, "call_id", action.object.get("tool_call_id").?);
            try msg.put(alloc, "output", .{ .string = content });
        } else {
            try msg.put(alloc, "type", .{ .string = "message" });
            try msg.put(alloc, "role", .{ .string = "user" });
            var content_item: std.json.ObjectMap = .empty;
            try content_item.put(alloc, "type", .{ .string = "input_text" });
            try content_item.put(alloc, "text", .{ .string = content });
            var content_arr = std.json.Array.init(alloc);
            try content_arr.append(.{ .object = content_item });
            try msg.put(alloc, "content", .{ .array = content_arr });
        }
        try results.append(alloc, .{ .object = msg });
    }
    return results.items;
}

fn rawOutput(output: Value) Value {
    if (output == .object) {
        if (output.object.get("output")) |o| {
            if (o == .string) return o;
        }
    }
    return .{ .string = "" };
}
