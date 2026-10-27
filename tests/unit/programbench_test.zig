//! CONTRATO unit:programbench — clon de minisweagent/run/benchmarks/programbench.py,
//! SOLO las piezas puras y de datos (el runner con docker/programbench real
//! queda simplificado por diseño, ver PLAN.md): ProgramBenchAgent.serialize
//! elimina raw_output de extra y de extra.observations, image tag
//! task_cleanroom_v6, skip de instancias existentes por submission.tar.gz,
//! guard de copy_submission (requiere env Docker), el prefijo del output dir
//! default, y el pin de programbench.yaml: run_args con --network none.
//! Espejo de tests/run/test_programbench.py.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const programbench = miniswe.run.programbench;
const default_agent = miniswe.agents.default;
const test_models = miniswe.models.test_models;
const local = miniswe.environments.local;
const batch_progress = miniswe.run.batch_progress;
const config = miniswe.config;

// ---------- constantes y helpers puros ----------

test "IMAGE_TAG y imageFor: '{image_name}:task_cleanroom_v6'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("task_cleanroom_v6", programbench.IMAGE_TAG);
    const inst = try helpers.parseJson(a, "{\"instance_id\":\"task_1\",\"image_name\":\"pb/cmatrix\"}");
    try std.testing.expectEqualStrings(
        "pb/cmatrix:task_cleanroom_v6",
        try programbench.imageFor(a, inst),
    );
}

test "defaultOutputDirName: prefijo programbench_results_" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // programbench.py:138: Path(f"programbench_results_{int(time.time())}")
    try std.testing.expect(std.mem.startsWith(u8, try programbench.defaultOutputDirName(a), "programbench_results_"));
}

// ---------- skip de instancias existentes ----------

test "skipExisting: sin redo se saltan las que ya tienen submission.tar.gz" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    // task_done ya tiene submission.tar.gz; task_new no
    try helpers.makeDir(a, try std.fmt.allocPrint(a, "{s}/task_done", .{tmp_abs}));
    try helpers.writeFile(a, try std.fmt.allocPrint(a, "{s}/task_done/submission.tar.gz", .{tmp_abs}), "pre-existing");
    const instances = [_]std.json.Value{
        try helpers.parseJson(a, "{\"instance_id\":\"task_done\",\"image_name\":\"a\"}"),
        try helpers.parseJson(a, "{\"instance_id\":\"task_new\",\"image_name\":\"b\"}"),
    };

    const kept = try programbench.skipExisting(a, &instances, tmp_abs, false);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("task_new", helpers.str(kept[0].object.get("instance_id").?));

    // con redo_existing=true NO se filtra nada
    const all = try programbench.skipExisting(a, &instances, tmp_abs, true);
    try std.testing.expectEqual(@as(usize, 2), all.len);
}

// ---------- copy_submission: guard de entorno Docker ----------

test "copySubmission: entorno sin container_id lanza (requiere Docker)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dest = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/submission.tar.gz", .{tmp.sub_path[0..]});
    // LocalEnvironment no tiene container_id -> RuntimeError del guard
    const env = try local.LocalEnvironment.init(a, .{});
    const r = programbench.copySubmission(a, env.interface(), dest);
    try std.testing.expectError(error.CopySubmissionRequiresDocker, r);
    try std.testing.expect(std.mem.indexOf(
        u8,
        try programbench.copySubmissionGuardText(a),
        "copy_submission requires a Docker environment with container_id",
    ) != null);
}

// ---------- ProgramBenchAgent.serialize: sin raw_output ----------

test "ProgramBenchAgent.serialize: elimina raw_output de extra y observations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var acts = std.json.Array.init(a);
    var cmd: std.json.ObjectMap = .empty;
    try cmd.put(a, "command", .{ .string = "echo x" });
    try acts.append(.{ .object = cmd });
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "respuesta", .{ .array = acts }, 0.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});

    const mgr = try batch_progress.RunBatchProgressManager.init(a, 1, null);
    const agent = try programbench.ProgramBenchAgent.init(
        a,
        model.interface(),
        env.interface(),
        .{ .system_template = "S", .instance_template = "T" },
        mgr,
        "task_1",
    );

    // mensajes con raw_output en extra y dentro de observations
    try agent.messages.append(a, try helpers.parseJson(a,
        \\{"role":"assistant","content":"r",
        \\ "extra":{"actions":[{"command":"echo x"}],"raw_output":"gigante","observations":[
        \\   {"raw_output":"obs-gigante","returncode":0}]}}
    ));
    try agent.messages.append(a, try helpers.parseJson(a,
        \\{"role":"user","content":"u","extra":{"raw_output":"otro","keep":1}}
    ));

    const s = try agent.serialize(a);
    const msgs = s.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), msgs.len);
    const e0 = msgs[0].object.get("extra").?;
    try std.testing.expect(e0.object.get("raw_output") == null);
    const obs = e0.object.get("observations").?;
    try std.testing.expect(obs.array.items[0].object.get("raw_output") == null);
    // el resto del extra sobrevive
    try std.testing.expect(e0.object.get("actions") != null);
    try std.testing.expectEqual(@as(i64, 1), helpers.i64v(msgs[1].object.get("extra").?.object.get("keep").?));
}

// ---------- config builtin: aislamiento de red ----------

test "programbench.yaml: run_args contiene --network none (sin internet)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try config.getConfigFromSpec(a, "programbench", null);
    const run_args = full.object.get("environment").?.object.get("run_args").?.array.items;
    var found = false;
    for (run_args, 0..) |v, i| {
        if (std.mem.eql(u8, helpers.str(v), "--network") and i + 1 < run_args.len) {
            try std.testing.expectEqualStrings("none", helpers.str(run_args[i + 1]));
            found = true;
        }
    }
    try std.testing.expect(found);
}
