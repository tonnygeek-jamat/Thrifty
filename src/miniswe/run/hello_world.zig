//! Clon de minisweagent/run/hello_world.py.
const std = @import("std");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;
const config_mod = @import("../config.zig");
const models_mod = @import("../models.zig");
const environments = @import("../environments.zig");
const default_agent = @import("../agents/default.zig");
const litellm = @import("../models/litellm.zig");

pub const TASK_PROMPT_TEXT = "Task/problem statement";
pub const MODEL_PROMPT_TEXT = "What model do you want to use?";

pub fn resolveModelName(env: *EnvMap) ?[]const u8 {
    return env.get("MSWEA_MODEL_NAME");
}

pub fn helloWorld(
    alloc: std.mem.Allocator,
    task: []const u8,
    model_name: []const u8,
    env: *EnvMap,
    runtime: litellm.Runtime,
) !*default_agent.DefaultAgent {
    const full = try config_mod.getConfigFromSpec(alloc, "default", env);
    const model_cfg = if (full == .object) full.object.get("model") orelse Value{ .object = std.json.ObjectMap.empty } else Value{ .object = std.json.ObjectMap.empty };
    var mc = model_cfg;
    if (mc != .object) {
        mc = .{ .object = std.json.ObjectMap.empty };
    }
    try mc.object.put(alloc, "model_name", .{ .string = try alloc.dupe(u8, model_name) });
    const model = try models_mod.getModel(alloc, null, &mc, env, .{});
    // runtime del litellm model
    switch (model) {
        .litellm => |m| m.runtime = runtime,
        .litellm_textbased => |m| m.inner.runtime = runtime,
        else => {},
    }
    const environment = try environments.getEnvironment(alloc, if (full == .object) full.object.get("environment") orelse Value{ .object = std.json.ObjectMap.empty } else Value{ .object = std.json.ObjectMap.empty }, "local", env, null);
    const agent_cfg = try default_agent.AgentConfig.fromValue(alloc, if (full == .object) full.object.get("agent") orelse Value{ .object = std.json.ObjectMap.empty } else Value{ .object = std.json.ObjectMap.empty });
    const agent = try default_agent.DefaultAgent.init(alloc, model, environment, agent_cfg);
    _ = try agent.run(alloc, task, null);
    return agent;
}
