//! Clon de minisweagent/run/benchmarks/swebench_single.py (piezas puras).
const std = @import("std");
const fsutil = @import("../fsutil.zig");
const default_agent = @import("../agents/default.zig");
const environments = @import("../environments.zig");
const models_mod = @import("../models.zig");
const Value = std.json.Value;
const EnvMap = std.process.Environ.Map;
const config_mod = @import("../config.zig");
const serialize_mod = @import("../serialize.zig");
const litellm = @import("../models/litellm.zig");

pub const DEFAULT_OUTPUT_FILENAME = "last_swebench_single_run.traj.json";

const miniswe = @import("../../miniswe.zig");

pub fn defaultOutputPath(alloc: std.mem.Allocator, env: *EnvMap) ![]const u8 {
    const dir = try miniswe.globalConfigDir(alloc, env);
    return try std.fmt.allocPrint(alloc, "{s}/" ++ DEFAULT_OUTPUT_FILENAME, .{dir});
}

pub fn selectInstance(alloc: std.mem.Allocator, instances: []const Value, spec: []const u8) !Value {
    // spec numerico: indice sobre los ids ORDENADOS
    if (std.fmt.parseInt(usize, spec, 10)) |idx| {
        var ids: std.ArrayList([]const u8) = .empty;
        defer ids.deinit(alloc);
        for (instances) |v| {
            try ids.append(alloc, litellm.strOf(v.object.get("instance_id")));
        }
        std.mem.sort([]const u8, ids.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        if (idx >= ids.items.len) return error.InstanceNotFound;
        const want = ids.items[idx];
        for (instances) |v| {
            if (std.mem.eql(u8, litellm.strOf(v.object.get("instance_id")), want)) return v;
        }
        return error.InstanceNotFound;
    } else |_| {}
    for (instances) |v| {
        if (std.mem.eql(u8, litellm.strOf(v.object.get("instance_id")), spec)) return v;
    }
    return error.InstanceNotFound;
}

pub const BuildConfigOptions = struct {
    config_specs: []const []const u8 = &.{"swebench"},
    yolo: bool = false,
    cost_limit: ?f64 = null,
    exit_immediately: bool = false,
    output: ?[]const u8 = null,
    model_name: ?[]const u8 = null,
    model_class: ?[]const u8 = null,
    agent_class: ?[]const u8 = null,
    environment_class: ?[]const u8 = null,
};

pub fn buildConfig(alloc: std.mem.Allocator, opts: BuildConfigOptions, env: *EnvMap) !Value {
    var base: ?Value = null;
    const base_ptr = &base;
    for (opts.config_specs) |spec| {
        const c = try config_mod.getConfigFromSpec(alloc, spec, env);
        if (base == null) {
            base_ptr.* = c;
        } else {
            base_ptr.* = try serialize_mod.recursiveMerge(alloc, &[_]?Value{ base, c });
        }
    }
    const config = base orelse Value{ .object = std.json.ObjectMap.empty };

    // overrides con semantica UNSET (los null se descartan en el merge)
    var ov: std.json.ObjectMap = .empty;
    var agent: std.json.ObjectMap = .empty;
    if (opts.yolo) {
        try agent.put(alloc, "mode", .{ .string = "yolo" });
    }
    if (opts.cost_limit) |cl| {
        try agent.put(alloc, "cost_limit", .{ .float = cl });
    }
    if (opts.exit_immediately) {
        try agent.put(alloc, "confirm_exit", .{ .bool = false });
    }
    const out = opts.output orelse try defaultOutputPath(alloc, env);
    try agent.put(alloc, "output_path", .{ .string = out });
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
    return serialize_mod.recursiveMerge(alloc, &[_]?Value{ config, .{ .object = ov } });
}

pub fn helpText() []const u8 {
    return "Usage: swebench-single [OPTIONS]\n" ++
        "Run mini-swe-agent on a single SWE-bench instance.\n" ++
        "Options:\n" ++
        "  --subset TEXT\n" ++
        "  --split TEXT\n" ++
        "  --instance TEXT\n" ++
        "  -m, --model-name TEXT\n" ++
        "  --model-class TEXT\n" ++
        "  --agent-class TEXT\n" ++
        "  -y, --yolo\n" ++
        "  -l, --cost-limit FLOAT\n" ++
        "  -c, --config TEXT (repeatable)\n" ++
        "  --exit-immediately\n" ++
        "  -o, --output-path TEXT\n";
}

// ---------- run_single (swebench_single.py main) ----------

pub const RunSingleOptions = struct {
    instances: []const Value,
    instance_spec: []const u8,
    output_path: []const u8,
    config_specs: []const []const u8,
    environment_class: []const u8 = "",
    environment_extra: Value = .{ .null = {} },
    env_map: ?*std.process.Environ.Map = null,
};

pub const RunSingleResult = struct {
    instance_id: []const u8,
};

/// Ejecuta una instancia unica: seleccion, config desde specs, entorno
/// (reglas de imagen de swebench), agente y corrida con el problema como task.
/// El agente default guarda la trayectoria en output_path.
pub fn runSingleWithInstances(alloc: std.mem.Allocator, opts: RunSingleOptions) !RunSingleResult {
    const instance = try selectInstance(alloc, opts.instances, opts.instance_spec);
    const instance_id = litellm.strOf(instance.object.get("instance_id"));

    var fallback_env: ?std.process.Environ.Map = null;
    if (opts.env_map == null) fallback_env = std.process.Environ.Map.init(alloc);
    defer if (fallback_env) |*fe| fe.deinit();
    const env_ptr: *std.process.Environ.Map = opts.env_map orelse &fallback_env.?;
    var config = try buildConfig(alloc, .{
        .config_specs = opts.config_specs,
        .output = opts.output_path,
        .environment_class = if (opts.environment_class.len > 0) opts.environment_class else null,
    }, env_ptr);
    _ = &config;

    // extras de entorno del caller (cwd, etc.) sobre la seccion environment
    if (opts.environment_extra == .object) {
        var env_obj: std.json.ObjectMap = .empty;
        if (config == .object) {
            if (config.object.get("environment")) |ev| {
                if (ev == .object) env_obj = ev.object;
            }
        }
        var it = opts.environment_extra.object.iterator();
        while (it.next()) |e| try env_obj.put(alloc, e.key_ptr.*, e.value_ptr.*);
        if (config != .object) config = .{ .object = std.json.ObjectMap.empty };
        try config.object.put(alloc, "environment", .{ .object = env_obj });
    }
    if (opts.environment_class.len > 0) {
        if (config != .object) config = .{ .object = std.json.ObjectMap.empty };
        var env_obj: std.json.ObjectMap = .empty;
        if (config.object.get("environment")) |ev| {
            if (ev == .object) env_obj = ev.object;
        }
        try env_obj.put(alloc, "environment_class", .{ .string = opts.environment_class });
        try config.object.put(alloc, "environment", .{ .object = env_obj });
    }

    const empty_obj = Value{ .object = std.json.ObjectMap.empty };
    const swebench_mod = @import("swebench.zig");
    const env_cfg = try swebench_mod.sbEnvironmentConfig(alloc, config, instance);
    const environment = try environments.getEnvironment(alloc, env_cfg, "docker", opts.env_map, null);

    const model_cfg = if (config == .object) config.object.get("model") orelse empty_obj else empty_obj;
    var model_cfg_v = model_cfg;
    if (model_cfg_v != .object) model_cfg_v = empty_obj;
    const model = try models_mod.getModel(alloc, null, &model_cfg_v, opts.env_map, .{});

    const agent_cfg_val = if (config == .object) config.object.get("agent") orelse empty_obj else empty_obj;
    var agent_cfg = try default_agent.AgentConfig.fromValue(alloc, agent_cfg_val);
    agent_cfg.output_path = opts.output_path;
    const agent = try default_agent.DefaultAgent.init(alloc, model, environment, agent_cfg);
    _ = try agent.run(alloc, litellm.strOf(instance.object.get("problem_statement")), null);
    return .{ .instance_id = try alloc.dupe(u8, instance_id) };
}
