//! Clon de minisweagent/models/test_models.py (modelos deterministas de prueba).
const std = @import("std");
const Value = std.json.Value;
const fsutil = @import("../fsutil.zig");
const serialize_mod = @import("../serialize.zig");
const exceptions = @import("../exceptions.zig");
const actions_toolcall = @import("actions_toolcall.zig");
const actions_toolcall_response = @import("actions_toolcall_response.zig");
const actions_text = @import("actions_text.zig");
const litellm = @import("litellm.zig");
const models_mod = @import("../models.zig");
const multimodal = @import("openai_multimodal.zig");

pub const default_observation_template = "{% if output.exception_info %}<exception>{{output.exception_info}}</exception>\n{% endif %}<returncode>{{output.returncode}}</returncode>\n<output>\n{{output.output}}</output>";

fn nowFloat() Value {
    return .{ .float = fsutil.nowF64() };
}

pub fn makeOutput(alloc: std.mem.Allocator, content: []const u8, actions: Value, cost: f64) !Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", try serialize_mod.deepCopy(alloc, actions));
    try extra.put(alloc, "cost", .{ .float = cost });
    try extra.put(alloc, "timestamp", nowFloat());
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "role", .{ .string = "assistant" });
    try o.put(alloc, "content", .{ .string = try alloc.dupe(u8, content) });
    try o.put(alloc, "extra", .{ .object = extra });
    return .{ .object = o };
}

pub fn makeToolcallOutput(alloc: std.mem.Allocator, content: ?[]const u8, tool_calls: Value, actions: Value) !Value {
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", try serialize_mod.deepCopy(alloc, actions));
    try extra.put(alloc, "cost", .{ .float = 1.0 });
    try extra.put(alloc, "timestamp", nowFloat());
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "role", .{ .string = "assistant" });
    try o.put(alloc, "content", if (content) |c| Value{ .string = try alloc.dupe(u8, c) } else Value{ .null = {} });
    try o.put(alloc, "tool_calls", try serialize_mod.deepCopy(alloc, tool_calls));
    try o.put(alloc, "extra", .{ .object = extra });
    return .{ .object = o };
}

pub fn makeResponseApiOutput(alloc: std.mem.Allocator, text: ?[]const u8, actions: anytype) !Value {
    var output = std.json.Array.init(alloc);
    if (text) |t| {
        var content_item: std.json.ObjectMap = .empty;
        try content_item.put(alloc, "type", .{ .string = "output_text" });
        try content_item.put(alloc, "text", .{ .string = try alloc.dupe(u8, t) });
        var content = std.json.Array.init(alloc);
        try content.append(.{ .object = content_item });
        var msg: std.json.ObjectMap = .empty;
        try msg.put(alloc, "type", .{ .string = "message" });
        try msg.put(alloc, "role", .{ .string = "assistant" });
        try msg.put(alloc, "content", .{ .array = content });
        try output.append(.{ .object = msg });
    }
    const acts_slice: []const Value = if (@TypeOf(actions) == Value)
        (if (actions == .array) actions.array.items else &[_]Value{})
    else
        actions;
    for (acts_slice) |action| {
        const command = if (action == .object) litellm.strOf(action.object.get("command")) else "";
        const call_id = if (action == .object) litellm.strOf(action.object.get("tool_call_id")) else "";
        var args: std.json.ObjectMap = .empty;
        try args.put(alloc, "command", .{ .string = try alloc.dupe(u8, command) });
        var fc: std.json.ObjectMap = .empty;
        try fc.put(alloc, "type", .{ .string = "function_call" });
        try fc.put(alloc, "name", .{ .string = "bash" });
        try fc.put(alloc, "call_id", .{ .string = try alloc.dupe(u8, call_id) });
        try fc.put(alloc, "arguments", .{ .string = try template_tojson(alloc, .{ .object = args }) });
        try output.append(.{ .object = fc });
    }
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "object", .{ .string = "response" });
    try o.put(alloc, "status", .{ .string = "completed" });
    try o.put(alloc, "output", .{ .array = output });
    try o.put(alloc, "extra", blk: {
        var extra: std.json.ObjectMap = .empty;
        const acts_value: Value = if (@TypeOf(actions) == Value) actions else blk_arr: {
            var arr = std.json.Array.init(alloc);
            for (acts_slice) |item| try arr.append(item);
            break :blk_arr Value{ .array = arr };
        };
        try extra.put(alloc, "actions", try serialize_mod.deepCopy(alloc, acts_value));
        try extra.put(alloc, "cost", .{ .float = 1.0 });
        try extra.put(alloc, "timestamp", nowFloat());
        break :blk Value{ .object = extra };
    });
    return .{ .object = o };
}

const template_mod = @import("../template.zig");

fn template_tojson(alloc: std.mem.Allocator, v: Value) ![]const u8 {
    return template_mod.tojson(alloc, v);
}

fn errFromName(name: []const u8) anyerror {
    if (std.mem.eql(u8, name, "FormatError")) return error.FormatError;
    if (std.mem.eql(u8, name, "KeyboardInterrupt")) return error.KeyboardInterrupt;
    if (std.mem.eql(u8, name, "CalculationBoom")) return error.CalculationBoom;
    if (std.mem.eql(u8, name, "Submitted")) return error.Submitted;
    if (std.mem.eql(u8, name, "LimitsExceeded")) return error.LimitsExceeded;
    if (std.mem.eql(u8, name, "TimeExceeded")) return error.TimeExceeded;
    if (std.mem.eql(u8, name, "UserInterruption")) return error.UserInterruption;
    if (std.mem.eql(u8, name, "UserNewTask")) return error.UserNewTask;
    if (std.mem.eql(u8, name, "UserRejection")) return error.UserRejection;
    if (std.mem.eql(u8, name, "RepeatedFormatError")) return error.RepeatedFormatError;
    if (std.mem.eql(u8, name, "ContextWindowExceededError")) return error.ContextWindowExceededError;
    return error.UnknownModelError;
}

fn sleepSeconds(sec: f64) void {
    const alloc = std.heap.page_allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    const io = threaded.io();
    const ns: u64 = @intFromFloat(sec * @as(f64, std.time.ns_per_s));
    std.Io.sleep(io, std.Io.Duration.fromNanoseconds(@intCast(ns)), .awake) catch {};
}

pub const DeterministicConfig = struct {
    model_name: []const u8 = "deterministic",
    cost_per_call: f64 = 1.0,
    observation_template: []const u8 = default_observation_template,
    multimodal_regex: []const u8 = "",
    outputs: []const Value = &.{},

    pub fn fromValue(alloc: std.mem.Allocator, v: Value) !DeterministicConfig {
        if (v != .object) return .{};
        const o = v.object;
        var outputs: []const Value = &.{};
        if (o.get("outputs")) |outs| {
            if (outs == .array) outputs = outs.array.items;
        }
        const obs = litellm.strOf(o.get("observation_template"));
        return .{
            .model_name = try alloc.dupe(u8, litellm.strOf(o.get("model_name"))),
            .cost_per_call = litellm.floatOf(o.get("cost_per_call")) orelse 1.0,
            .observation_template = try alloc.dupe(u8, if (obs.len > 0) obs else default_observation_template),
            .multimodal_regex = try alloc.dupe(u8, litellm.strOf(o.get("multimodal_regex"))),
            .outputs = outputs,
        };
    }
};

fn DeterministicGen() type {
    return struct {
        const Self = @This();
        config: DeterministicConfig,
        idx: usize = 0,
        /// Mensajes de la última query. Es una captura para los contratos que
        /// verifican qué viaja de verdad al proveedor; no se copia ni se cobra.
        last_messages: []const Value = &.{},

        pub const Options = DeterministicConfig;

        pub fn init(alloc: std.mem.Allocator, opts: Options) !Self {
            var outputs = try alloc.alloc(Value, opts.outputs.len);
            for (opts.outputs, 0..) |o, i| outputs[i] = try serialize_mod.deepCopy(alloc, o);
            return .{
                .config = .{
                    .model_name = try alloc.dupe(u8, opts.model_name),
                    .cost_per_call = opts.cost_per_call,
                    .observation_template = try alloc.dupe(u8, opts.observation_template),
                    .multimodal_regex = try alloc.dupe(u8, opts.multimodal_regex),
                    .outputs = outputs,
                },
            };
        }

        /// query: recorre outputs; /sleep y /warning consumen sin cobrar;
        /// {raise:{error,messages}} propaga el interrupt.
        pub fn query(self: *const Self, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
            @constCast(self).last_messages = messages;
            while (self.idx < self.config.outputs.len) {
                const out = self.config.outputs[self.idx];
                @constCast(self).idx += 1;
                var special = false;
                for (litellm.actionsOf(out)) |action| {
                    if (action != .object) continue;
                    if (action.object.get("raise")) |raise_spec| {
                        if (raise_spec == .object) {
                            const err_name = litellm.strOf(raise_spec.object.get("error"));
                            var msgs: []const Value = &.{};
                            if (raise_spec.object.get("messages")) |m| {
                                if (m == .array) msgs = m.array.items;
                            }
                            const err = errFromName(err_name);
                            ib.set(.{ .err = err, .messages = msgs });
                            return err;
                        }
                    }
                    const command = litellm.strOf(action.object.get("command"));
                    if (std.mem.startsWith(u8, command, "/sleep")) {
                        const secs = std.fmt.parseFloat(f64, std.mem.trim(u8, command["/sleep".len..], " ")) catch 0;
                        sleepSeconds(secs);
                        special = true;
                    } else if (std.mem.startsWith(u8, command, "/warning")) {
                        special = true;
                    }
                }
                if (special) continue;
                try models_mod.globalStats().add(alloc, self.config.cost_per_call);
                return serialize_mod.deepCopy(alloc, out);
            }
            return error.NoMoreOutputs;
        }
    };
}

pub const DeterministicModel = struct {
    base: DeterministicGen(),

    pub const Options = DeterministicConfig;

    pub fn init(alloc: std.mem.Allocator, opts: Options) !*DeterministicModel {
        const self = try alloc.create(DeterministicModel);
        self.* = .{ .base = try DeterministicGen().init(alloc, opts) };
        return self;
    }

    pub fn query(self: *const DeterministicModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        return self.base.query(alloc, messages, ib);
    }

    pub fn formatMessage(self: *const DeterministicModel, alloc: std.mem.Allocator, role: []const u8, content: []const u8, extra: ?Value) !Value {
        var msg: std.json.ObjectMap = .empty;
        try msg.put(alloc, "role", .{ .string = try alloc.dupe(u8, role) });
        try msg.put(alloc, "content", .{ .string = try alloc.dupe(u8, content) });
        if (extra) |x| try msg.put(alloc, "extra", x);
        var msg_v = Value{ .object = msg };
        if (self.base.config.multimodal_regex.len > 0) {
            msg_v = try multimodal.expandMultimodalContent(alloc, msg_v, self.base.config.multimodal_regex);
        }
        return msg_v;
    }

    pub fn formatObservationMessages(self: *const DeterministicModel, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) ![]Value {
        _ = message;
        return actions_text.formatObservationMessages(alloc, outputs, litellm.templateOverride(template_vars) orelse self.base.config.observation_template, template_vars, self.base.config.multimodal_regex);
    }

    pub fn getTemplateVars(self: *const DeterministicModel, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "model_name", .{ .string = self.base.config.model_name });
        try vars.put(alloc, "cost_per_call", .{ .float = self.base.config.cost_per_call });
        try vars.put(alloc, "outputs", .{ .string = "..." });
        try vars.put(alloc, "observation_template", .{ .string = self.base.config.observation_template });
        try vars.put(alloc, "multimodal_regex", .{ .string = self.base.config.multimodal_regex });
        var outs = std.json.Array.init(alloc);
        for (self.base.config.outputs) |o| try outs.append(o);
        try vars.put(alloc, "outputs", .{ .array = outs });
        return .{ .object = vars };
    }

    pub fn serialize(self: *const DeterministicModel, alloc: std.mem.Allocator) !Value {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = self.base.config.model_name });
        try model.put(alloc, "cost_per_call", .{ .float = self.base.config.cost_per_call });
        try model.put(alloc, "observation_template", .{ .string = self.base.config.observation_template });
        try model.put(alloc, "multimodal_regex", .{ .string = self.base.config.multimodal_regex });
        var outs = std.json.Array.init(alloc);
        for (self.base.config.outputs) |o| try outs.append(o);
        try model.put(alloc, "outputs", .{ .array = outs });
        return litellm.modelType(alloc, "minisweagent.models.test_models.DeterministicModel", model);
    }

    pub fn interface(self: *DeterministicModel) models_mod.Model {
        return .{ .deterministic = self };
    }
};

pub const DeterministicToolcallModel = struct {
    base: DeterministicGen(),

    pub const Options = DeterministicConfig;

    pub fn init(alloc: std.mem.Allocator, opts: Options) !*DeterministicToolcallModel {
        const self = try alloc.create(DeterministicToolcallModel);
        self.* = .{ .base = try DeterministicGen().init(alloc, opts) };
        return self;
    }

    pub fn query(self: *const DeterministicToolcallModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        return self.base.query(alloc, messages, ib);
    }

    pub fn formatObservationMessages(self: *const DeterministicToolcallModel, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) ![]Value {
        return actions_toolcall.formatToolcallObservationMessages(alloc, litellm.actionsOf(message), outputs, litellm.templateOverride(template_vars) orelse self.base.config.observation_template, template_vars, self.base.config.multimodal_regex);
    }

    pub fn getTemplateVars(self: *const DeterministicToolcallModel, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "model_name", .{ .string = self.base.config.model_name });
        try vars.put(alloc, "cost_per_call", .{ .float = self.base.config.cost_per_call });
        return .{ .object = vars };
    }

    pub fn serialize(self: *const DeterministicToolcallModel, alloc: std.mem.Allocator) !Value {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = self.base.config.model_name });
        try model.put(alloc, "cost_per_call", .{ .float = self.base.config.cost_per_call });
        try model.put(alloc, "observation_template", .{ .string = self.base.config.observation_template });
        try model.put(alloc, "multimodal_regex", .{ .string = self.base.config.multimodal_regex });
        var outs = std.json.Array.init(alloc);
        for (self.base.config.outputs) |o| try outs.append(o);
        try model.put(alloc, "outputs", .{ .array = outs });
        return litellm.modelType(alloc, "minisweagent.models.test_models.DeterministicToolcallModel", model);
    }

    pub fn interface(self: *DeterministicToolcallModel) models_mod.Model {
        return .{ .deterministic_toolcall = self };
    }
};

pub const DeterministicResponseAPIToolcallModel = struct {
    base: DeterministicGen(),

    pub const Options = DeterministicConfig;

    pub fn init(alloc: std.mem.Allocator, opts: Options) !*DeterministicResponseAPIToolcallModel {
        const self = try alloc.create(DeterministicResponseAPIToolcallModel);
        self.* = .{ .base = try DeterministicGen().init(alloc, opts) };
        return self;
    }

    pub fn query(self: *const DeterministicResponseAPIToolcallModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        return self.base.query(alloc, messages, ib);
    }

    pub fn formatObservationMessages(self: *const DeterministicResponseAPIToolcallModel, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) ![]Value {
        return actions_toolcall_response.formatToolcallObservationMessages(alloc, litellm.actionsOf(message), outputs, litellm.templateOverride(template_vars) orelse self.base.config.observation_template, template_vars, "");
    }

    pub fn getTemplateVars(self: *const DeterministicResponseAPIToolcallModel, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "model_name", .{ .string = self.base.config.model_name });
        try vars.put(alloc, "cost_per_call", .{ .float = self.base.config.cost_per_call });
        return .{ .object = vars };
    }

    pub fn serialize(self: *const DeterministicResponseAPIToolcallModel, alloc: std.mem.Allocator) !Value {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = self.base.config.model_name });
        try model.put(alloc, "cost_per_call", .{ .float = self.base.config.cost_per_call });
        try model.put(alloc, "observation_template", .{ .string = self.base.config.observation_template });
        try model.put(alloc, "multimodal_regex", .{ .string = self.base.config.multimodal_regex });
        var outs = std.json.Array.init(alloc);
        for (self.base.config.outputs) |o| try outs.append(o);
        try model.put(alloc, "outputs", .{ .array = outs });
        return litellm.modelType(alloc, "minisweagent.models.test_models.DeterministicResponseAPIToolcallModel", model);
    }

    pub fn interface(self: *DeterministicResponseAPIToolcallModel) models_mod.Model {
        return .{ .deterministic_response = self };
    }
};
