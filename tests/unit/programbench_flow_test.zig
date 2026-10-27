//! CONTRATO unit:programbench-flow - processInstance del runner batch de
//! ProgramBench (programbench.py) con entorno local + deterministic:
//! trayectoria SIN raw_output, extra_template_vars {{ instance.* }},
//! submission_copy_error al no haber contenedor docker.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const programbench = miniswe.run.programbench;
const batch_progress = miniswe.run.batch_progress;

const OUTPUTS_JSON =
    \\[{"role":"assistant","content":"fin","extra":{"actions":[{"command":"echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'pb-done'"}],"cost":1.0}}]
;

fn baseConfig(a: std.mem.Allocator, tmp_abs: []const u8) !std.json.Value {
    return helpers.parseJson(a, try std.fmt.allocPrint(a,
        \\{{
        \\ "agent": {{"system_template": "S", "instance_template": "INST:{{{{instance.instance_id}}}}:TASK:{{{{task}}}}"}},
        \\ "model": {{"model_class": "deterministic", "model_name": "test-model", "outputs": {s}}},
        \\ "environment": {{"environment_class": "local", "cwd": "{s}"}},
        \\ "run": {{}}
        \\}}
    , .{ OUTPUTS_JSON, tmp_abs }));
}

test "processInstance: traj sin raw_output, vars de instancia renderizadas, submission_copy_error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out_dir = try std.fmt.allocPrint(a, "{s}/out", .{tmp_abs});

    const config = try baseConfig(a, tmp_abs);
    const instance = try helpers.parseJson(a,
        \\{"instance_id": "p1", "image_name": "pb/task-1"}
    );

    const mgr = try batch_progress.RunBatchProgressManager.init(a, 1, null);
    try programbench.processInstance(a, instance, out_dir, config, &mgr, null);

    const traj = try std.fmt.allocPrint(a, "{s}/p1/p1.traj.json", .{out_dir});
    try std.testing.expect(helpers.fileExists(a, traj));
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, traj));
    const info = data.object.get("info").?;
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("p1", helpers.str(data.object.get("instance_id").?));
    // sin contenedor docker -> el error de copia queda registrado
    try std.testing.expect(info.object.get("submission_copy_error") != null);

    // template con vars de instancia Y task
    const msgs = data.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings(
        "INST:p1:TASK:",
        helpers.str(msgs[1].object.get("content").?),
    );

    // NINGUN mensaje conserva raw_output (en extra ni en extra.observations)
    for (msgs) |m| {
        if (m.object.get("extra")) |extra| {
            try std.testing.expect(extra.object.get("raw_output") == null);
            if (extra.object.get("observations")) |obs| {
                for (obs.array.items) |o| {
                    try std.testing.expect(o.object.get("raw_output") == null);
                }
            }
        }
    }

    const counts = try mgr.exitStatusCounts(a);
    try std.testing.expectEqual(@as(i64, 1), helpers.i64v(counts.object.get("Submitted").?));
}

test "processInstance: re-run borra la trayectoria previa de la instancia" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out_dir = try std.fmt.allocPrint(a, "{s}/out", .{tmp_abs});

    const config = try baseConfig(a, tmp_abs);
    const instance = try helpers.parseJson(a, "{\"instance_id\": \"p1\", \"image_name\": \"pb/task-1\"}");

    const mgr = try batch_progress.RunBatchProgressManager.init(a, 1, null);
    try programbench.processInstance(a, instance, out_dir, config, &mgr, null);
    const traj = try std.fmt.allocPrint(a, "{s}/p1/p1.traj.json", .{out_dir});
    const first = try helpers.readFileAlloc(a, traj);
    try programbench.processInstance(a, instance, out_dir, config, &mgr, null);
    const second = try helpers.readFileAlloc(a, traj);
    // contenido identico (determinista) pero re-escrito desde cero
    try std.testing.expectEqualStrings(first, second);
    // sin duplicados en los mensajes
    const data = try helpers.parseJson(a, second);
    try std.testing.expectEqual(@as(usize, 4), data.object.get("messages").?.array.items.len);
}
