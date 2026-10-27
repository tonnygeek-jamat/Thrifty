//! Clon de minisweagent/agents/__init__.py.
const std = @import("std");
const Value = std.json.Value;
pub const default = @import("agents/default.zig");
pub const interactive = @import("agents/interactive.zig");
const models_mod = @import("models.zig");
const environments = @import("environments.zig");

pub const AGENT_SHORTCUTS = [_][]const u8{ "default", "interactive" };

pub const AgentKind = enum { default, interactive };

pub fn resolveAgentClass(name: []const u8) error{UnknownAgent}!AgentKind {
    if (std.mem.eql(u8, name, "default") or name.len == 0) return .default;
    if (std.mem.eql(u8, name, "interactive")) return .interactive;
    return error.UnknownAgent;
}

pub const AgentInstance = union(enum) {
    default: *default.DefaultAgent,
    interactive: *interactive.InteractiveAgent,

    pub fn run(self: AgentInstance, alloc: std.mem.Allocator, task: []const u8) anyerror!Value {
        return switch (self) {
            .default => |a| a.run(alloc, task, null),
            .interactive => |a| a.run(alloc, task, null),
        };
    }

    pub fn save(self: AgentInstance, alloc: std.mem.Allocator, path: ?[]const u8, extra_dicts: []const Value) anyerror!Value {
        return switch (self) {
            .default => |a| a.save(alloc, path, extra_dicts),
            .interactive => |a| a.save(alloc, path, extra_dicts),
        };
    }
};

pub fn getAgent(
    alloc: std.mem.Allocator,
    model: models_mod.Model,
    environment: environments.Environment,
    config: Value,
    default_type: []const u8,
    io: ?interactive.IO,
) !AgentInstance {
    var class_str = default_type;
    if (config == .object) {
        if (config.object.get("agent_class")) |c| {
            if (c == .string) class_str = c.string;
        }
    }
    const kind = try resolveAgentClass(class_str);
    // config sin agent_class
    var kwargs: std.json.ObjectMap = .empty;
    if (config == .object) {
        var it = config.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "agent_class")) continue;
            try kwargs.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
    }
    const kv = Value{ .object = kwargs };
    return switch (kind) {
        .default => .{ .default = try default.DefaultAgent.init(alloc, model, environment, try default.AgentConfig.fromValue(alloc, kv)) },
        .interactive => .{ .interactive = try interactive.InteractiveAgent.init(alloc, model, environment, try interactive.InteractiveConfig.fromValue(alloc, kv), io orelse defaultIO()) },
    };
}

var default_io_ctx: u8 = 0;

fn defaultReadLine(_: *anyopaque, _: std.mem.Allocator) anyerror!?[]const u8 {
    return null;
}

fn defaultWrite(_: *anyopaque, _: []const u8) void {}

pub fn defaultIO() interactive.IO {
    return .{ .ctx = &default_io_ctx, .readLine = defaultReadLine, .write = defaultWrite, .interactive = false };
}
