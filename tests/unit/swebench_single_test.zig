//! CONTRATO unit:swebench-single — clon exacto de
//! minisweagent/run/benchmarks/swebench_single.py: selección de instancia
//! (índice numérico sobre IDs ORDENADOS), path default de salida y
//! buildConfig con la semántica UNSET de mini.py (cost_limit=0 sobrevive,
//! yolo, exit-immediately, default swebench.yaml SIN override de env).
//! Espejo de tests/run/test_swebench_single.py.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const single = miniswe.run.swebench_single;

fn inst(alloc: std.mem.Allocator, id: []const u8, statement: []const u8) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "instance_id", .{ .string = id });
    try o.put(alloc, "problem_statement", .{ .string = statement });
    return .{ .object = o };
}

fn envNoConfigDir(a: std.mem.Allocator) !helpers.EnvMap {
    return helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIG_DIR", "/nonexistent-dir-xyz" }});
}

// ---------- selección de instancia ----------

test "selectInstance: spec numérico indexa la lista de IDs ORDENADA" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // orden de inserción NO alfabético: el índice aplica sobre sorted(keys)
    const instances = [_]std.json.Value{
        try inst(a, "zeta__z-1", "z"),
        try inst(a, "alpha__a-2", "a"),
        try inst(a, "mid__m-3", "m"),
    };
    const sel0 = try single.selectInstance(a, &instances, "0");
    try std.testing.expectEqualStrings("alpha__a-2", helpers.str(sel0.object.get("instance_id").?));
    const sel1 = try single.selectInstance(a, &instances, "1");
    try std.testing.expectEqualStrings("mid__m-3", helpers.str(sel1.object.get("instance_id").?));
    const sel2 = try single.selectInstance(a, &instances, "2");
    try std.testing.expectEqualStrings("zeta__z-1", helpers.str(sel2.object.get("instance_id").?));
}

test "selectInstance: spec no numérico es el instance_id directo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const instances = [_]std.json.Value{
        try inst(a, "swe-agent__test-repo-1", "fix the bug"),
        try inst(a, "otra__2", "x"),
    };
    const got = try single.selectInstance(a, &instances, "swe-agent__test-repo-1");
    try std.testing.expectEqualStrings("fix the bug", helpers.str(got.object.get("problem_statement").?));
    // id inexistente o índice fuera de rango -> error
    try std.testing.expectError(error.InstanceNotFound, single.selectInstance(a, &instances, "no__existe"));
    try std.testing.expectError(error.InstanceNotFound, single.selectInstance(a, &instances, "9"));
}

// ---------- defaults de salida y config ----------

test "DEFAULT_OUTPUT_FILENAME y defaultOutputPath" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("last_swebench_single_run.traj.json", single.DEFAULT_OUTPUT_FILENAME);
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_CONFIG_DIR", "/tmp/mi-dir" }});
    try std.testing.expectEqualStrings(
        "/tmp/mi-dir/last_swebench_single_run.traj.json",
        try single.defaultOutputPath(a, &env),
    );
}

test "buildConfig default: swebench.yaml builtin con sus defaults reales" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try envNoConfigDir(a);
    const cfg = try single.buildConfig(a, .{}, &env);
    const agent = cfg.object.get("agent").?;
    // valores de benchmarks/swebench.yaml
    try std.testing.expectEqual(@as(i64, 250), helpers.i64v(agent.object.get("step_limit").?));
    try std.testing.expectEqual(@as(f64, 3.0), helpers.f64v(agent.object.get("cost_limit").?));
    try std.testing.expect(agent.object.get("system_template") != null);
    // environment del swebench.yaml: cwd /testbed, timeout 60, interpreter bash -c, clase docker
    const environment = cfg.object.get("environment").?;
    try std.testing.expectEqualStrings("/testbed", helpers.str(environment.object.get("cwd").?));
    try std.testing.expectEqual(@as(i64, 60), helpers.i64v(environment.object.get("timeout").?));
    try std.testing.expectEqualStrings("docker", helpers.str(environment.object.get("environment_class").?));
    try std.testing.expectEqualStrings(
        "bash",
        helpers.str(environment.object.get("interpreter").?.array.items[0]),
    );
    // overrides ausentes (UNSET)
    try std.testing.expect(agent.object.get("mode") == null);
    try std.testing.expect(agent.object.get("agent_class") == null);
    try std.testing.expect(agent.object.get("confirm_exit") == null);
    // el default de -o SIEMPRE queda en el config (typer default
    // DEFAULT_OUTPUT_FILE truthy -> swebench_single.py:77 "output or UNSET");
    // igual que mini.py, la corrida default guarda trayectoria.
    try std.testing.expectEqualStrings(
        try single.defaultOutputPath(a, &env),
        helpers.str(agent.object.get("output_path").?),
    );
    // model_name viene del swebench.yaml builtin (swebench.yaml:180): el
    // override UNSET no borra claves del merge (serialize.py:20-21)
    try std.testing.expectEqualStrings(
        "anthropic/claude-sonnet-4-5-20250929",
        helpers.str(cfg.object.get("model").?.object.get("model_name").?),
    );
    try std.testing.expect(helpers.boolv(cfg.object.get("model").?.object.get("model_kwargs").?.object.get("drop_params").?));
    try std.testing.expect(helpers.boolv(cfg.object.get("model").?.object.get("model_kwargs").?.object.get("parallel_tool_calls").?));
}

test "buildConfig: -y, -l 0 (sobrevive), --exit-immediately, -o y clases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try envNoConfigDir(a);
    const cfg = try single.buildConfig(a, .{
        .yolo = true,
        .cost_limit = 0,
        .exit_immediately = true,
        .output = "/tmp/salida.traj.json",
        .model_name = "deterministic",
        .model_class = "deterministic",
        .agent_class = "default",
        .environment_class = "local",
    }, &env);
    const agent = cfg.object.get("agent").?;
    try std.testing.expectEqualStrings("yolo", helpers.str(agent.object.get("mode").?));
    // 0 es un valor explícito: NO se descarta como UNSET (pineado por upstream)
    try std.testing.expectEqual(@as(f64, 0), helpers.f64v(agent.object.get("cost_limit").?));
    try std.testing.expect(!helpers.boolv(agent.object.get("confirm_exit").?));
    try std.testing.expectEqualStrings("/tmp/salida.traj.json", helpers.str(agent.object.get("output_path").?));
    try std.testing.expectEqualStrings("default", helpers.str(agent.object.get("agent_class").?));
    try std.testing.expectEqualStrings("deterministic", helpers.str(cfg.object.get("model").?.object.get("model_class").?));
    try std.testing.expectEqualStrings("deterministic", helpers.str(cfg.object.get("model").?.object.get("model_name").?));
    try std.testing.expectEqualStrings("local", helpers.str(cfg.object.get("environment").?.object.get("environment_class").?));
}

test "buildConfig: -c REEMPLAZA el config default (semántica typer)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try envNoConfigDir(a);
    const cfg = try single.buildConfig(a, .{ .config_specs = &.{"agent.mode=yolo"} }, &env);
    const agent = cfg.object.get("agent").?;
    try std.testing.expectEqualStrings("yolo", helpers.str(agent.object.get("mode").?));
    // swebench.yaml NO se cargó
    try std.testing.expect(agent.object.get("step_limit") == null);
    try std.testing.expect(cfg.object.get("environment") == null or cfg.object.get("environment").?.object.count() == 0);
}

test "helpText contiene los flags del CLI swebench-single" {
    const h = single.helpText();
    for ([_][]const u8{ "--subset", "--split", "--instance", "-m", "--model-class", "--agent-class", "-y", "-l", "-c", "--exit-immediately", "-o" }) |flag| {
        try std.testing.expect(std.mem.indexOf(u8, h, flag) != null);
    }
}
