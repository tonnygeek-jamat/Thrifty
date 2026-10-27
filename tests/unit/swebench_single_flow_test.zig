//! CONTRATO unit:swebench-single-flow - runSingle del runner de instancia
//! unica de SWE-bench (swebench_single.py) con instancias inyectadas y
//! entorno local + modelo deterministic: seleccion por indice ordenado o id,
//! problema como task, trayectoria en output_path.
const std = @import("std");
const helpers = @import("test_helpers");
const miniswe = @import("miniswe");
const swebench_single = miniswe.run.swebench_single;

const OUTPUTS_JSON =
    \\[{"role":"assistant","content":"fin","extra":{"actions":[{"command":"echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'done'"}],"cost":1.0}}]
;

fn baseSpecs(a: std.mem.Allocator) ![]const []const u8 {
    const specs = try a.alloc([]const u8, 4);
    specs[0] = "model.model_class=deterministic";
    specs[1] = try std.fmt.allocPrint(a, "model.outputs={s}", .{OUTPUTS_JSON});
    specs[2] = "agent.system_template=S";
    specs[3] = "agent.instance_template=PROB: {{task}}";
    return specs;
}

fn instances(a: std.mem.Allocator) !std.json.Value {
    return helpers.parseJson(a,
        \\[
        \\ {"instance_id": "zeta__repo-2", "problem_statement": "problema dos"},
        \\ {"instance_id": "alpha__repo-1", "problem_statement": "problema uno"}
        \\]
    );
}

fn optsFor(a: std.mem.Allocator, tmp_abs: []const u8, out: []const u8, spec: []const u8) !swebench_single.RunSingleOptions {
    return .{
        .instances = (try instances(a)).array.items,
        .instance_spec = spec,
        .output_path = out,
        .config_specs = try baseSpecs(a),
        .environment_class = "local",
        .environment_extra = try helpers.parseJson(a, try std.fmt.allocPrint(a, "{{\"cwd\": \"{s}\"}}", .{tmp_abs})),
        .env_map = null,
    };
}

test "runSingleWithInstances: indice ordenado (1 de alpha,zeta -> zeta), task del problema, traj en output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out = try std.fmt.allocPrint(a, "{s}/single.traj.json", .{tmp_abs});

    const result = try swebench_single.runSingleWithInstances(a, try optsFor(a, tmp_abs, out, "1"));

    // orden alfabetico: alpha__repo-1 (0), zeta__repo-2 (1) -> indice 1 = zeta
    try std.testing.expectEqualStrings("zeta__repo-2", result.instance_id);
    try std.testing.expect(helpers.fileExists(a, out));
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, out));
    try std.testing.expectEqualStrings("Submitted", helpers.str(data.object.get("info").?.object.get("exit_status").?));
    const msgs = data.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings("PROB: problema dos", helpers.str(msgs[1].object.get("content").?));
}

test "runSingleWithInstances: seleccion por id exacto" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out = try std.fmt.allocPrint(a, "{s}/byid.traj.json", .{tmp_abs});

    const result = try swebench_single.runSingleWithInstances(a, try optsFor(a, tmp_abs, out, "alpha__repo-1"));
    try std.testing.expectEqualStrings("alpha__repo-1", result.instance_id);
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, out));
    const msgs = data.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings("PROB: problema uno", helpers.str(msgs[1].object.get("content").?));
}

test "runSingleWithInstances: instancia inexistente -> error.InstanceNotFound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out = try std.fmt.allocPrint(a, "{s}/x.traj.json", .{tmp_abs});

    try std.testing.expectError(
        error.InstanceNotFound,
        swebench_single.runSingleWithInstances(a, try optsFor(a, tmp_abs, out, "no-existe__x")),
    );
}
