//! Clon de minisweagent/run/mini.py (buildConfig y piezas puras).
const std = @import("std");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;
const config_mod = @import("../config.zig");
const serialize_mod = @import("../serialize.zig");
const miniswe = @import("../../miniswe.zig");

pub const DEFAULT_OUTPUT_FILENAME = "last_mini_run.traj.json";

pub fn defaultOutputPath(alloc: std.mem.Allocator, env: *EnvMap) ![]const u8 {
    const dir = try miniswe.globalConfigDir(alloc, env);
    return try std.fmt.allocPrint(alloc, "{s}/" ++ DEFAULT_OUTPUT_FILENAME, .{dir});
}

pub fn defaultConfigSpecs(alloc: std.mem.Allocator, env: *EnvMap) ![]const []const u8 {
    var out = try alloc.alloc([]const u8, 1);
    if (env.get("MSWEA_MINI_CONFIG_PATH")) |p| {
        out[0] = try alloc.dupe(u8, p);
    } else {
        out[0] = "mini";
    }
    return out;
}

pub const BuildConfigOptions = struct {
    config_specs: ?[]const []const u8 = null,
    model_name: ?[]const u8 = null,
    model_class: ?[]const u8 = null,
    agent_class: ?[]const u8 = null,
    environment_class: ?[]const u8 = null,
    task: ?[]const u8 = null,
    yolo: bool = false,
    cost_limit: ?f64 = null,
    output: ?[]const u8 = null,
    exit_immediately: bool = false,
};

pub fn buildConfig(alloc: std.mem.Allocator, opts: BuildConfigOptions, env: *EnvMap) !Value {
    const specs = opts.config_specs orelse try defaultConfigSpecs(alloc, env);
    var base: ?Value = null;
    const base_ptr = &base;
    for (specs) |spec| {
        const c = try config_mod.getConfigFromSpec(alloc, spec, env);
        if (base == null) {
            base_ptr.* = c;
        } else {
            base_ptr.* = try serialize_mod.recursiveMerge(alloc, &[_]?Value{ base, c });
        }
    }
    const config = base orelse Value{ .object = std.json.ObjectMap.empty };

    var ov: std.json.ObjectMap = .empty;
    var agent: std.json.ObjectMap = .empty;
    if (opts.yolo) {
        try agent.put(alloc, "mode", .{ .string = "yolo" });
    }
    if (opts.cost_limit) |cl| {
        try agent.put(alloc, "cost_limit", .{ .float = cl });
    }
    const out = opts.output orelse try defaultOutputPath(alloc, env);
    try agent.put(alloc, "output_path", .{ .string = out });
    if (opts.exit_immediately) {
        try agent.put(alloc, "confirm_exit", .{ .bool = false });
    }
    if (opts.agent_class) |ac| {
        try agent.put(alloc, "agent_class", .{ .string = ac });
    }
    if (agent.count() > 0) {
        try ov.put(alloc, "agent", .{ .object = agent });
    }
    if (opts.model_name) |mn| {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_name", .{ .string = mn });
        if (opts.model_class) |mc| {
            try model.put(alloc, "model_class", .{ .string = mc });
        }
        try ov.put(alloc, "model", .{ .object = model });
    } else if (opts.model_class) |mc| {
        var model: std.json.ObjectMap = .empty;
        try model.put(alloc, "model_class", .{ .string = mc });
        try ov.put(alloc, "model", .{ .object = model });
    }
    if (opts.environment_class) |ec| {
        var environment: std.json.ObjectMap = .empty;
        try environment.put(alloc, "environment_class", .{ .string = ec });
        try ov.put(alloc, "environment", .{ .object = environment });
    }
    // run: {"task": task o UNSET} -> run queda presente (posiblemente vacío)
    var run: std.json.ObjectMap = .empty;
    if (opts.task) |t| {
        try run.put(alloc, "task", .{ .string = t });
    } else {
        try run.put(alloc, "task", serialize_mod.unset());
    }
    try ov.put(alloc, "run", .{ .object = run });

    return serialize_mod.recursiveMerge(alloc, &[_]?Value{ config, .{ .object = ov } });
}

pub fn helpText() []const u8 {
    return "Usage: mini [OPTIONS]\n" ++
        "\n" ++
        "  Run mini-SWE-agent in your local environment.\n" ++
        "\n" ++
        "  More information about the usage: https://mini-swe-agent.com/latest/usage/mini/\n" ++
        "\n" ++
        "Options:\n" ++
        "  -m, --model TEXT\n" ++
        "  --model-class TEXT\n" ++
        "  --agent-class TEXT\n" ++
        "  --environment-class TEXT\n" ++
        "  -t, --task TEXT\n" ++
        "  -y, --yolo\n" ++
        "  -l, --cost-limit FLOAT\n" ++
        "  -c, --config TEXT (repeatable)\n" ++
        "  -o, --output TEXT\n" ++
        "  --exit-immediately\n" ++
        "  --version\n";
}
