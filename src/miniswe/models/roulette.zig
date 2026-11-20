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

const SubModel = struct {
    model: models_mod.Model,
    name: []const u8,
};

const SharedState = struct {
    subs: []SubModel,
    n_calls: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

fn buildState(alloc: std.mem.Allocator, model_kwargs: Value, env: ?*const EnvMap) !*SharedState {
    var list: std.ArrayList(SubModel) = .empty;
    if (model_kwargs == .array) {
        for (model_kwargs.array.items) |cfg| {
            if (cfg != .object) continue;
            var cfg_copy = cfg;
            const m = models_mod.getModel(alloc, null, &cfg_copy, env, .{}) catch continue;
            const name = litellm.strOf(cfg.object.get("model_name"));
            try list.append(alloc, .{
                .model = m,
                .name = try alloc.dupe(u8, name),
            });
        }
    }
    const state = try alloc.create(SharedState);
    state.* = .{ .subs = try list.toOwnedSlice(alloc) };
    return state;
}

pub const RouletteModel = struct {
    model_name: []const u8 = "roulette",
    model_kwargs: Value,
    state: *SharedState,

    pub fn init(alloc: std.mem.Allocator, model_kwargs: Value, env: ?*const EnvMap) !RouletteModel {
        return .{
            .model_kwargs = try serialize_mod.deepCopy(alloc, model_kwargs),
            .state = try buildState(alloc, model_kwargs, env),
        };
    }

    pub fn query(self: *const RouletteModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        const subs = self.state.subs;
        if (subs.len == 0) return error.NoSubmodels;
        const i: usize = @intCast(fsutil.randomU32() % @as(u32, @intCast(subs.len)));
        var msg = try subs[i].model.query(alloc, messages, ib);
        if (msg == .object) {
            try msg.object.put(alloc, "model_name", .{ .string = try alloc.dupe(u8, subs[i].name) });
        }
        _ = self.state.n_calls.fetchAdd(1, .monotonic);
        return msg;
    }

    pub fn nCalls(self: *const RouletteModel) u64 {
        return self.state.n_calls.load(.monotonic);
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
    state: *SharedState,
    sequence: ?[]const i64,

    pub fn init(alloc: std.mem.Allocator, model_kwargs: Value, env: ?*const EnvMap, sequence: ?[]const i64) !InterleavingModel {
        return .{
            .model_kwargs = try serialize_mod.deepCopy(alloc, model_kwargs),
            .state = try buildState(alloc, model_kwargs, env),
            .sequence = sequence,
        };
    }

    fn pick(self: *const InterleavingModel) !usize {
        const subs = self.state.subs;
        if (subs.len == 0) return error.NoSubmodels;
        const n = self.state.n_calls.load(.monotonic);
        if (self.sequence) |seq| {
            if (seq.len == 0) return 0;
            const idx = seq[@intCast(n % seq.len)];
            if (idx >= 0 and @as(usize, @intCast(idx)) < subs.len) {
                return @intCast(idx);
            }
            return 0;
        }
        return @intCast(n % subs.len);
    }

    pub fn query(self: *const InterleavingModel, alloc: std.mem.Allocator, messages: []const Value, ib: *const exceptions.InterruptBuffer) anyerror!Value {
        const subs = self.state.subs;
        const i = try self.pick();
        var msg = try subs[i].model.query(alloc, messages, ib);
        if (msg == .object) {
            try msg.object.put(alloc, "model_name", .{ .string = try alloc.dupe(u8, subs[i].name) });
        }
        _ = self.state.n_calls.fetchAdd(1, .monotonic);
        return msg;
    }

    pub fn nCalls(self: *const InterleavingModel) u64 {
        return self.state.n_calls.load(.monotonic);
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
