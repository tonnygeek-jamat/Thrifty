//! CONTRATO integration:agent-toolcall-run — DefaultAgent + LocalEnvironment +
//! DeterministicToolcallModel con el config builtin mini.yaml REAL (v2, toolcalls).
//! Observaciones JSON con tojson, RepeatedFormatError y format errors facturados.
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const config = miniswe.config;
const default_agent = miniswe.agents.default;
const test_models = miniswe.models.test_models;
const local = miniswe.environments.local;

fn tcOutput(alloc: std.mem.Allocator, content: ?[]const u8, command: []const u8, id: []const u8) !std.json.Value {
    var args: std.json.ObjectMap = .empty;
    try args.put(alloc, "command", .{ .string = command });
    var fnv: std.json.ObjectMap = .empty;
    try fnv.put(alloc, "name", .{ .string = "bash" });
    try fnv.put(alloc, "arguments", .{ .object = args });
    var tc: std.json.ObjectMap = .empty;
    try tc.put(alloc, "id", .{ .string = id });
    try tc.put(alloc, "type", .{ .string = "function" });
    try tc.put(alloc, "function", .{ .object = fnv });
    var tcs = std.json.Array.init(alloc);
    try tcs.append(.{ .object = tc });

    var act: std.json.ObjectMap = .empty;
    try act.put(alloc, "command", .{ .string = command });
    try act.put(alloc, "tool_call_id", .{ .string = id });
    var acts = std.json.Array.init(alloc);
    try acts.append(.{ .object = act });
    return test_models.makeToolcallOutput(alloc, content, .{ .array = tcs }, .{ .array = acts });
}

const SUBMIT = "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'done'";

test "flujo toolcall con mini.yaml: observaciones role=tool con JSON tojson" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try config.getConfigFromSpec(a, "mini", null);
    const agent_cfg = try default_agent.AgentConfig.fromValue(a, full.object.get("agent").?);

    var outs = std.json.Array.init(a);
    try outs.append(try tcOutput(a, "corriendo", "echo 'hello'", "call_1"));
    try outs.append(try tcOutput(a, null, SUBMIT, "call_2"));
    const model = try test_models.DeterministicToolcallModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});

    const agent = try default_agent.DefaultAgent.init(a, model.interface(), env.interface(), agent_cfg);
    const info = try agent.run(a, "task", null);

    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("done\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqual(@as(u64, 2), agent.n_calls);

    // mensajes: system, user, assistant, tool, assistant, exit
    try std.testing.expectEqual(@as(usize, 6), agent.messages.items.len);
    const obs = agent.messages.items[3];
    try std.testing.expectEqualStrings("tool", helpers.str(obs.object.get("role").?));
    try std.testing.expectEqualStrings("call_1", helpers.str(obs.object.get("tool_call_id").?));
    const content = helpers.str(obs.object.get("content").?);
    // template JSON de mini.yaml con tojson
    try std.testing.expect(std.mem.indexOf(u8, content, "\"returncode\": 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"output\": \"hello\\n\"") != null);

    // system template de mini.yaml
    try std.testing.expect(std.mem.startsWith(
        u8,
        helpers.msgText(agent.messages.items[0]),
        "You are a helpful assistant that can interact with a computer.",
    ));
}

test "mini.yaml: errores de formato repetidos -> RepeatedFormatError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try config.getConfigFromSpec(a, "mini", null);
    var agent_cfg = try default_agent.AgentConfig.fromValue(a, full.object.get("agent").?);
    agent_cfg.max_consecutive_format_errors = 2;

    const fe = try helpers.parseJson(a,
        \\{"role":"user","content":"No tool calls found in the response.","extra":{"interrupt_type":"FormatError","cost":1.0}}
    );
    var raise_action: std.json.ObjectMap = .empty;
    var spec: std.json.ObjectMap = .empty;
    try spec.put(a, "error", .{ .string = "FormatError" });
    var msgs = std.json.Array.init(a);
    try msgs.append(fe);
    try spec.put(a, "messages", .{ .array = msgs });
    try raise_action.put(a, "raise", .{ .object = spec });
    var acts = std.json.Array.init(a);
    try acts.append(.{ .object = raise_action });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(a, "actions", .{ .array = acts });
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "role", .{ .string = "assistant" });
    try o.put(a, "content", .{ .string = "truncado" });
    try o.put(a, "extra", .{ .object = extra });

    var outs = std.json.Array.init(a);
    for (0..5) |_| try outs.append(.{ .object = o });
    const model = try test_models.DeterministicToolcallModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});
    const agent = try default_agent.DefaultAgent.init(a, model.interface(), env.interface(), agent_cfg);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("RepeatedFormatError", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(u64, 2), agent.n_calls);
}

test "mini.yaml: format errors facturados cuentan para cost_limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try config.getConfigFromSpec(a, "mini", null);
    var agent_cfg = try default_agent.AgentConfig.fromValue(a, full.object.get("agent").?);
    agent_cfg.cost_limit = 2.5;
    agent_cfg.step_limit = 8;
    agent_cfg.max_consecutive_format_errors = 0;

    const fe = try helpers.parseJson(a,
        \\{"role":"user","content":"No tool calls found in the response.","extra":{"interrupt_type":"FormatError","cost":1.0}}
    );
    var raise_action: std.json.ObjectMap = .empty;
    var spec: std.json.ObjectMap = .empty;
    try spec.put(a, "error", .{ .string = "FormatError" });
    var msgs = std.json.Array.init(a);
    try msgs.append(fe);
    try spec.put(a, "messages", .{ .array = msgs });
    try raise_action.put(a, "raise", .{ .object = spec });
    var acts = std.json.Array.init(a);
    try acts.append(.{ .object = raise_action });
    var extra: std.json.ObjectMap = .empty;
    try extra.put(a, "actions", .{ .array = acts });
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "role", .{ .string = "assistant" });
    try o.put(a, "content", .{ .string = "truncado" });
    try o.put(a, "extra", .{ .object = extra });

    var outs = std.json.Array.init(a);
    for (0..5) |_| try outs.append(.{ .object = o });
    const model = try test_models.DeterministicToolcallModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});
    const agent = try default_agent.DefaultAgent.init(a, model.interface(), env.interface(), agent_cfg);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("LimitsExceeded", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(u64, 3), agent.n_calls);
    try std.testing.expectEqual(@as(f64, 3.0), agent.cost);
}
