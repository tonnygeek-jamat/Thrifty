//! CONTRATO integration:cli-config — clon de minisweagent/run/mini.py a nivel
//! biblioteca: Options -> buildConfig (specs + overrides CLI, semántica UNSET),
//! ruta default de salida y texto de ayuda con todos los flags.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const mini = miniswe.run.mini;

fn envNoConfigDir(a: std.mem.Allocator) !helpers.EnvMap {
    return helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_CONFIG_DIR", "/nonexistent-dir-xyz" }});
}

test "buildConfig default: mini.yaml + overrides vacíos (UNSET omitidos)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try envNoConfigDir(a);
    const cfg = try mini.buildConfig(a, .{}, &env);
    const agent = cfg.object.get("agent").?;
    // valores de mini.yaml
    try std.testing.expectEqualStrings("confirm", helpers.str(agent.object.get("mode").?));
    try std.testing.expectEqual(@as(f64, 3.0), helpers.f64v(agent.object.get("cost_limit").?));
    try std.testing.expect(agent.object.get("system_template") != null);
    // "run" queda PRESENTE pero vacío tras filtrar el UNSET (recursive_merge
    // de {"run": {"task": UNSET}} sobre un yaml sin "run" -> {"run": {}})
    try std.testing.expect(cfg.object.get("run") != null);
    try std.testing.expect(cfg.object.get("run").?.object.get("task") == null);
    // el default de -o SIEMPRE queda en el config: el default de typer es
    // DEFAULT_OUTPUT_FILE (Path truthy, mini.py:64) y mini.py:82 hace
    // "output or UNSET" -> sin -o la corrida guarda trayectoria e imprime
    // "Saved trajectory to" (comportamiento pineado en e2e:mini-cli)
    try std.testing.expectEqualStrings(
        try mini.defaultOutputPath(a, &env),
        helpers.str(agent.object.get("output_path").?),
    );
    try std.testing.expect(agent.object.get("agent_class") == null);
    try std.testing.expect(agent.object.get("confirm_exit") == null);
    try std.testing.expect(cfg.object.get("model").?.object.get("model_name") == null);
}

test "buildConfig: -y/--yolo, -l, -t, -o, --exit-immediately" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try envNoConfigDir(a);
    const cfg = try mini.buildConfig(a, .{
        .yolo = true,
        .cost_limit = 0.5,
        .task = "arregla el bug",
        .output = "/tmp/salida.traj.json",
        .exit_immediately = true,
    }, &env);
    const agent = cfg.object.get("agent").?;
    try std.testing.expectEqualStrings("yolo", helpers.str(agent.object.get("mode").?));
    try std.testing.expectEqual(@as(f64, 0.5), helpers.f64v(agent.object.get("cost_limit").?));
    try std.testing.expectEqualStrings("/tmp/salida.traj.json", helpers.str(agent.object.get("output_path").?));
    try std.testing.expect(!helpers.boolv(agent.object.get("confirm_exit").?));
    try std.testing.expectEqualStrings("arregla el bug", helpers.str(cfg.object.get("run").?.object.get("task").?));
}

test "buildConfig: pasar -c REEMPLAZA el config default (semántica typer)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try envNoConfigDir(a);
    const cfg = try mini.buildConfig(a, .{ .config_specs = &.{"agent.mode=yolo"} }, &env);
    const agent = cfg.object.get("agent").?;
    try std.testing.expectEqualStrings("yolo", helpers.str(agent.object.get("mode").?));
    // mini.yaml NO se cargó: faltan sus defaults
    try std.testing.expect(agent.object.get("system_template") == null);
    try std.testing.expect(agent.object.get("cost_limit") == null);
}

test "buildConfig: múltiples -c se fusionan en orden (default primero)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try envNoConfigDir(a);
    const cfg = try mini.buildConfig(a, .{
        .config_specs = &.{ "mini", "agent.mode=yolo", "agent.cost_limit=0" },
    }, &env);
    const agent = cfg.object.get("agent").?;
    try std.testing.expectEqualStrings("yolo", helpers.str(agent.object.get("mode").?));
    try std.testing.expectEqual(@as(f64, 0), helpers.f64v(agent.object.get("cost_limit").?));
    try std.testing.expect(agent.object.get("system_template") != null);
}

test "buildConfig: clases y modelo por opción" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try envNoConfigDir(a);
    const cfg = try mini.buildConfig(a, .{
        .model_name = "anthropic/claude-sonnet-4-5",
        .model_class = "litellm",
        .agent_class = "default",
        .environment_class = "local",
    }, &env);
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4-5", helpers.str(cfg.object.get("model").?.object.get("model_name").?));
    try std.testing.expectEqualStrings("litellm", helpers.str(cfg.object.get("model").?.object.get("model_class").?));
    try std.testing.expectEqualStrings("default", helpers.str(cfg.object.get("agent").?.object.get("agent_class").?));
    try std.testing.expectEqualStrings("local", helpers.str(cfg.object.get("environment").?.object.get("environment_class").?));
}

test "defaultOutputPath: global_config_dir/last_mini_run.traj.json" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try helpers.makeEnv(a, &[_][2][]const u8{.{ "MSWEA_GLOBAL_CONFIG_DIR", "/tmp/mi-dir" }});
    try std.testing.expectEqualStrings(
        "/tmp/mi-dir/last_mini_run.traj.json",
        try mini.defaultOutputPath(a, &env),
    );
    try std.testing.expectEqualStrings("last_mini_run.traj.json", mini.DEFAULT_OUTPUT_FILENAME);
}

test "defaultConfigSpecs: mini.yaml builtin; MSWEA_MINI_CONFIG_PATH lo reemplaza (mini.py:22)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // sin env: el default del CLI es el builtin mini.yaml
    var env = try envNoConfigDir(a);
    const specs = try mini.defaultConfigSpecs(a, &env);
    try std.testing.expectEqual(@as(usize, 1), specs.len);
    try std.testing.expectEqualStrings("mini", specs[0]);
    // con la env var: ESA ruta es el config default del binario
    var env2 = try helpers.makeEnv(a, &[_][2][]const u8{
        .{ "MSWEA_CONFIG_DIR", "/nonexistent-dir-xyz" },
        .{ "MSWEA_MINI_CONFIG_PATH", "/tmp/mi-default.yaml" },
    });
    const specs2 = try mini.defaultConfigSpecs(a, &env2);
    try std.testing.expectEqual(@as(usize, 1), specs2.len);
    try std.testing.expectEqualStrings("/tmp/mi-default.yaml", specs2[0]);
}

test "buildConfig: -l 0 vía flag sobrevive (0 es explícito, no UNSET)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try envNoConfigDir(a);
    const cfg = try mini.buildConfig(a, .{ .cost_limit = 0 }, &env);
    const agent = cfg.object.get("agent").?;
    // mini.py:80: cost_limit is not None -> 0 llega al config y DESACTIVA el límite
    try std.testing.expectEqual(@as(f64, 0), helpers.f64v(agent.object.get("cost_limit").?));
}

test "helpText contiene todos los flags del CLI mini" {
    const h = mini.helpText();
    for ([_][]const u8{
        "-m",                 "--model", "--model-class", "--agent-class", "--environment-class",
        "-t",                 "--task",  "-y",            "--yolo",        "-l",
        "--cost-limit",       "-c",      "--config",      "-o",            "--output",
        "--exit-immediately",
    }) |flag| {
        try std.testing.expect(std.mem.indexOf(u8, h, flag) != null);
    }
}
