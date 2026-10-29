//! CONTRATO unit:agent-default — clon exacto de minisweagent/agents/default.py
//! (DefaultAgent: config con defaults, run loop, límites step/cost/wall-time,
//! FormatError con facturación, RepeatedFormatError, excepción no capturada,
//! serialize/save con trajectory_format mini-swe-agent-1.1).
//! Espejo de tests/agents/test_default.py (rama text).
const std = @import("std");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;
const test_models = miniswe.models.test_models;
const local = miniswe.environments.local;
const default_agent = miniswe.agents.default;
const miniswe = @import("miniswe");

const SUBMIT = "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'done'";

fn oneAction(alloc: std.mem.Allocator, command: []const u8) !std.json.Value {
    var arr = std.json.Array.init(alloc);
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", .{ .string = command });
    try arr.append(.{ .object = o });
    return .{ .array = arr };
}

fn noActions(alloc: std.mem.Allocator) !std.json.Value {
    return helpers.parseJson(alloc, "[]");
}

fn textModel(alloc: std.mem.Allocator, spec: []const [2][]const u8) !*test_models.DeterministicModel {
    var outs = std.json.Array.init(alloc);
    for (spec) |pair| {
        try outs.append(try test_models.makeOutput(alloc, pair[0], try oneAction(alloc, pair[1]), 1.0));
    }
    return test_models.DeterministicModel.init(alloc, .{ .outputs = outs.items });
}

fn raiseOutput(alloc: std.mem.Allocator, err_name: []const u8, msgs: []const std.json.Value) !std.json.Value {
    var spec: std.json.ObjectMap = .empty;
    try spec.put(alloc, "error", .{ .string = err_name });
    if (msgs.len > 0) {
        var arr = std.json.Array.init(alloc);
        for (msgs) |m| try arr.append(m);
        try spec.put(alloc, "messages", .{ .array = arr });
    }
    var raise_action: std.json.ObjectMap = .empty;
    try raise_action.put(alloc, "raise", .{ .object = spec });
    var acts = std.json.Array.init(alloc);
    try acts.append(.{ .object = raise_action });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(alloc, "actions", .{ .array = acts });
    try extra.put(alloc, "cost", .{ .float = 1.0 });
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "role", .{ .string = "assistant" });
    try o.put(alloc, "content", .{ .string = err_name });
    try o.put(alloc, "extra", .{ .object = extra });
    return .{ .object = o };
}

fn formatErrorOutput(alloc: std.mem.Allocator) !std.json.Value {
    const fe = try helpers.parseJson(alloc,
        \\{"role":"user","content":"No tool calls found in the response.",
        \\ "extra":{"interrupt_type":"FormatError","cost":1.0}}
    );
    return raiseOutput(alloc, "FormatError", &[_]std.json.Value{fe});
}

fn makeAgent(alloc: std.mem.Allocator, model: *test_models.DeterministicModel, cfg: default_agent.AgentConfig) !*default_agent.DefaultAgent {
    const env = try local.LocalEnvironment.init(alloc, .{});
    return default_agent.DefaultAgent.init(alloc, model.interface(), env.interface(), cfg);
}

fn baseCfg() default_agent.AgentConfig {
    return .{ .system_template = "SYS", .instance_template = "Task: {{task}}", .cost_limit = 10.0 };
}

// ---------- AgentConfig ----------

test "AgentConfig defaults exactos de AgentConfig (pydantic)" {
    const c = default_agent.AgentConfig{};
    try std.testing.expectEqualStrings("", c.system_template);
    try std.testing.expectEqualStrings("", c.instance_template);
    try std.testing.expectEqual(@as(i64, 0), c.step_limit);
    try std.testing.expectEqual(@as(f64, 3.0), c.cost_limit);
    try std.testing.expectEqual(@as(i64, 0), c.wall_time_limit_seconds);
    try std.testing.expectEqual(@as(i64, 3), c.max_consecutive_format_errors);
    try std.testing.expect(c.output_path == null);
    try std.testing.expectEqualStrings("confirm", c.mode);
}

test "AgentConfig.fromValue lee claves conocidas e ignora desconocidas (extra=ignore)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try helpers.parseJson(a,
        \\{"system_template":"S","instance_template":"I","step_limit":2,"cost_limit":1.0,
        \\ "wall_time_limit_seconds":60,"max_consecutive_format_errors":5,"output_path":"/tmp/x.json",
        \\ "mode":"yolo","clave_chistosa":true}
    );
    const c = try default_agent.AgentConfig.fromValue(a, v);
    try std.testing.expectEqualStrings("S", c.system_template);
    try std.testing.expectEqual(@as(i64, 2), c.step_limit);
    try std.testing.expectEqual(@as(f64, 1.0), c.cost_limit);
    try std.testing.expectEqual(@as(i64, 60), c.wall_time_limit_seconds);
    try std.testing.expectEqual(@as(i64, 5), c.max_consecutive_format_errors);
    try std.testing.expectEqualStrings("/tmp/x.json", c.output_path.?);
    try std.testing.expectEqualStrings("yolo", c.mode);
}

test "AgentConfig.dump: las 7 claves de model_dump" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = default_agent.AgentConfig{ .system_template = "S", .instance_template = "I" };
    const d = try c.dump(a);
    try helpers.expectJsonEq(try helpers.parseJson(a,
        \\{"system_template":"S","instance_template":"I","step_limit":0,"cost_limit":3.0,
        \\ "wall_time_limit_seconds":0,"max_consecutive_format_errors":3,"output_path":null}
    ), d);
}

// ---------- flujo run ----------

test "run: finalización exitosa con COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{ .{ "echo hello", "echo 'hello world'" }, .{ "fin", SUBMIT } });
    const agent = try makeAgent(a, model, baseCfg());
    const info = try agent.run(a, "Echo hello world then finish", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("done\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqual(@as(u64, 2), agent.n_calls);
    // 6 mensajes: system, user, assistant, observación, assistant, exit
    try std.testing.expectEqual(@as(usize, 6), agent.messages.items.len);
    try std.testing.expectEqualStrings("system", helpers.str(agent.messages.items[0].object.get("role").?));
    try std.testing.expectEqualStrings("user", helpers.str(agent.messages.items[1].object.get("role").?));
    try std.testing.expectEqualStrings("assistant", helpers.str(agent.messages.items[2].object.get("role").?));
    try std.testing.expectEqualStrings("user", helpers.str(agent.messages.items[3].object.get("role").?));
    try std.testing.expectEqualStrings("assistant", helpers.str(agent.messages.items[4].object.get("role").?));
    try std.testing.expectEqualStrings("exit", helpers.str(agent.messages.items[5].object.get("role").?));
}

test "run: step_limit se cumple (LimitsExceeded)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{ .{ "1", "echo 'step1'" }, .{ "2", "echo 'step2'" } });
    var cfg = baseCfg();
    cfg.step_limit = 1;
    const agent = try makeAgent(a, model, cfg);
    const info = try agent.run(a, "Run multiple commands", null);
    try std.testing.expectEqualStrings("LimitsExceeded", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(u64, 1), agent.n_calls);
}

test "run: cost_limit se cumple" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo 'test'" }});
    var cfg = baseCfg();
    cfg.cost_limit = 0.5;
    const agent = try makeAgent(a, model, cfg);
    const info = try agent.run(a, "Test cost limit", null);
    try std.testing.expectEqualStrings("LimitsExceeded", helpers.str(info.object.get("exit_status").?));
}

test "run: timeout del entorno se observa y se recupera" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{
        .{ "lento", "sleep 5" },
        .{ "fin", "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'recovered'" },
    });
    const env = try local.LocalEnvironment.init(a, .{ .timeout = 1 });
    const agent = try default_agent.DefaultAgent.init(a, model.interface(), env.interface(), baseCfg());
    const info = try agent.run(a, "Test timeout handling", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("recovered\n", helpers.str(info.object.get("submission").?));
    var timed_out: usize = 0;
    for (agent.messages.items) |m| {
        if (std.mem.indexOf(u8, helpers.msgText(m), "timed out") != null) timed_out += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), timed_out);
}

test "run: timeout captura salida parcial del comando" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{
        .{ "calcula", "echo $((111*9)); sleep 10" },
        .{ "fin", "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'recovered'" },
    });
    const env = try local.LocalEnvironment.init(a, .{ .timeout = 1 });
    const agent = try default_agent.DefaultAgent.init(a, model.interface(), env.interface(), baseCfg());
    const info = try agent.run(a, "Test timeout with partial output", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("recovered\n", helpers.str(info.object.get("submission").?));
    // la observación del timeout contiene la salida parcial "999" y "timed out"
    var timed_out: usize = 0;
    for (agent.messages.items) |m| {
        const txt = helpers.msgText(m);
        if (std.mem.indexOf(u8, txt, "timed out") != null) {
            timed_out += 1;
            try std.testing.expect(std.mem.indexOf(u8, txt, "999") != null);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), timed_out);
}

test "run: múltiples pasos antes del submit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{
        .{ "1", "echo 'first'" },
        .{ "2", "echo 'second'" },
        .{ "3", "echo 'third'" },
        .{ "4", SUBMIT },
    });
    const agent = try makeAgent(a, model, baseCfg());
    const info = try agent.run(a, "Multi-step task", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(u64, 4), agent.n_calls);
    // 2 observaciones intermedias con first/second (la del submit es exit)
    const obs1 = helpers.msgText(agent.messages.items[3]);
    const obs2 = helpers.msgText(agent.messages.items[5]);
    try std.testing.expect(std.mem.indexOf(u8, obs1, "first") != null);
    try std.testing.expect(std.mem.indexOf(u8, obs2, "second") != null);
}

test "run: templates custom y render de task" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{
        .{ "t", "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'custom config works'" },
    });
    const agent = try makeAgent(a, model, .{
        .system_template = "You are a test assistant.",
        .instance_template = "Task: {{task}}. Return bash command.",
        .cost_limit = 10.0,
    });
    const info = try agent.run(a, "Test custom config", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("custom config works\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqualStrings("You are a test assistant.", helpers.msgText(agent.messages.items[0]));
    try std.testing.expect(std.mem.indexOf(u8, helpers.msgText(agent.messages.items[1]), "Test custom config") != null);
}

test "renderTemplate expone n_model_calls y model_cost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "t1", try noActions(a), 1.0));
    try outs.append(try test_models.makeOutput(a, "t2", try noActions(a), 1.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const agent = try makeAgent(a, model, baseCfg());
    try agent.addMessages(a, &[_]std.json.Value{
        try helpers.parseJson(a, "{\"role\":\"system\",\"content\":\"test\"}"),
        try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"test\"}"),
    });
    _ = try agent.query(a);
    _ = try agent.query(a);
    try std.testing.expectEqualStrings(
        "Calls: 2, Cost: 2.0",
        try agent.renderTemplate(a, "Calls: {{n_model_calls}}, Cost: {{model_cost}}"),
    );
}

test "getTemplateVars: config dump + env + model + runtime vars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", SUBMIT }});
    const agent = try makeAgent(a, model, baseCfg());
    _ = try agent.run(a, "mi tarea", null);
    const vars = try agent.getTemplateVars(a, null);
    try std.testing.expectEqualStrings("mi tarea", helpers.str(vars.object.get("task").?));
    try std.testing.expectEqualStrings("SYS", helpers.str(vars.object.get("system_template").?));
    try std.testing.expectEqual(@as(f64, 10.0), helpers.f64v(vars.object.get("cost_limit").?));
    try std.testing.expect(vars.object.get("elapsed_seconds").? == .integer);
    try std.testing.expectEqual(@as(i64, 1), helpers.i64v(vars.object.get("n_model_calls").?));
    // vars del modelo (config dump del DeterministicModel)
    try std.testing.expectEqualStrings("deterministic", helpers.str(vars.object.get("model_name").?));
    // vars del entorno (uname de LocalEnvironment)
    try std.testing.expect(vars.object.get("system") != null);
}

test "timestamps float en extra de assistant y observaciones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{ .{ "1", "echo 'test1'" }, .{ "2", SUBMIT } });
    const agent = try makeAgent(a, model, baseCfg());
    _ = try agent.run(a, "Test timestamps", null);
    for (agent.messages.items) |m| {
        const extra = m.object.get("extra") orelse continue;
        if (extra.object.get("timestamp")) |t| {
            try std.testing.expect(t == .float);
        }
    }
    try std.testing.expect(agent.messages.items[2].object.get("extra").?.object.get("timestamp").? == .float);
}

test "step agrega mensaje assistant + observación" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", "echo 'hello'" }});
    const agent = try makeAgent(a, model, baseCfg());
    try agent.addMessages(a, &[_]std.json.Value{
        try helpers.parseJson(a, "{\"role\":\"system\",\"content\":\"system message\"}"),
        try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"user message\"}"),
    });
    const before = agent.messages.items.len;
    try agent.step(a);
    try std.testing.expectEqual(before + 2, agent.messages.items.len);
    try std.testing.expectEqualStrings("assistant", helpers.str(agent.messages.items[agent.messages.items.len - 2].object.get("role").?));
    try std.testing.expect(std.mem.indexOf(u8, helpers.msgText(agent.messages.items[agent.messages.items.len - 1]), "returncode") != null);
}

test "run: wall_time_limit_seconds (TimeExceeded)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{ .{ "lento", "sleep 2" }, .{ "nunca", "echo 'unreachable'" } });
    var cfg = baseCfg();
    cfg.wall_time_limit_seconds = 1;
    const agent = try makeAgent(a, model, cfg);
    const info = try agent.run(a, "Test wall time limit", null);
    try std.testing.expectEqualStrings("TimeExceeded", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(u64, 1), agent.n_calls);
}

test "run: step/cost se evalúan ANTES que wall_time (LimitsExceeded gana)" {
    // default.py:132 chequea step/cost antes de default.py:140 (wall time)
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{ .{ "lento", "sleep 2" }, .{ "nunca", "echo x" } });
    var cfg = baseCfg();
    cfg.step_limit = 1;
    cfg.wall_time_limit_seconds = 1;
    const agent = try makeAgent(a, model, cfg);
    const info = try agent.run(a, "both limits", null);
    try std.testing.expectEqualStrings("LimitsExceeded", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(u64, 1), agent.n_calls);
}

test "run: acciones vacías continúan sin error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "sin acciones", try noActions(a), 1.0));
    try outs.append(try test_models.makeOutput(a, "fin", try oneAction(a, SUBMIT), 1.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const agent = try makeAgent(a, model, baseCfg());
    const info = try agent.run(a, "Test empty actions", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("done\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqual(@as(u64, 2), agent.n_calls);
}

test "run: errores de formato repetidos terminan en RepeatedFormatError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outs = std.json.Array.init(a);
    for (0..5) |_| try outs.append(try formatErrorOutput(a));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    var cfg = baseCfg();
    cfg.max_consecutive_format_errors = 2;
    const agent = try makeAgent(a, model, cfg);
    const info = try agent.run(a, "Test repeated format errors", null);
    try std.testing.expectEqualStrings("RepeatedFormatError", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(u64, 2), agent.n_calls);
    // últimos mensajes: fe, fe, exit RepeatedFormatError
    const last = agent.messages.items[agent.messages.items.len - 1];
    try std.testing.expectEqualStrings("exit", helpers.str(last.object.get("role").?));
    try std.testing.expectEqualStrings("RepeatedFormatError", helpers.str(last.object.get("extra").?.object.get("exit_status").?));
    // default.py:107-111: content = "RepeatedFormatError" y submission vacía
    try std.testing.expectEqualStrings("RepeatedFormatError", helpers.str(last.object.get("content").?));
    try std.testing.expectEqualStrings("", helpers.str(last.object.get("extra").?.object.get("submission").?));
}

test "run: un paso exitoso resetea el contador de format errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outs = std.json.Array.init(a);
    try outs.append(try formatErrorOutput(a));
    try outs.append(try test_models.makeOutput(a, "listing", try oneAction(a, "echo hello"), 1.0));
    try outs.append(try formatErrorOutput(a));
    try outs.append(try test_models.makeOutput(a, "done", try oneAction(a, "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho ok"), 1.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    var cfg = baseCfg();
    cfg.max_consecutive_format_errors = 2;
    const agent = try makeAgent(a, model, cfg);
    const info = try agent.run(a, "Test counter reset", null);
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("ok\n", helpers.str(info.object.get("submission").?));
}

test "run: format errors facturados cuentan para cost_limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outs = std.json.Array.init(a);
    for (0..5) |_| try outs.append(try formatErrorOutput(a));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    var cfg = baseCfg();
    cfg.cost_limit = 2.5;
    cfg.step_limit = 8;
    cfg.max_consecutive_format_errors = 0;
    const agent = try makeAgent(a, model, cfg);
    const info = try agent.run(a, "Test billed format errors", null);
    try std.testing.expectEqualStrings("LimitsExceeded", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(u64, 3), agent.n_calls);
    try std.testing.expectEqual(@as(f64, 3.0), agent.cost);
}

test "run: excepción no capturada -> exit con nombre del error y re-raise" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const traj = try std.fmt.allocPrint(a, "{s}/boom.traj.json", .{rel});

    var outs = std.json.Array.init(a);
    try outs.append(try raiseOutput(a, "CalculationBoom", &.{}));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    var cfg = baseCfg();
    cfg.output_path = traj;
    const agent = try makeAgent(a, model, cfg);
    try std.testing.expectError(error.CalculationBoom, agent.run(a, "boom", null));
    // mensaje exit con exit_status = nombre del error y traceback
    const last = agent.messages.items[agent.messages.items.len - 1];
    try std.testing.expectEqualStrings("exit", helpers.str(last.object.get("role").?));
    const extra = last.object.get("extra").?;
    try std.testing.expectEqualStrings("CalculationBoom", helpers.str(extra.object.get("exit_status").?));
    try std.testing.expectEqualStrings("", helpers.str(extra.object.get("submission").?));
    try std.testing.expect(extra.object.get("exception_str") != null);
    try std.testing.expect(extra.object.get("traceback") != null);
    // el finally guardó la trayectoria
    try std.testing.expect(helpers.fileExists(a, traj));
}

// ---------- serialize / save ----------

test "serialize: estructura completa mini-swe-agent-1.1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model = try textModel(a, &.{.{ "t", SUBMIT }});
    const agent = try makeAgent(a, model, baseCfg());
    _ = try agent.run(a, "task", null);
    const s = try agent.serialize(a, &.{});
    const info = s.object.get("info").?;
    try std.testing.expectEqualStrings("2.4.6", helpers.str(info.object.get("mini_version").?));
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("done\n", helpers.str(info.object.get("submission").?));
    const stats = info.object.get("model_stats").?;
    try std.testing.expectEqual(@as(f64, 1.0), helpers.f64v(stats.object.get("instance_cost").?));
    try std.testing.expectEqual(@as(i64, 1), helpers.i64v(stats.object.get("api_calls").?));
    const cfgi = info.object.get("config").?;
    try std.testing.expectEqualStrings("minisweagent.agents.default.DefaultAgent", helpers.str(cfgi.object.get("agent_type").?));
    try std.testing.expectEqualStrings("minisweagent.models.test_models.DeterministicModel", helpers.str(cfgi.object.get("model_type").?));
    try std.testing.expectEqualStrings("minisweagent.environments.local.LocalEnvironment", helpers.str(cfgi.object.get("environment_type").?));
    try std.testing.expect(cfgi.object.get("agent") != null);
    try std.testing.expect(cfgi.object.get("model") != null);
    try std.testing.expect(cfgi.object.get("environment") != null);
    try std.testing.expectEqualStrings("mini-swe-agent-1.1", helpers.str(s.object.get("trajectory_format").?));
    try std.testing.expectEqual(@as(usize, 4), s.object.get("messages").?.array.items.len);
}

test "save: escribe json indent=2, crea dirs padre y fusiona extra_dicts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const traj = try std.fmt.allocPrint(a, "{s}/a/b/test_trajectory.json", .{rel});

    const model = try textModel(a, &.{.{ "t", "echo 'test'" }});
    const agent = try makeAgent(a, model, baseCfg());
    try agent.addMessages(a, &[_]std.json.Value{
        try helpers.parseJson(a, "{\"role\":\"system\",\"content\":\"test system message\"}"),
        try helpers.parseJson(a, "{\"role\":\"user\",\"content\":\"test user message\"}"),
    });
    const extra = try helpers.parseJson(a, "{\"info\":{\"exit_status\":\"Submitted\",\"submission\":\"test result\"}}");
    _ = try agent.save(a, traj, &[_]std.json.Value{extra});

    try std.testing.expect(helpers.fileExists(a, traj));
    const raw = try helpers.readFileAlloc(a, traj);
    // indent=2
    try std.testing.expect(std.mem.startsWith(u8, raw, "{\n  \""));
    const data = try helpers.parseJson(a, raw);
    try std.testing.expectEqualStrings("test result", helpers.str(data.object.get("info").?.object.get("submission").?));
    try std.testing.expectEqualStrings("Submitted", helpers.str(data.object.get("info").?.object.get("exit_status").?));
    try std.testing.expectEqualStrings("mini-swe-agent-1.1", helpers.str(data.object.get("trajectory_format").?));
}

test "AGENT_TYPE_NAME exacto" {
    try std.testing.expectEqualStrings("minisweagent.agents.default.DefaultAgent", default_agent.AGENT_TYPE_NAME);
    _ = miniswe.Model;
}

test "AgentConfig: guard_destructive es opt-out y mode confirm no cambia el guard" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try helpers.parseJson(a,
        \\{"mode":"confirm"}
    );
    const cfg = try default_agent.AgentConfig.fromValue(a, value);
    try std.testing.expectEqualStrings("confirm", cfg.mode);
    try std.testing.expect(cfg.guard_destructive);

    const disabled = try helpers.parseJson(a,
        \\{"guard_destructive":false}
    );
    const cfg_off = try default_agent.AgentConfig.fromValue(a, disabled);
    try std.testing.expect(!cfg_off.guard_destructive);
}
