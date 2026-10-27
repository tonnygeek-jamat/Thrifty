//! Clon de minisweagent/models/utils/actions_toolcall.py.
const std = @import("std");
const Value = std.json.Value;
const template = @import("../template.zig");
const multimodal = @import("openai_multimodal.zig");
const fsutil = @import("../fsutil.zig");
const actions_text = @import("actions_text.zig");
const ParseResult = actions_text.ParseResult;

pub fn bashTool(alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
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
    var function: std.json.ObjectMap = .empty;
    try function.put(alloc, "name", .{ .string = "bash" });
    try function.put(alloc, "description", .{ .string = "Execute a bash command" });
    try function.put(alloc, "parameters", .{ .object = parameters });
    var tool: std.json.ObjectMap = .empty;
    try tool.put(alloc, "type", .{ .string = "function" });
    try tool.put(alloc, "function", .{ .object = function });
    return .{ .object = tool };
}

pub fn parseToolcallActions(
    alloc: std.mem.Allocator,
    tool_calls: []const Value,
    format_error_template: []const u8,
    template_kwargs: ?Value,
) !ParseResult {
    if (tool_calls.len == 0) {
        return formatError(alloc, format_error_template, template_kwargs, "No tool calls found in the response. Every response MUST include at least one tool call.", false);
    }
    var actions: std.ArrayList(Value) = .empty;
    for (tool_calls) |tc| {
        var error_msg: std.ArrayList(u8) = .empty;
        const name = strOf(funcField(tc, "name"));
        const args_str = strOf(funcField(tc, "arguments"));
        var args: ?Value = null;
        if (std.json.parseFromSliceLeaky(Value, alloc, args_str, .{})) |v| {
            args = v;
        } else |_| {
            try error_msg.appendSlice(alloc, "Error parsing tool call arguments: Expecting value. ");
        }
        if (!std.mem.eql(u8, name, "bash")) {
            try error_msg.appendSlice(alloc, try std.fmt.allocPrint(alloc, "Unknown tool '{s}'.", .{name}));
        }
        const has_command = if (args) |v| (v == .object and v.object.get("command") != null) else false;
        if (!has_command) {
            try error_msg.appendSlice(alloc, "Missing 'command' argument in bash tool call.");
        }
        if (error_msg.items.len > 0) {
            const msg = std.mem.trim(u8, error_msg.items, " \t\n\r");
            return formatError(alloc, format_error_template, template_kwargs, msg, true);
        }
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "command", args.?.object.get("command").?);
        try o.put(alloc, "tool_call_id", .{ .string = try alloc.dupe(u8, strOf(tc.object.get("id"))) });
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
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "interrupt_type", .{ .string = "FormatError" });
    // La TUI distingue dos FormatError MUY distintos: "el modelo respondió
    // texto sin ninguna tool call" (respuesta conversacional: cerrar el turno)
    // y "la tool call vino malformada" (reintentar). Sin este flag, una simple
    // pregunta gastaba varias llamadas realimentando el template.
    try extra.put(alloc, "has_tool_calls", .{ .bool = has_tool_calls });
    var fe: std.json.ObjectMap = .empty;
    try fe.put(alloc, "role", .{ .string = "user" });
    try fe.put(alloc, "content", .{ .string = rendered });
    try fe.put(alloc, "extra", .{ .object = extra });
    return .{ .format_error = .{ .object = fe } };
}

fn funcField(tc: Value, key: []const u8) ?Value {
    if (tc != .object) return null;
    const f = tc.object.get("function") orelse return null;
    if (f != .object) return null;
    return f.object.get(key);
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
        try msg.put(alloc, "content", .{ .string = content });
        try msg.put(alloc, "extra", .{ .object = extra });
        if (action == .object and action.object.get("tool_call_id") != null) {
            try msg.put(alloc, "tool_call_id", action.object.get("tool_call_id").?);
            try msg.put(alloc, "role", .{ .string = "tool" });
        } else {
            try msg.put(alloc, "role", .{ .string = "user" });
        }
        var msg_v = Value{ .object = msg };
        if (multimodal_regex.len > 0) {
            msg_v = try multimodal.expandMultimodalContent(alloc, msg_v, multimodal_regex);
        }
        try results.append(alloc, msg_v);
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
