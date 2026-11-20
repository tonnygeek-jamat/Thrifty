//! Clon de minisweagent/run/benchmarks/programbench.py (piezas puras).
const std = @import("std");
const Value = std.json.Value;
const fsutil = @import("../fsutil.zig");
const litellm = @import("../models/litellm.zig");
const default_agent = @import("../agents/default.zig");
const batch_progress = @import("batch_progress.zig");
const environments = @import("../environments.zig");
const models_mod = @import("../models.zig");
const serialize_mod = @import("../serialize.zig");

pub const IMAGE_TAG = "task_cleanroom_v6";

pub fn imageFor(alloc: std.mem.Allocator, instance: Value) ![]const u8 {
    const img = litellm.strOf(instance.object.get("image_name"));
    return std.fmt.allocPrint(alloc, "{s}:" ++ IMAGE_TAG, .{img});
}

pub fn defaultOutputDirName(alloc: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(alloc, "programbench_results_{d}", .{@as(u64, @intFromFloat(fsutil.nowF64()))});
}

fn isSafeInstanceId(id: []const u8) bool {
    if (id.len == 0) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    return std.mem.indexOfAny(u8, id, "/\\\x00") == null;
}

pub fn skipExisting(alloc: std.mem.Allocator, instances: []const Value, output_dir: []const u8, redo_existing: bool) ![]Value {
    if (redo_existing) {
        var all = try alloc.alloc(Value, instances.len);
        for (instances, 0..) |v, i| all[i] = v;
        return all;
    }
    var out: std.ArrayList(Value) = .empty;
    for (instances) |v| {
        const id = litellm.strOf(v.object.get("instance_id"));
        if (!isSafeInstanceId(id)) continue;
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}/submission.tar.gz", .{ output_dir, id });
        if (!fsutil.fileExists(alloc, path)) try out.append(alloc, v);
    }
    return out.items;
}

pub fn copySubmissionGuardText(alloc: std.mem.Allocator) ![]const u8 {
    const txt: []const u8 = "copy_submission requires a Docker environment with container_id (ProgramBench runs in a container).";
    return alloc.dupe(u8, txt);
}

pub fn copySubmission(alloc: std.mem.Allocator, env: environments.Environment, dest: []const u8) !void {
    switch (env) {
        .docker => |d| {
            const cid = d.containerId() orelse return error.CopySubmissionRequiresDocker;
            if (cid.len == 0) return error.CopySubmissionRequiresDocker;
            const src = try std.fmt.allocPrint(alloc, "{s}:/submission.tar.gz", .{cid});
            defer alloc.free(src);
            const res = try d.runner.call(d.runner.ctx, alloc, &.{ d.executable, "cp", src, dest }, d.opts.timeout);
            if (res.returncode != 0) return error.SubmissionCopyFailed;
        },
        else => return error.CopySubmissionRequiresDocker,
    }
}

pub const ProgramBenchAgent = struct {
    inner: *default_agent.DefaultAgent,
    messages: *std.ArrayList(Value),
    instance_id: []const u8,
    progress: batch_progress.RunBatchProgressManager,

    pub const Options = default_agent.AgentConfig;

    pub fn init(
        alloc: std.mem.Allocator,
        model: models_mod.Model,
        environment: environments.Environment,
        config: Options,
        progress: batch_progress.RunBatchProgressManager,
        instance_id: []const u8,
    ) !*ProgramBenchAgent {
        const self = try alloc.create(ProgramBenchAgent);
        const inner = try default_agent.DefaultAgent.init(alloc, model, environment, config);
        self.* = .{ .inner = inner, .messages = &inner.messages, .instance_id = try alloc.dupe(u8, instance_id), .progress = progress };
        return self;
    }

    /// serialize del DefaultAgent SIN raw_output (extra y extra.observations).
    pub fn serialize(self: *ProgramBenchAgent, alloc: std.mem.Allocator) !Value {
        const raw = try self.inner.serialize(alloc, &.{});
        var out = try serialize_mod.deepCopy(alloc, raw);
        if (out.object.getPtr("messages")) |msgs| {
            if (msgs.* == .array) {
                for (msgs.array.items) |*m| {
                    if (m.* != .object) continue;
                    if (m.object.getPtr("extra")) |extra| {
                        if (extra.* != .object) continue;
                        _ = extra.object.orderedRemove("raw_output");
                        if (extra.object.getPtr("observations")) |obs| {
                            if (obs.* == .array) {
                                for (obs.array.items) |*o| {
                                    if (o.* != .object) continue;
                                    _ = o.object.orderedRemove("raw_output");
                                }
                            }
                        }
                    }
                }
            }
        }
        return out;
    }
};

// ---------- process_instance (programbench.py) ----------

/// Procesa una instancia ProgramBench: entorno docker con la imagen de la
/// instancia, git config, agente con vars de instancia, trayectoria SIN
/// raw_output y copia de submission (error registrado si no hay contenedor).
pub fn processInstance(
    alloc: std.mem.Allocator,
    instance: Value,
    output_dir: []const u8,
    config: Value,
    mgr: *const batch_progress.RunBatchProgressManager,
    env_map: ?*std.process.Environ.Map,
) !void {
    const iid = litellm.strOf(instance.object.get("instance_id"));
    if (!isSafeInstanceId(iid)) return error.InvalidInstanceId;
    const instance_dir = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ output_dir, iid });
    fsutil.makeDirPath(alloc, instance_dir) catch {};
    const traj_path = try std.fmt.allocPrint(alloc, "{s}/{s}.traj.json", .{ instance_dir, iid });
    fsutil.deleteFile(alloc, traj_path) catch {};

    mgr.onInstanceStart(alloc, iid) catch {};
    mgr.updateInstanceStatus(alloc, iid, "Starting environment") catch {};

    // config por instancia: environment.image = {image_name}:{IMAGE_TAG}
    const empty_obj = Value{ .object = std.json.ObjectMap.empty };
    var inst_config = try @import("../serialize.zig").deepCopy(alloc, config);
    if (inst_config != .object) inst_config = .{ .object = std.json.ObjectMap.empty };
    const image = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ litellm.strOf(instance.object.get("image_name")), IMAGE_TAG });
    var env_section = if (inst_config.object.get("environment")) |ev| (if (ev == .object) ev else empty_obj) else empty_obj;
    var env_obj: std.json.ObjectMap = if (env_section == .object) env_section.object else std.json.ObjectMap.empty;
    env_section = .{ .object = env_obj };
    try env_obj.put(alloc, "image", .{ .string = image });
    try inst_config.object.put(alloc, "environment", .{ .object = env_obj });

    var exit_status: []const u8 = "";
    var submission_copy_error: ?[]const u8 = null;
    var agent: ?*ProgramBenchAgent = null;

    const model_cfg = inst_config.object.get("model") orelse empty_obj;
    var model_cfg_v = model_cfg;
    if (model_cfg_v != .object) model_cfg_v = empty_obj;
    const model = models_mod.getModel(alloc, null, &model_cfg_v, env_map, .{}) catch |e| {
        exit_status = @errorName(e);
        finishInstance(alloc, agent, iid, traj_path, exit_status, submission_copy_error, mgr) catch {};
        return;
    };
    const environment = environments.getEnvironment(alloc, env_section, "docker", env_map, null) catch |e| {
        exit_status = @errorName(e);
        finishInstance(alloc, agent, iid, traj_path, exit_status, submission_copy_error, mgr) catch {};
        return;
    };

    // git config en el entorno (errores ignorados como upstream)
    {
        var ib = @import("../exceptions.zig").InterruptBuffer{};
        var git_cmd: std.json.ObjectMap = .empty;
        try git_cmd.put(alloc, "command", .{ .string = "git config user.name 'mini-swe-agent' && git config user.email 'mini-swe-agent@proton.me'" });
        _ = environment.execute(alloc, .{ .object = git_cmd }, "", null, &ib) catch {};
    }

    const agent_cfg_val = inst_config.object.get("agent") orelse empty_obj;
    var agent_cfg = default_agent.AgentConfig.fromValue(alloc, agent_cfg_val) catch |e| {
        exit_status = @errorName(e);
        finishInstance(alloc, agent, iid, traj_path, exit_status, submission_copy_error, mgr) catch {};
        return;
    };
    agent_cfg.output_path = null;
    agent = ProgramBenchAgent.init(alloc, model, environment, agent_cfg, mgr.*, iid) catch |e| {
        exit_status = @errorName(e);
        finishInstance(alloc, agent, iid, traj_path, exit_status, submission_copy_error, mgr) catch {};
        return;
    };
    // vars de instancia para los templates
    var inst_vars: std.json.ObjectMap = .empty;
    try inst_vars.put(alloc, "instance", instance);
    agent.?.inner.extra_template_vars = .{ .object = inst_vars };

    const info = agent.?.inner.run(alloc, "", null) catch |e| blk: {
        exit_status = @errorName(e);
        break :blk null;
    };
    if (info) |inf| {
        exit_status = litellm.strOf(inf.object.get("exit_status"));
    }
    if (exit_status.len == 0) exit_status = "UnknownError";

    // copia de submission: requiere contenedor docker
    {
        const dest = try std.fmt.allocPrint(alloc, "{s}/submission.tar.gz", .{instance_dir});
        copySubmission(alloc, agent.?.inner.environment, dest) catch |e| {
            submission_copy_error = @errorName(e);
        };
    }
    finishInstance(alloc, agent, iid, traj_path, exit_status, submission_copy_error, mgr) catch {};
}

fn finishInstance(
    alloc: std.mem.Allocator,
    agent: ?*ProgramBenchAgent,
    iid: []const u8,
    traj_path: []const u8,
    exit_status: []const u8,
    submission_copy_error: ?[]const u8,
    mgr: *const batch_progress.RunBatchProgressManager,
) !void {
    if (agent) |ag| {
        var extra_info: std.json.ObjectMap = .empty;
        try extra_info.put(alloc, "exit_status", .{ .string = exit_status });
        if (submission_copy_error) |sce| {
            try extra_info.put(alloc, "submission_copy_error", .{ .string = sce });
        }
        var extra: std.json.ObjectMap = .empty;
        try extra.put(alloc, "info", .{ .object = extra_info });
        try extra.put(alloc, "instance_id", .{ .string = iid });
        const data = try ag.serialize(alloc);
        const merged = try @import("../serialize.zig").recursiveMerge(alloc, &[_]?Value{ data, .{ .object = extra } });
        var aw = std.Io.Writer.Allocating.init(alloc);
        defer aw.deinit();
        try std.json.Stringify.value(merged, .{ .whitespace = .indent_2 }, &aw.writer);
        try fsutil.writeFile(alloc, traj_path, aw.written());
    }
    mgr.instanceFinished(alloc, iid, exit_status) catch {};
}

// ---------- main del batch (programbench.py main) ----------

pub const MainOptions = struct {
    instances_file: []const u8 = "",
    slice_spec: []const u8 = "",
    filter_spec: []const u8 = "",
    shuffle: bool = false,
    output_dir: []const u8 = "",
    workers: u32 = 1,
    model: ?[]const u8 = null,
    model_class: ?[]const u8 = null,
    redo_existing: bool = false,
    config_specs: []const []const u8 = &.{"benchmarks/programbench"},
    environment_class: ?[]const u8 = null,
};

pub const MainIo = struct {
    ctx: *anyopaque,
    print: *const fn (ctx: *anyopaque, bytes: []const u8) void,
};

/// Instancias desde un JSONL (una instancia por linea). upstream delega en el
/// paquete externo programbench; el clon acepta --instances-file o la env
/// PROGRAMBENCH_INSTANCES_FILE.
pub fn loadInstancesFile(alloc: std.mem.Allocator, path: []const u8) ![]Value {
    const src = try fsutil.readFileAlloc(alloc, path);
    var out: std.ArrayList(Value) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const v = std.json.parseFromSliceLeaky(Value, alloc, line, .{}) catch continue;
        try out.append(alloc, v);
    }
    return out.items;
}

pub fn mainFlow(alloc: std.mem.Allocator, opts: MainOptions, env_map: ?*std.process.Environ.Map, io: MainIo) !u8 {
    const out_dir = if (opts.output_dir.len > 0) opts.output_dir else "programbench_results";
    fsutil.makeDirPath(alloc, out_dir) catch {};
    io.print(io.ctx, try std.fmt.allocPrint(alloc, "Results will be saved to {s}\n", .{out_dir}));

    var instances_path = opts.instances_file;
    if (instances_path.len == 0) {
        if (env_map) |em| {
            if (em.get("PROGRAMBENCH_INSTANCES_FILE")) |p2| instances_path = p2;
        }
    }
    if (instances_path.len == 0) {
        io.print(io.ctx, "Error: programbench requiere --instances-file o PROGRAMBENCH_INSTANCES_FILE (el paquete externo de upstream no esta disponible)\n");
        return 1;
    }
    var instances = try loadInstancesFile(alloc, instances_path);
    io.print(io.ctx, try std.fmt.allocPrint(alloc, "Loaded {d} instances\n", .{instances.len}));

    const swebench_mod = @import("swebench.zig");
    instances = try swebench_mod.filterInstances(alloc, instances, opts.filter_spec, opts.slice_spec, opts.shuffle);
    instances = try skipExisting(alloc, instances, out_dir, opts.redo_existing);
    io.print(io.ctx, try std.fmt.allocPrint(alloc, "Running on {d} instances...\n", .{instances.len}));
    if (instances.len == 0) return 0;

    const config_mod = @import("../config.zig");
    const serialize_mod2 = @import("../serialize.zig");
    var merged: ?Value = null;
    for (opts.config_specs) |spec| {
        const c = try config_mod.getConfigFromSpec(alloc, spec, env_map);
        if (merged == null) {
            merged = c;
        } else {
            merged = try serialize_mod2.recursiveMerge(alloc, &[_]?Value{ merged, c });
        }
    }
    var config = merged orelse Value{ .object = std.json.ObjectMap.empty };
    if (config != .object) config = .{ .object = std.json.ObjectMap.empty };
    var model_obj: std.json.ObjectMap = .empty;
    if (config.object.get("model")) |mv| {
        if (mv == .object) model_obj = mv.object;
    }
    if (opts.model) |m| try model_obj.put(alloc, "model_name", .{ .string = m });
    if (opts.model_class) |mc| try model_obj.put(alloc, "model_class", .{ .string = mc });
    try config.object.put(alloc, "model", .{ .object = model_obj });
    if (opts.environment_class) |ec| {
        var env_obj: std.json.ObjectMap = .empty;
        if (config.object.get("environment")) |ev| {
            if (ev == .object) env_obj = ev.object;
        }
        try env_obj.put(alloc, "environment_class", .{ .string = ec });
        try config.object.put(alloc, "environment", .{ .object = env_obj });
    }

    const ts = fsutil.nowF64();
    const report = try std.fmt.allocPrint(alloc, "{s}/exit_statuses_{d}.yaml", .{ out_dir, @as(u64, @intFromFloat(ts)) });
    const mgr = try batch_progress.RunBatchProgressManager.init(alloc, instances.len, report);

    for (instances, 0..) |inst, idx| {
        const iid = litellm.strOf(inst.object.get("instance_id"));
        io.print(io.ctx, try std.fmt.allocPrint(alloc, "[{d}/{d}] {s}\n", .{ idx + 1, instances.len, iid }));
        processInstance(alloc, inst, out_dir, config, &mgr, env_map) catch |e| {
            io.print(io.ctx, try std.fmt.allocPrint(alloc, "Error procesando {s}: {s}\n", .{ iid, @errorName(e) }));
            mgr.onUncaughtException(alloc, iid, e) catch {};
        };
    }
    io.print(io.ctx, "Batch completo\n");
    return 0;
}
