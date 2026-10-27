//! CONTRATO unit:swebench-batch - process_instance del runner batch de
//! SWE-bench (swebench.py) con entorno local y modelo deterministic:
//! trayectoria por instancia con instance_id, preds.json, progreso del
//! manager y fallo de startup command registrado (sin docker).
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const swebench = miniswe.run.swebench;
const batch_progress = miniswe.run.batch_progress;
const config_mod = miniswe.config;
const default_agent = miniswe.agents.default;

const SUBMIT = "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'all done'";

fn oneAction(alloc: std.mem.Allocator, command: []const u8) !std.json.Value {
    var arr = std.json.Array.init(alloc);
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", .{ .string = command });
    try arr.append(.{ .object = o });
    return .{ .array = arr };
}

fn baseConfig(a: std.mem.Allocator, tmp_abs: []const u8, outputs: []const u8) !std.json.Value {
    return helpers.parseJson(a, try std.fmt.allocPrint(a,
        \\{{
        \\ "agent": {{"system_template": "S", "instance_template": "TASK: {{{{task}}}}"}},
        \\ "model": {{"model_class": "deterministic", "model_name": "test-model", "outputs": {s}}},
        \\ "environment": {{"environment_class": "local", "cwd": "{s}"}},
        \\ "run": {{}}
        \\}}
    , .{ outputs, tmp_abs }));
}

fn outputsJson(a: std.mem.Allocator, comptime with_submit: bool) ![]const u8 {
    _ = a;
    if (with_submit) {
        return "[{\"role\":\"assistant\",\"content\":\"fin\",\"extra\":{\"actions\":[{\"command\":\"echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\\necho 'all done'\"}],\"cost\":1.0}}]";
    }
    return "[{\"role\":\"assistant\",\"content\":\"paso\",\"extra\":{\"actions\":[{\"command\":\"echo hi\"}],\"cost\":1.0}}]";
}

test "processInstance: traj por instancia + preds.json + progreso del manager" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out_dir = try std.fmt.allocPrint(a, "{s}/out", .{tmp_abs});

    const config = try baseConfig(a, tmp_abs, try outputsJson(a, true));
    const instance = try helpers.parseJson(a,
        \\{"instance_id": "t1", "problem_statement": "fix the bug"}
    );

    const mgr = try batch_progress.RunBatchProgressManager.init(a, 1, null);
    try swebench.processInstance(a, instance, out_dir, config, &mgr, null);

    // trayectoria de la instancia
    const traj = try std.fmt.allocPrint(a, "{s}/t1/t1.traj.json", .{out_dir});
    try std.testing.expect(helpers.fileExists(a, traj));
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, traj));
    try std.testing.expectEqualStrings("mini-swe-agent-1.1", helpers.str(data.object.get("trajectory_format").?));
    const info = data.object.get("info").?;
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("all done\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqualStrings("t1", helpers.str(data.object.get("instance_id").?));
    // el task de la instancia llego al template
    const msgs = data.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings("TASK: fix the bug", helpers.str(msgs[1].object.get("content").?));

    // preds.json
    const preds = try helpers.parseJson(a, try helpers.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/preds.json", .{out_dir})));
    const entry = preds.object.get("t1").?;
    try std.testing.expectEqualStrings("test-model", helpers.str(entry.object.get("model_name_or_path").?));
    try std.testing.expectEqualStrings("t1", helpers.str(entry.object.get("instance_id").?));
    try std.testing.expectEqualStrings("all done\n", helpers.str(entry.object.get("model_patch").?));

    // manager
    const counts = try mgr.exitStatusCounts(a);
    try std.testing.expectEqual(@as(i64, 1), helpers.i64v(counts.object.get("Submitted").?));
}

test "processInstance: re-run elimina la entrada previa de preds (sin duplicados)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out_dir = try std.fmt.allocPrint(a, "{s}/out", .{tmp_abs});

    const config = try baseConfig(a, tmp_abs, try outputsJson(a, true));
    const instance = try helpers.parseJson(a, "{\"instance_id\": \"t1\", \"problem_statement\": \"ps\"}");

    const mgr = try batch_progress.RunBatchProgressManager.init(a, 1, null);
    try swebench.processInstance(a, instance, out_dir, config, &mgr, null);
    try swebench.processInstance(a, instance, out_dir, config, &mgr, null);

    const preds = try helpers.parseJson(a, try helpers.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/preds.json", .{out_dir})));
    try std.testing.expectEqual(@as(usize, 1), preds.object.count());
}

test "processInstance: startup command con rc != 0 -> error.EnvironmentStartupFailed, sin traj, preds vacio" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out_dir = try std.fmt.allocPrint(a, "{s}/out", .{tmp_abs});

    const config = try helpers.parseJson(a, try std.fmt.allocPrint(a,
        \\{{
        \\ "agent": {{"system_template": "S", "instance_template": "T"}},
        \\ "model": {{"model_class": "deterministic", "model_name": "test-model", "outputs": {s}}},
        \\ "environment": {{"environment_class": "local", "cwd": "{s}"}},
        \\ "run": {{"env_startup_command": "echo setup-fail; exit 3"}}
        \\}}
    , .{ try outputsJson(a, true), tmp_abs }));
    const instance = try helpers.parseJson(a, "{\"instance_id\": \"t1\", \"problem_statement\": \"ps\"}");

    const mgr = try batch_progress.RunBatchProgressManager.init(a, 1, null);
    try swebench.processInstance(a, instance, out_dir, config, &mgr, null);

    // sin trayectoria (el agente nunca se creo)
    try std.testing.expect(!helpers.fileExists(a, try std.fmt.allocPrint(a, "{s}/t1/t1.traj.json", .{out_dir})));
    // preds con model_patch vacio
    const preds = try helpers.parseJson(a, try helpers.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/preds.json", .{out_dir})));
    const entry = preds.object.get("t1").?;
    try std.testing.expectEqualStrings("", helpers.str(entry.object.get("model_patch").?));
    // manager registro el fallo con el nombre exacto del error
    const counts = try mgr.exitStatusCounts(a);
    try std.testing.expectEqual(@as(i64, 1), helpers.i64v(counts.object.get("EnvironmentStartupFailed").?));
}

test "DefaultAgent.step_hook: se invoca antes de cada paso con el agente" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const test_models = miniswe.models.test_models;
    const local = miniswe.environments.local;

    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "paso", try oneAction(a, "echo hi"), 1.0));
    try outs.append(try test_models.makeOutput(a, "fin", try oneAction(a, SUBMIT), 1.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});

    const HookCtx = struct {
        calls: usize = 0,
        first_n_calls: u64 = 999,
        fn pre(ctx: *anyopaque, agent: *default_agent.DefaultAgent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.calls == 0) self.first_n_calls = agent.n_calls;
            self.calls += 1;
        }
    };
    var hook_ctx = HookCtx{};

    const cfg = default_agent.AgentConfig{ .system_template = "S", .instance_template = "T" };
    const agent = try default_agent.DefaultAgent.init(a, model.interface(), env.interface(), cfg);
    agent.step_hook = .{ .ctx = &hook_ctx, .pre_step = HookCtx.pre };
    _ = try agent.run(a, "task", null);

    try std.testing.expectEqual(@as(usize, 2), hook_ctx.calls);
    try std.testing.expectEqual(@as(u64, 0), hook_ctx.first_n_calls);
}
