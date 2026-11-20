const std = @import("std");
const EnvMap = std.process.Environ.Map;
const batch_progress = @import("batch_progress.zig");
const models_mod = @import("../models.zig");
const environments = @import("../environments.zig");
const default_agent = @import("../agents/default.zig");
const exceptions = @import("../exceptions.zig");
const Value = std.json.Value;
const fsutil = @import("../fsutil.zig");
const regexlite = @import("../regexlite.zig");
const template = @import("../template.zig");
const litellm = @import("../models/litellm.zig");

pub fn datasetFor(subset: []const u8) []const u8 {
    const pairs = [_][2][]const u8{
        .{ "full", "princeton-nlp/SWE-Bench" },
        .{ "verified", "princeton-nlp/SWE-Bench_Verified" },
        .{ "lite", "princeton-nlp/SWE-Bench_Lite" },
        .{ "multimodal", "princeton-nlp/SWE-Bench_Multimodal" },
        .{ "multilingual", "swe-bench/SWE-Bench_Multilingual" },
        .{ "smith", "SWE-bench/SWE-smith" },
        .{ "_test", "klieret/swe-bench-dummy-test-dataset" },
        .{ "rebench", "nebius/SWE-rebench" },
    };
    for (pairs) |p| {
        if (std.mem.eql(u8, p[0], subset)) return p[1];
    }
    return subset;
}

pub fn imageForInstance(alloc: std.mem.Allocator, instance: Value) ![]const u8 {
    if (instance == .object) {
        if (instance.object.get("image_name")) |img| {
            if (img == .string) return img.string;
        }
        if (instance.object.get("docker_image")) |img| {
            if (img == .string) return img.string;
        }
    }
    const id = litellm.strOf(instance.object.get("instance_id"));
    // __ -> _1776_
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var i: usize = 0;
    while (i < id.len) {
        if (i + 2 <= id.len and id[i] == '_' and id[i + 1] == '_') {
            try out.appendSlice(alloc, "_1776_");
            i += 2;
        } else {
            try out.append(alloc, id[i]);
            i += 1;
        }
    }
    return std.fmt.allocPrint(alloc, "docker.io/swebench/sweb.eval.x86_64.{s}:latest", .{out.items});
}

// ---------- MT19937 (CPython random.seed(42)) ----------

const Mt19937 = struct {
    mt: [624]u32 = undefined,
    index: usize = 625,

    fn initByArray(self: *Mt19937, key: []const u32) void {
        self.initGenrand(19650218);
        var i: usize = 1;
        var j: usize = 0;
        var k: usize = if (624 > key.len) 624 else key.len;
        while (k > 0) : (k -= 1) {
            self.mt[i] = (self.mt[i] ^ ((self.mt[i - 1] ^ (self.mt[i - 1] >> 30)) *% 1664525)) +% key[j];
            i += 1;
            j += 1;
            if (i >= 624) {
                self.mt[0] = self.mt[623];
                i = 1;
            }
            if (j >= key.len) j = 0;
        }
        k = 623;
        while (k > 0) : (k -= 1) {
            self.mt[i] = (self.mt[i] ^ ((self.mt[i - 1] ^ (self.mt[i - 1] >> 30)) *% 1566083941)) -% @as(u32, @intCast(i));
            i += 1;
            if (i >= 624) {
                self.mt[0] = self.mt[623];
                i = 1;
            }
        }
        self.mt[0] = 0x80000000;
    }

    fn initGenrand(self: *Mt19937, s: u32) void {
        self.mt[0] = s;
        var i: u32 = 1;
        while (i < 624) : (i += 1) {
            self.mt[i] = (1812433253 *% (self.mt[i - 1] ^ (self.mt[i - 1] >> 30)) +% i);
        }
        self.index = 624;
    }

    fn generate(self: *Mt19937) void {
        var i: usize = 0;
        while (i < 624) : (i += 1) {
            const y = (self.mt[i] & 0x80000000) | (self.mt[(i + 1) % 624] & 0x7fffffff);
            var nxt = y >> 1;
            if (y & 1 != 0) nxt ^= 0x9908b0df;
            self.mt[i] = self.mt[(i + 397) % 624] ^ nxt;
        }
        self.index = 0;
    }

    fn next(self: *Mt19937) u32 {
        if (self.index >= 624) self.generate();
        var y = self.mt[self.index];
        self.index += 1;
        y ^= y >> 11;
        y ^= (y << 7) & 0x9d2c5680;
        y ^= (y << 15) & 0xefc60000;
        y ^= y >> 18;
        return y;
    }

    /// CPython _randbelow: getrandbits(k) con rechazo.
    fn randBelow(self: *Mt19937, n: u32) u32 {
        const k = 32 - @clz(n);
        while (true) {
            const r = self.next() >> @intCast(32 - k);
            if (r < n) return r;
        }
    }
};

/// random.seed(42) + random.shuffle(items) de CPython.
fn pythonShuffle42(alloc: std.mem.Allocator, comptime T: type, items: []T) !void {
    _ = alloc;
    var rng = Mt19937{};
    const seed: [1]u32 = .{42};
    rng.initByArray(&seed);
    if (items.len < 2) return;
    var i: usize = items.len - 1;
    while (i > 0) : (i -= 1) {
        const j = rng.randBelow(@intCast(i + 1));
        const tmp = items[i];
        items[i] = items[j];
        items[j] = tmp;
    }
}

// ---------- filter_instances ----------

fn idLessThan(_: void, a: Value, b: Value) bool {
    const ia = litellm.strOf(a.object.get("instance_id"));
    const ib = litellm.strOf(b.object.get("instance_id"));
    return std.mem.order(u8, ia, ib) == .lt;
}

pub fn filterInstances(
    alloc: std.mem.Allocator,
    instances: []const Value,
    filter: []const u8,
    slice_spec: []const u8,
    do_shuffle: bool,
) ![]Value {
    // copia + orden por instance_id
    var list = try alloc.alloc(Value, instances.len);
    for (instances, 0..) |v, i| list[i] = v;
    std.mem.sort(Value, list, {}, idLessThan);

    var filtered: std.ArrayList(Value) = .empty;
    if (filter.len > 0) {
        for (list) |v| {
            const id = litellm.strOf(v.object.get("instance_id"));
            if (regexlite.findFirst(alloc, filter, id) catch null) |m| {
                if (m.whole.start == 0) try filtered.append(alloc, v);
            }
        }
    } else {
        try filtered.appendSlice(alloc, list);
    }

    // slice estilo Python
    var out: []Value = filtered.items;
    if (slice_spec.len > 0) {
        if (std.mem.indexOfScalar(u8, slice_spec, ':')) |colon| {
            const lo_s = slice_spec[0..colon];
            const hi_s = slice_spec[colon + 1 ..];
            const lo: usize = if (lo_s.len == 0) 0 else try std.fmt.parseInt(usize, lo_s, 10);
            const hi: usize = if (hi_s.len == 0) out.len else try std.fmt.parseInt(usize, hi_s, 10);
            const l = @min(lo, out.len);
            const h = @min(hi, out.len);
            out = out[l..h];
        } else {
            const n = try std.fmt.parseInt(usize, slice_spec, 10);
            out = out[0..@min(n, out.len)];
        }
    }

    if (do_shuffle) {
        try pythonShuffle42(alloc, Value, out);
    }
    return out;
}

// ---------- get_sb_environment ----------

pub fn sbEnvironmentConfig(alloc: std.mem.Allocator, config: Value, instance: Value) !Value {
    var out: std.json.ObjectMap = .empty;
    var class: []const u8 = "docker";
    if (config == .object) {
        if (config.object.get("environment")) |env| {
            if (env == .object) {
                var it = env.object.iterator();
                while (it.next()) |e| try out.put(alloc, e.key_ptr.*, e.value_ptr.*);
                if (env.object.get("environment_class")) |c| {
                    if (c == .string) class = c.string;
                }
            }
        }
    }
    const container_classes = [_][]const u8{ "docker", "singularity", "contree", "swerex_modal", "swerex_docker" };
    var is_container = false;
    for (container_classes) |c| {
        if (std.mem.eql(u8, c, class)) is_container = true;
    }
    if (is_container) {
        const image = try imageForInstance(alloc, instance);
        if (std.mem.eql(u8, class, "singularity") or std.mem.eql(u8, class, "contree")) {
            try out.put(alloc, "image", .{ .string = try std.fmt.allocPrint(alloc, "docker://{s}", .{image}) });
        } else {
            try out.put(alloc, "image", .{ .string = image });
        }
    }
    try out.put(alloc, "environment_class", .{ .string = class });
    return .{ .object = out };
}

pub fn startupCommandFor(alloc: std.mem.Allocator, config: Value, instance: Value) !?[]const u8 {
    if (config != .object) return null;
    const run = config.object.get("run") orelse return null;
    if (run != .object) return null;
    const tpl = run.object.get("env_startup_command") orelse return null;
    if (tpl != .string) return null;
    if (instance != .object) return null;
    const rendered = try template.render(alloc, tpl.string, instance);
    return rendered;
}

pub fn startupErrorText(alloc: std.mem.Allocator, output: Value) ![]const u8 {
    const out = litellm.strOf(output.object.get("output"));
    return std.fmt.allocPrint(alloc, "Error executing startup command: returncode={d}, output:\n{s}", .{ litellm.intOf(output.object.get("returncode")) orelse -1, out });
}

// ---------- preds.json ----------

fn readPreds(alloc: std.mem.Allocator, path: []const u8) !std.json.ObjectMap {
    const raw = fsutil.readFileAlloc(alloc, path) catch return .empty;
    const data = std.json.parseFromSliceLeaky(Value, alloc, raw, .{}) catch return .empty;
    if (data != .object) return .empty;
    return data.object;
}

fn isSafeInstanceId(id: []const u8) bool {
    if (id.len == 0) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    return std.mem.indexOfAny(u8, id, "/\\\x00") == null;
}

fn writeJsonIndent2(alloc: std.mem.Allocator, path: []const u8, v: Value) !void {
    var aw = std.Io.Writer.Allocating.init(alloc);
    defer aw.deinit();
    try std.json.Stringify.value(v, .{ .whitespace = .indent_2 }, &aw.writer);
    try fsutil.writeFile(alloc, path, aw.written());
}

pub fn updatePredsFile(alloc: std.mem.Allocator, path: []const u8, instance_id: []const u8, model_name: []const u8, result: []const u8) !void {
    var preds = try readPreds(alloc, path);
    var entry: std.json.ObjectMap = .empty;
    try entry.put(alloc, "model_name_or_path", .{ .string = try alloc.dupe(u8, model_name) });
    try entry.put(alloc, "instance_id", .{ .string = try alloc.dupe(u8, instance_id) });
    try entry.put(alloc, "model_patch", .{ .string = try alloc.dupe(u8, result) });
    try preds.put(alloc, try alloc.dupe(u8, instance_id), .{ .object = entry });
    try writeJsonIndent2(alloc, path, .{ .object = preds });
}

pub fn removeFromPredsFile(alloc: std.mem.Allocator, path: []const u8, instance_id: []const u8) !void {
    var preds = try readPreds(alloc, path);
    _ = preds.orderedRemove(instance_id);
    if (preds.count() == 0 and !fsutil.fileExists(alloc, path)) return;
    try writeJsonIndent2(alloc, path, .{ .object = preds });
}

pub fn dropExisting(alloc: std.mem.Allocator, instances: []const Value, preds_path: []const u8, redo_existing: bool) ![]Value {
    if (redo_existing) {
        var all = try alloc.alloc(Value, instances.len);
        for (instances, 0..) |v, i| all[i] = v;
        return all;
    }
    const preds = try readPreds(alloc, preds_path);
    var out: std.ArrayList(Value) = .empty;
    for (instances) |v| {
        const id = litellm.strOf(v.object.get("instance_id"));
        if (preds.get(id) == null) try out.append(alloc, v);
    }
    return out.items;
}

// ---------- estado de progreso ----------

pub fn stepStatus(alloc: std.mem.Allocator, n_calls: u64, cost: f64) ![]const u8 {
    return std.fmt.allocPrint(alloc, "Step {d: >3} (${d:.2})", .{ n_calls + 1, cost });
}

// ---------- process_instance (swebench.py) ----------

/// Contexto del hook de progreso por paso: manager + instancia.
const ProgressHook = struct {
    mgr: *const batch_progress.RunBatchProgressManager,
    instance_id: []const u8,

    fn pre(ctx: *anyopaque, ag: *default_agent.DefaultAgent) void {
        const self: *ProgressHook = @ptrCast(@alignCast(ctx));
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const st = stepStatus(arena.allocator(), ag.n_calls + 1, ag.cost) catch return;
        self.mgr.updateInstanceStatus(arena.allocator(), self.instance_id, st) catch {};
    }
};

const RunOutcome = struct {
    agent: ?*default_agent.DefaultAgent = null,
    info: ?Value = null,
    err: ?anyerror = null,
};

/// Procesa una instancia SWE-bench de punta a punta (swebench.py
/// process_instance): preds limpios, entorno (+startup command), agente con
/// hook de progreso, trayectoria con instance_id y preds.json final.
/// Los fallos por instancia NO se propagan: quedan como exit_status.
pub fn processInstance(
    alloc: std.mem.Allocator,
    instance: Value,
    output_dir: []const u8,
    config: Value,
    mgr: *const batch_progress.RunBatchProgressManager,
    env_map: ?*EnvMap,
) !void {
    const instance_id = litellm.strOf(instance.object.get("instance_id"));
    if (!isSafeInstanceId(instance_id)) return error.InvalidInstanceId;
    const instance_dir = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ output_dir, instance_id });
    fsutil.makeDirPath(alloc, instance_dir) catch {};
    const preds_path = try std.fmt.allocPrint(alloc, "{s}/preds.json", .{output_dir});
    const traj_path = try std.fmt.allocPrint(alloc, "{s}/{s}.traj.json", .{ instance_dir, instance_id });

    // estado inconsistente previo fuera
    removeFromPredsFile(alloc, preds_path, instance_id) catch {};
    fsutil.deleteFile(alloc, traj_path) catch {};

    const empty_obj = Value{ .object = std.json.ObjectMap.empty };
    const model_cfg = if (config == .object) config.object.get("model") orelse empty_obj else empty_obj;
    var model_cfg_v = model_cfg;
    if (model_cfg_v != .object) model_cfg_v = empty_obj;
    const model = try models_mod.getModel(alloc, null, &model_cfg_v, env_map, .{});
    const model_vars = try model.getTemplateVars(alloc);
    const model_name = litellm.strOf(model_vars.object.get("model_name"));
    const task = litellm.strOf(instance.object.get("problem_statement"));

    mgr.onInstanceStart(alloc, instance_id) catch {};
    mgr.updateInstanceStatus(alloc, instance_id, "Pulling/starting environment") catch {};

    const outcome = runInstance(alloc, instance, config, model, mgr, instance_id, env_map, task);
    if (outcome.err) |e| {
        // los errores de entorno NO dejan agente: sin trayectoria
        if (std.mem.eql(u8, @errorName(e), "EnvironmentStartupFailed")) {
            updatePredsFile(alloc, preds_path, instance_id, model_name, "") catch {};
            mgr.instanceFinished(alloc, instance_id, @errorName(e)) catch {};
            return;
        }
    }
    const ag = outcome.agent orelse {
        const status_name = if (outcome.err) |e| @errorName(e) else "UnknownError";
        updatePredsFile(alloc, preds_path, instance_id, model_name, "") catch {};
        mgr.instanceFinished(alloc, instance_id, status_name) catch {};
        return;
    };
    const info = outcome.info orelse empty_obj;
    const exit_status = litellm.strOf(info.object.get("exit_status"));
    const result = litellm.strOf(info.object.get("submission"));

    var extra_info: std.json.ObjectMap = .empty;
    try extra_info.put(alloc, "exit_status", .{ .string = exit_status });
    try extra_info.put(alloc, "submission", .{ .string = result });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "info", .{ .object = extra_info });
    try extra.put(alloc, "instance_id", .{ .string = instance_id });
    _ = ag.save(alloc, traj_path, &[_]Value{.{ .object = extra }}) catch |e| {
        std.debug.print("save traj err: {s}\n", .{@errorName(e)});
    };

    updatePredsFile(alloc, preds_path, instance_id, model_name, result) catch {};
    mgr.instanceFinished(alloc, instance_id, exit_status) catch {};
}

fn runInstance(
    alloc: std.mem.Allocator,
    instance: Value,
    config: Value,
    model: models_mod.Model,
    mgr: *const batch_progress.RunBatchProgressManager,
    instance_id: []const u8,
    env_map: ?*EnvMap,
    task: []const u8,
) RunOutcome {
    const empty_obj = Value{ .object = std.json.ObjectMap.empty };
    const hook = ProgressHook{ .mgr = mgr, .instance_id = instance_id };

    const env_cfg = sbEnvironmentConfig(alloc, config, instance) catch |e| return .{ .err = e };
    const environment = environments.getEnvironment(alloc, env_cfg, "docker", env_map, null) catch |e| return .{ .err = e };

    if (startupCommandFor(alloc, config, instance) catch null) |cmd| {
        var ib = exceptions.InterruptBuffer{};
        var action_obj: std.json.ObjectMap = .empty;
        action_obj.put(alloc, "command", .{ .string = cmd }) catch return .{ .err = error.OutOfMemory };
        const out = environment.execute(alloc, .{ .object = action_obj }, "", null, &ib) catch |e| return .{ .err = e };
        const rc = out.object.get("returncode") orelse Value{ .integer = 0 };
        const rc_ok = switch (rc) {
            .integer => |n| n == 0,
            else => false,
        };
        if (!rc_ok) return .{ .err = error.EnvironmentStartupFailed };
    }

    const agent_cfg_val = if (config == .object) config.object.get("agent") orelse empty_obj else empty_obj;
    var agent_cfg = default_agent.AgentConfig.fromValue(alloc, agent_cfg_val) catch |e| return .{ .err = e };
    agent_cfg.output_path = null;
    const ag = default_agent.DefaultAgent.init(alloc, model, environment, agent_cfg) catch |e| return .{ .err = e };
    ag.step_hook = .{ .ctx = @constCast(&hook), .pre_step = ProgressHook.pre };
    const info = ag.run(alloc, task, null) catch |e| return .{ .agent = ag, .err = e };
    return .{ .agent = ag, .info = info };
}

// ---------- main del batch (swebench.py main) ----------

pub const MainOptions = struct {
    subset: []const u8 = "lite",
    split: []const u8 = "dev",
    slice_spec: []const u8 = "",
    filter_spec: []const u8 = "",
    shuffle: bool = false,
    output_dir: []const u8 = "",
    workers: u32 = 1,
    model: ?[]const u8 = null,
    model_class: ?[]const u8 = null,
    redo_existing: bool = false,
    config_specs: []const []const u8 = &.{"benchmarks/swebench"},
    environment_class: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
};

pub const MainIo = struct {
    ctx: *anyopaque,
    print: *const fn (ctx: *anyopaque, bytes: []const u8) void,
};

fn mainPrint(io: MainIo, bytes: []const u8) void {
    io.print(io.ctx, bytes);
}

/// Corre el batch completo de SWE-bench. Devuelve el codigo de salida.
pub fn mainFlow(alloc: std.mem.Allocator, opts: MainOptions, env_map: ?*EnvMap, io: MainIo) !u8 {
    const out_dir = if (opts.output_dir.len > 0) opts.output_dir else "swebench_results";
    fsutil.makeDirPath(alloc, out_dir) catch {};
    mainPrint(io, try std.fmt.allocPrint(alloc, "Results will be saved to {s}\n", .{out_dir}));

    const dataset_name = datasetFor(opts.subset);
    mainPrint(io, try std.fmt.allocPrint(alloc, "Loading dataset {s}, split {s}...\n", .{ dataset_name, opts.split }));
    const dataset_mod = @import("../dataset.zig");
    var instances: []Value = undefined;
    if (opts.base_url) |base| {
        instances = try dataset_mod.loadInstancesFrom(alloc, base, dataset_name, opts.split);
    } else {
        instances = dataset_mod.loadInstances(alloc, dataset_name, opts.split) catch |e| {
            mainPrint(io, try std.fmt.allocPrint(alloc, "Error loading dataset: {s}\n", .{@errorName(e)}));
            return 1;
        };
    }
    mainPrint(io, try std.fmt.allocPrint(alloc, "Loaded {d} instances\n", .{instances.len}));

    instances = try filterInstances(alloc, instances, opts.filter_spec, opts.slice_spec, opts.shuffle);

    const preds_path = try std.fmt.allocPrint(alloc, "{s}/preds.json", .{out_dir});
    instances = try dropExisting(alloc, instances, preds_path, opts.redo_existing);
    mainPrint(io, try std.fmt.allocPrint(alloc, "Running on {d} instances...\n", .{instances.len}));
    if (instances.len == 0) return 0;

    // config: specs + overrides env/model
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

    // progreso
    const ts = fsutil.nowF64();
    const report = try std.fmt.allocPrint(alloc, "{s}/exit_statuses_{d}.yaml", .{ out_dir, @as(u64, @intFromFloat(ts)) });
    const mgr = try batch_progress.RunBatchProgressManager.init(alloc, instances.len, report);

    for (instances, 0..) |inst, idx| {
        const iid = litellm.strOf(inst.object.get("instance_id"));
        mainPrint(io, try std.fmt.allocPrint(alloc, "[{d}/{d}] {s}\n", .{ idx + 1, instances.len, iid }));
        processInstance(alloc, inst, out_dir, config, &mgr, env_map) catch |e| {
            mainPrint(io, try std.fmt.allocPrint(alloc, "Error procesando {s}: {s}\n", .{ iid, @errorName(e) }));
            mgr.onUncaughtException(alloc, iid, e) catch {};
        };
        const counts = mgr.exitStatusCounts(alloc) catch continue;
        var it = counts.object.iterator();
        var line: std.ArrayList(u8) = .empty;
        while (it.next()) |e| {
            const piece = std.fmt.allocPrint(alloc, "{s}={d} ", .{ e.key_ptr.*, switch (e.value_ptr.*) {
                .integer => |n| n,
                else => 0,
            } }) catch continue;
            try line.appendSlice(alloc, piece);
        }
        mainPrint(io, try std.fmt.allocPrint(alloc, "  {s}\n", .{line.items}));
    }
    mainPrint(io, "Batch completo\n");
    return 0;
}
