//! CONTRATO integration:agent-local-run — DefaultAgent + LocalEnvironment +
//! DeterministicModel(text) con el config builtin default.yaml REAL (embebido).
//! Espejo de tests/agents/test_default.py (rama text) + test_save.py.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const config = miniswe.config;
const default_agent = miniswe.agents.default;
const test_models = miniswe.models.test_models;
const local = miniswe.environments.local;

fn oneAction(alloc: std.mem.Allocator, command: []const u8) !std.json.Value {
    var arr = std.json.Array.init(alloc);
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", .{ .string = command });
    try arr.append(.{ .object = o });
    return .{ .array = arr };
}

const SUBMIT = "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'done'";

test "flujo completo con default.yaml builtin: templates reales + trayectoria" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const traj = try std.fmt.allocPrint(a, "{s}/trayectoria/out.traj.json", .{rel});

    // config agent desde default.yaml builtin
    const full = try config.getConfigFromSpec(a, "default", null);
    const agent_cfg = try default_agent.AgentConfig.fromValue(a, full.object.get("agent").?);

    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "echo", try oneAction(a, "echo 'hello world'"), 1.0));
    try outs.append(try test_models.makeOutput(a, "fin", try oneAction(a, SUBMIT), 1.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});

    var cfg = agent_cfg;
    cfg.output_path = traj;
    const agent = try default_agent.DefaultAgent.init(a, model.interface(), env.interface(), cfg);
    const info = try agent.run(a, "Blah blah blah", null);

    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("done\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqual(@as(u64, 2), agent.n_calls);

    // system/instance templates reales renderizados
    const sys = helpers.msgText(agent.messages.items[0]);
    try std.testing.expect(std.mem.startsWith(u8, sys, "You are a helpful assistant that can interact with a computer."));
    const instance = helpers.msgText(agent.messages.items[1]);
    try std.testing.expect(std.mem.indexOf(u8, instance, "Please solve this issue: Blah blah blah") != null);
    try std.testing.expect(std.mem.indexOf(u8, instance, "COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT") != null);
    // sin variables sin renderizar
    try std.testing.expect(std.mem.indexOf(u8, instance, "{{") == null);
    // <system_information> con uname renderizado
    try std.testing.expect(std.mem.indexOf(u8, instance, "<system_information>") != null);

    // observación con el template default.yaml (returncode + output)
    const obs = helpers.msgText(agent.messages.items[3]);
    try std.testing.expect(std.mem.indexOf(u8, obs, "<returncode>0</returncode>") != null);
    try std.testing.expect(std.mem.indexOf(u8, obs, "hello world") != null);
    try std.testing.expect(std.mem.indexOf(u8, obs, "<output>") != null);

    // 2 + 2*2 = 6 mensajes
    try std.testing.expectEqual(@as(usize, 6), agent.messages.items.len);

    // trayectoria guardada (el run guarda en cada iteración con output_path)
    try std.testing.expect(helpers.fileExists(a, traj));
    const data = try helpers.parseJson(a, try helpers.readFileAlloc(a, traj));
    try std.testing.expectEqualStrings("mini-swe-agent-1.1", helpers.str(data.object.get("trajectory_format").?));
    const tinfo = data.object.get("info").?;
    try std.testing.expectEqualStrings("2.4.6", helpers.str(tinfo.object.get("mini_version").?));
    try std.testing.expectEqualStrings("Submitted", helpers.str(tinfo.object.get("exit_status").?));
    const stats = tinfo.object.get("model_stats").?;
    try std.testing.expectEqual(@as(f64, 2.0), helpers.f64v(stats.object.get("instance_cost").?));
    try std.testing.expectEqual(@as(i64, 2), helpers.i64v(stats.object.get("api_calls").?));
    const tcfg = tinfo.object.get("config").?;
    try std.testing.expectEqualStrings("minisweagent.agents.default.DefaultAgent", helpers.str(tcfg.object.get("agent_type").?));
    try std.testing.expectEqualStrings("minisweagent.models.test_models.DeterministicModel", helpers.str(tcfg.object.get("model_type").?));
    try std.testing.expectEqualStrings("minisweagent.environments.local.LocalEnvironment", helpers.str(tcfg.object.get("environment_type").?));
    // el environment del default.yaml fija PAGER=cat
    try std.testing.expectEqualStrings(
        "cat",
        helpers.str(tcfg.object.get("environment").?.object.get("env").?.object.get("PAGER").?),
    );
}

test "observación de error con el template default.yaml (exception_info)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try config.getConfigFromSpec(a, "default", null);
    const agent_cfg = try default_agent.AgentConfig.fromValue(a, full.object.get("agent").?);

    var outs = std.json.Array.init(a);
    // comando que sí produce salida y luego duerme: timeout=1 captura parcial
    try outs.append(try test_models.makeOutput(a, "calcula", try oneAction(a, "echo $((111*9)); sleep 10"), 1.0));
    try outs.append(try test_models.makeOutput(a, "fin", try oneAction(a, SUBMIT), 1.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{ .timeout = 1 });

    const agent = try default_agent.DefaultAgent.init(a, model.interface(), env.interface(), agent_cfg);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    const obs = helpers.msgText(agent.messages.items[3]);
    try std.testing.expect(std.mem.indexOf(u8, obs, "999") != null);
    try std.testing.expect(std.mem.indexOf(u8, obs, "timed out") != null);
}

test "salida larga se elide según default.yaml (10000 chars, head/tail 5000)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try config.getConfigFromSpec(a, "default", null);
    const agent_cfg = try default_agent.AgentConfig.fromValue(a, full.object.get("agent").?);

    // 12000 'a's: el template default.yaml muestra output_head/output_tail y elide
    const big_cmd = "python3 -c \"print('a'*12000)\"";
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "grande", try oneAction(a, big_cmd), 1.0));
    try outs.append(try test_models.makeOutput(a, "fin", try oneAction(a, SUBMIT), 1.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});
    const agent = try default_agent.DefaultAgent.init(a, model.interface(), env.interface(), agent_cfg);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    const obs = helpers.msgText(agent.messages.items[3]);
    try std.testing.expect(std.mem.indexOf(u8, obs, "characters elided") != null);
    try std.testing.expect(std.mem.indexOf(u8, obs, "<output_head>") != null);
    try std.testing.expect(std.mem.indexOf(u8, obs, "<output_tail>") != null);
    try std.testing.expect(std.mem.indexOf(u8, obs, "<warning>") != null);
}
