//! Clon de minisweagent/models/extra/roulette.py.
const std = @import("std");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;
const serialize_mod = @import("../serialize.zig");
const exceptions = @import("../exceptions.zig");
const models_mod = @import("../models.zig");
const litellm = @import("litellm.zig");
const actions_text = @import("actions_text.zig");
const fsutil = @import("../fsutil.zig");

fn buildSubs(alloc: std.mem.Allocator, model_kwargs: Value, env: ?*const EnvMap) ![]models_mod.Model {
    var list: std.ArrayList(models_mod.Model) = .empty;
    if (model_kwargs != .array) return list.items;
    for (model_kwargs.array.items) |cfg| {
        if (cfg != .object) continue;
        var cfg_copy = cfg;
        const m = models_mod.getModel(alloc, null, &cfg_copy, env, .{}) catch continue;
        try list.append(alloc, m);
    }
    return list.items;
}

fn subName(model_kwargs: Value, i: usize) []const u8 {
    if (model_kwargs != .array or i >= model_kwargs.array.items.len) return "";
    const cfg = model_kwargs.array.items[i];
    if (cfg != .object) return "";
    return litellm.strOf(cfg.object.get("model_name"));
}

pub const RouletteModel = struct {
    model_name: []const u8 = "roulette",
    model_kwargs: Value,
    models: []models_mod.Model,
    n_calls: u64 = 0,

    pub fn init(alloc: std.mem.Allocator, model_kwargs: Value, env: ?*const EnvMap) !RouletteModel {
        return .{
            .model_kwargs = try serialize_mod.deepCopy(alloc, model_kwargs),
            .models = try buildSubs(alloc, model_kwargs, env),
        };
    }

    pub fn query(self: *const RouletteModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        const i: usize = if (self.models.len == 0) return error.NoSubmodels else @intCast(fsutil.randomU32() % @as(u32, @intCast(self.models.len)));
        var msg = try self.models[i].query(alloc, messages, ib);
        const chosen = subName(self.model_kwargs, i);
        if (msg == .object) {
            try msg.object.put(alloc, "model_name", .{ .string = try alloc.dupe(u8, chosen) });
        }
        @constCast(self).n_calls += 1;
        return msg;
    }

    pub fn nCalls(self: *const RouletteModel) u64 {
        return self.n_calls;
    }

    pub fn formatObservationMessages(self: *const RouletteModel, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) ![]Value {
        _ = self;
        _ = message;
        return actions_text.formatObservationMessages(alloc, outputs, litellm.DEFAULT_OBSERVATION_TEMPLATE, template_vars, "");
    }

    pub fn getTemplateVars(self: *const RouletteModel, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "model_name", .{ .string = self.model_name });
        try vars.put(alloc, "model_kwargs", self.model_kwargs);
        return .{ .object = vars };
    }

    pub fn serialize(self: *const RouletteModel, alloc: std.mem.Allocator) !Value {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = self.model_name });
        try model.put(alloc, "model_kwargs", self.model_kwargs);
        return litellm.modelType(alloc, "minisweagent.models.extra.roulette.RouletteModel", model);
    }

    pub fn interface(self: *const RouletteModel) models_mod.Model {
        return models_mod.Model{ .roulette = self.* };
    }
};

pub const InterleavingModel = struct {
    model_name: []const u8 = "interleaving",
    model_kwargs: Value,
    models: []models_mod.Model,
    sequence: ?[]const i64,
    n_calls: u64 = 0,

    pub fn init(alloc: std.mem.Allocator, model_kwargs: Value, env: ?*const EnvMap, sequence: ?[]const i64) !InterleavingModel {
        return .{
            .model_kwargs = try serialize_mod.deepCopy(alloc, model_kwargs),
            .models = try buildSubs(alloc, model_kwargs, env),
            .sequence = sequence,
        };
    }

    fn pick(self: *const InterleavingModel) usize {
        const n = self.n_calls;
        if (self.sequence) |seq| {
            if (seq.len == 0) return 0;
            const idx = seq[@intCast(n % seq.len)];
            if (idx >= 0 and @as(usize, @intCast(idx)) < self.models.len) {
                return @intCast(idx);
            }
            return 0;
        }
        if (self.models.len == 0) return 0;
        return @intCast(n % self.models.len);
    }

    pub fn query(self: *const InterleavingModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        const i = self.pick();
        var msg = try self.models[i].query(alloc, messages, ib);
        const chosen = subName(self.model_kwargs, i);
        if (msg == .object) {
            try msg.object.put(alloc, "model_name", .{ .string = try alloc.dupe(u8, chosen) });
        }
        @constCast(self).n_calls += 1;
        return msg;
    }

    pub fn nCalls(self: *const InterleavingModel) u64 {
        return self.n_calls;
    }

    pub fn formatObservationMessages(self: *const InterleavingModel, alloc: std.mem.Allocator, message: Value, outputs: []const Value, template_vars: ?Value) ![]Value {
        _ = self;
        _ = message;
        return actions_text.formatObservationMessages(alloc, outputs, litellm.DEFAULT_OBSERVATION_TEMPLATE, template_vars, "");
    }

    pub fn getTemplateVars(self: *const InterleavingModel, alloc: std.mem.Allocator) !Value {
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "model_name", .{ .string = self.model_name });
        try vars.put(alloc, "model_kwargs", self.model_kwargs);
        return .{ .object = vars };
    }

    pub fn serialize(self: *const InterleavingModel, alloc: std.mem.Allocator) !Value {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = self.model_name });
        try model.put(alloc, "model_kwargs", self.model_kwargs);
        return litellm.modelType(alloc, "minisweagent.models.extra.roulette.InterleavingModel", model);
    }

    pub fn interface(self: *const InterleavingModel) models_mod.Model {
        return models_mod.Model{ .interleaving = self.* };
    }
};
