//! CONTRATO e2e:mini-cli — el binario `mini` compilado con modelo deterministic
//! inyectado por config: flujo Submitted completo, banner, --help y flag inválido.
//! Equivalente a tests/run/* de mini-swe-agent pero sin tocar la red.
const std = @import("std");
const helpers = @import("test_helpers");

const OUTPUTS_JSON =
    "[{\"role\":\"assistant\",\"content\":\"r1\",\"extra\":{\"actions\":[{\"command\":\"echo hello\"}],\"cost\":1.0}}," ++
    "{\"role\":\"assistant\",\"content\":\"r2\",\"extra\":{\"actions\":[{\"command\":\"echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT\"}],\"cost\":1.0}}]";

const Outcome = struct { code: u8, stdout: []const u8, stderr: []const u8 };

fn runChild(alloc: std.mem.Allocator, argv: []const []const u8, env: *helpers.EnvMap) !Outcome {
    const r = try helpers.runChild(alloc, argv, env);
    return .{ .code = r.code, .stdout = r.stdout, .stderr = r.stderr };
}

fn baseEnv(alloc: std.mem.Allocator, global_dir: []const u8, silent: bool) !helpers.EnvMap {
    var env = try helpers.processEnv(alloc);
    try env.put("MSWEA_CONFIGURED", "true");
    try env.put("MSWEA_GLOBAL_CONFIG_DIR", global_dir);
    if (silent) try env.put("MSWEA_SILENT_STARTUP", "1");
    return env;
}

test "mini: flujo Submitted con modelo deterministic, trayectoria completa" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mini_bin = "zig-out/bin/mini";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const global_dir = try std.fmt.allocPrint(a, "{s}/global", .{tmp_abs});
    const out = try std.fmt.allocPrint(a, "{s}/anidada/out.traj.json", .{tmp_abs});

    var env = try baseEnv(a, global_dir, true);
    const argv = [_][]const u8{
        mini_bin,
        "--agent-class",
        "default",
        "-m",
        "test-model",
        "-c",
        "model.model_class=deterministic",
        "-c",
        "model.outputs=" ++ OUTPUTS_JSON,
        "-c",
        "agent.system_template=You are a sys.",
        "-c",
        "agent.instance_template=TASK: {{task}}",
        "-c",
        "agent.cost_limit=5",
        "-t",
        "do the thing",
        "-o",
        out,
    };
    const res = try runChild(a, &argv, &env);
    if (res.code != 0) std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "Saved trajectory to") != null);

    // trayectoria
    try std.testing.expect(helpers.fileExists(a, out));
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, out));
    try std.testing.expectEqualStrings("mini-swe-agent-1.1", helpers.str(data.object.get("trajectory_format").?));
    const info = data.object.get("info").?;
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqualStrings("2.4.6", helpers.str(info.object.get("mini_version").?));
    const stats = info.object.get("model_stats").?;
    try std.testing.expectEqual(@as(i64, 2), helpers.i64v(stats.object.get("api_calls").?));
    try std.testing.expectEqual(@as(f64, 2.0), helpers.f64v(stats.object.get("instance_cost").?));
    const cfg = info.object.get("config").?;
    try std.testing.expectEqualStrings("minisweagent.agents.default.DefaultAgent", helpers.str(cfg.object.get("agent_type").?));
    try std.testing.expectEqualStrings("minisweagent.models.test_models.DeterministicModel", helpers.str(cfg.object.get("model_type").?));
    try std.testing.expectEqualStrings("minisweagent.environments.local.LocalEnvironment", helpers.str(cfg.object.get("environment_type").?));
    // system + user + (assistant + observación) * 2 = 6
    const msgs = data.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 6), msgs.len);
    try std.testing.expectEqualStrings("You are a sys.", helpers.str(msgs[0].object.get("content").?));
    try std.testing.expectEqualStrings("TASK: do the thing", helpers.str(msgs[1].object.get("content").?));
    // la observación real del echo
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(msgs[3].object.get("content").?), "hello") != null);
    // el exit message lleva el submission vacío
    try std.testing.expectEqualStrings("exit", helpers.str(msgs[5].object.get("role").?));
}

test "mini: banner de arranque cuando MSWEA_SILENT_STARTUP no está" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mini_bin = "zig-out/bin/mini";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var env = try baseEnv(a, try std.fmt.allocPrint(a, "{s}/global", .{tmp_abs}), false);
    const argv = [_][]const u8{
        mini_bin,                                                   "--agent-class",
        "default",                                                  "-m",
        "test-model",                                               "-c",
        "model.model_class=deterministic",                          "-c",
        "model.outputs=" ++ OUTPUTS_JSON,                           "-c",
        "agent.system_template=S",                                  "-c",
        "agent.instance_template=T",                                "-t",
        "x",                                                        "-o",
        try std.fmt.allocPrint(a, "{s}/out.traj.json", .{tmp_abs}),
    };
    const res = try runChild(a, &argv, &env);
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "This is mini-swe-agent version 2.4.6") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "Loading global config from") != null);
}

test "mini --help lista las opciones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mini_bin = "zig-out/bin/mini";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var env = try baseEnv(a, tmp_abs, true);
    const argv = [_][]const u8{ mini_bin, "--help" };
    const res = try runChild(a, &argv, &env);
    try std.testing.expectEqual(@as(u8, 0), res.code);
    for ([_][]const u8{ "--model", "--task", "--yolo", "--config", "--output", "--cost-limit" }) |flag| {
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, flag) != null);
    }
}

test "mini: flag desconocido termina con código 2 (UsageError de click/typer)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mini_bin = "zig-out/bin/mini";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var env = try baseEnv(a, tmp_abs, true);
    const argv = [_][]const u8{ mini_bin, "--flag-inexistente" };
    const res = try runChild(a, &argv, &env);
    // click termina con código 2 ante argumentos inválidos
    try std.testing.expectEqual(@as(u8, 2), res.code);
}

test "mini --help: primera línea exacta del CLI (pineada por test_cli_integration.py)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var env = try baseEnv(a, tmp_abs, true);
    const argv2 = [_][]const u8{ "zig-out/bin/mini", "--help" };
    const res = try runChild(a, &argv2, &env);
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "Run mini-SWE-agent in your local environment.") != null);
}

test "mini: flujo con el agente INTERACTIVO por defecto (--yolo --exit-immediately)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out = try std.fmt.allocPrint(a, "{s}/inter.traj.json", .{tmp_abs});

    var env = try baseEnv(a, try std.fmt.allocPrint(a, "{s}/global", .{tmp_abs}), true);
    // SIN --agent-class: mini usa interactive por defecto; yolo evita confirmaciones
    // y --exit-immediately evita el prompt de salida (stdin no interactivo)
    const argv = [_][]const u8{
        "zig-out/bin/mini",
        "-m",
        "test-model",
        "-c",
        "model.model_class=deterministic",
        "-c",
        "model.outputs=" ++ OUTPUTS_JSON,
        "-c",
        "agent.system_template=S",
        "-c",
        "agent.instance_template=T",
        "-y",
        "--exit-immediately",
        "-t",
        "task",
        "-o",
        out,
    };
    const res = try runChild(a, &argv, &env);
    if (res.code != 0) std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
    try std.testing.expectEqual(@as(u8, 0), res.code);

    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, out));
    const cfg = data.object.get("info").?.object.get("config").?;
    try std.testing.expectEqualStrings(
        "minisweagent.agents.interactive.InteractiveAgent",
        helpers.str(cfg.object.get("agent_type").?),
    );
    // los overrides del CLI llegaron al config del agente
    try std.testing.expectEqualStrings("yolo", helpers.str(cfg.object.get("agent").?.object.get("mode").?));
    try std.testing.expect(!helpers.boolv(cfg.object.get("agent").?.object.get("confirm_exit").?));
    try std.testing.expectEqualStrings(
        "Submitted",
        helpers.str(data.object.get("info").?.object.get("exit_status").?),
    );
}

test "mini: imprime 'Building agent config from specs' antes de correr" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var env = try baseEnv(a, try std.fmt.allocPrint(a, "{s}/global", .{tmp_abs}), true);
    const argv = [_][]const u8{
        "zig-out/bin/mini",
        "--agent-class",
        "default",
        "-m",
        "test-model",
        "-c",
        "model.model_class=deterministic",
        "-c",
        "model.outputs=" ++ OUTPUTS_JSON,
        "-c",
        "agent.system_template=S",
        "-c",
        "agent.instance_template=T",
        "-t",
        "x",
        "-o",
        try std.fmt.allocPrint(a, "{s}/out.traj.json", .{tmp_abs}),
    };
    const res = try runChild(a, &argv, &env);
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "Building agent config from specs:") != null);
}

test "mini sin -t: pregunta 'What do you want to do?' y lee la tarea de stdin hasta EOF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const out = try std.fmt.allocPrint(a, "{s}/task.traj.json", .{tmp_abs});
    var env = try baseEnv(a, try std.fmt.allocPrint(a, "{s}/global", .{tmp_abs}), true);
    const argv = [_][]const u8{
        "zig-out/bin/mini",
        "--agent-class",
        "default",
        "-m",
        "test-model",
        "-c",
        "model.model_class=deterministic",
        "-c",
        "model.outputs=" ++ OUTPUTS_JSON,
        "-c",
        "agent.system_template=S",
        "-c",
        "agent.instance_template=TASK: {{task}}",
        "-o",
        out,
        // SIN -t: la tarea llega por el prompt multilinea
    };
    const res = try helpers.runChildWithStdin(a, &argv, &env, "do the thing\n");
    if (res.code != 0) std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "What do you want to do?") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "Got that, thanks!") != null);
    // la tarea leída de stdin se usó como template var
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, out));
    const msgs = data.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings("TASK: do the thing", helpers.str(msgs[1].object.get("content").?));
}

test "mini sin -o: guarda trayectoria default last_mini_run.traj.json e imprime Saved trajectory to" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const global_dir = try std.fmt.allocPrint(a, "{s}/global", .{tmp_abs});

    var env = try baseEnv(a, global_dir, true);
    const argv = [_][]const u8{
        "zig-out/bin/mini",
        "--agent-class",
        "default",
        "-m",
        "test-model",
        "-c",
        "model.model_class=deterministic",
        "-c",
        "model.outputs=" ++ OUTPUTS_JSON,
        "-c",
        "agent.system_template=S",
        "-c",
        "agent.instance_template=T",
        "-t",
        "x",
        // SIN -o: el default de typer es DEFAULT_OUTPUT_FILE (mini.py:23,64)
    };
    const res = try runChild(a, &argv, &env);
    if (res.code != 0) std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
    try std.testing.expectEqual(@as(u8, 0), res.code);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "Saved trajectory to") != null);

    const default_out = try std.fmt.allocPrint(a, "{s}/last_mini_run.traj.json", .{global_dir});
    try std.testing.expect(helpers.fileExists(a, default_out));
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, default_out));
    try std.testing.expectEqualStrings(
        "Submitted",
        helpers.str(data.object.get("info").?.object.get("exit_status").?),
    );
}

test "mini sin -c: MSWEA_MINI_CONFIG_PATH reemplaza el config default (mini.py:22)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const global_dir = try std.fmt.allocPrint(a, "{s}/global", .{tmp_abs});
    const custom_yaml_path = try std.fmt.allocPrint(a, "{s}/mi-default.yaml", .{tmp_abs});

    // config default COMPLETO vía archivo: templates custom + modelo deterministic
    const custom_yaml =
        \\agent:
        \\  agent_class: default
        \\  system_template: |
        \\    CUSTOMSYS
        \\  instance_template: |
        \\    CUSTOMTASK: {{task}}
        \\  cost_limit: 5
        \\model:
        \\  model_class: deterministic
        \\  model_name: test-model
        \\  outputs:
        \\    - role: assistant
        \\      content: fin
        \\      extra:
        \\        actions:
        \\          - command: echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'
        \\        cost: 1.0
        \\environment:
        \\  environment_class: local
    ;
    try helpers.writeFile(a, custom_yaml_path, custom_yaml);

    var env = try baseEnv(a, global_dir, true);
    try env.put("MSWEA_MINI_CONFIG_PATH", custom_yaml_path);
    const argv = [_][]const u8{
        "zig-out/bin/mini",
        // SIN ningún -c: el config default viene de la env var
        "-t",
        "la tarea",
    };
    const res = try runChild(a, &argv, &env);
    if (res.code != 0) std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ res.stdout, res.stderr });
    try std.testing.expectEqual(@as(u8, 0), res.code);

    // sin -o explícito, la trayectoria default se guardó en el dir global
    const default_out = try std.fmt.allocPrint(a, "{s}/last_mini_run.traj.json", .{global_dir});
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, default_out));
    const msgs = data.object.get("messages").?.array.items;
    // los templates del yaml custom fueron usados (block scalar con salto final)
    try std.testing.expectEqualStrings("CUSTOMSYS\n", helpers.str(msgs[0].object.get("content").?));
    try std.testing.expectEqualStrings("CUSTOMTASK: la tarea\n", helpers.str(msgs[1].object.get("content").?));
    try std.testing.expectEqualStrings(
        "Submitted",
        helpers.str(data.object.get("info").?.object.get("exit_status").?),
    );
}
