//! CONTRATO integration:agent-response-api-run — DefaultAgent +
//! LocalEnvironment + DeterministicResponseAPIToolcallModel con el config
//! builtin mini.yaml REAL. Rama response_api del fixture parametrizado de
//! tests/agents/test_default.py (upstream corre TODOS los tests del agente
//! con los tres tipos de modelo; este contrato cubre la tercera rama).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const config = miniswe.config;
const default_agent = miniswe.agents.default;
const test_models = miniswe.models.test_models;
const local = miniswe.environments.local;

fn raOutput(alloc: std.mem.Allocator, content: ?[]const u8, command: []const u8, id: []const u8) !std.json.Value {
    const acts = [_]std.json.Value{blk: {
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "command", .{ .string = command });
        try o.put(alloc, "tool_call_id", .{ .string = id });
        break :blk .{ .object = o };
    }};
    return test_models.makeResponseApiOutput(alloc, content, &acts);
}

const SUBMIT = "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'done'";

test "flujo response API con mini.yaml: observaciones function_call_output con JSON tojson" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try config.getConfigFromSpec(a, "mini", null);
    const agent_cfg = try default_agent.AgentConfig.fromValue(a, full.object.get("agent").?);

    var outs = std.json.Array.init(a);
    try outs.append(try raOutput(a, "corriendo", "echo 'hello'", "call_resp_0_0"));
    try outs.append(try raOutput(a, null, SUBMIT, "call_resp_1_0"));
    const model = try test_models.DeterministicResponseAPIToolcallModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});

    const agent = try default_agent.DefaultAgent.init(a, model.interface(), env.interface(), agent_cfg);
    const info = try agent.run(a, "task", null);

    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("done\n", helpers.str(info.object.get("submission").?));
    try std.testing.expectEqual(@as(u64, 2), agent.n_calls);

    // mensajes: system, user, assistant(response), function_call_output, assistant, exit
    try std.testing.expectEqual(@as(usize, 6), agent.messages.items.len);
    const obs = agent.messages.items[3];
    try std.testing.expectEqualStrings(
        "function_call_output",
        helpers.str(obs.object.get("type").?),
    );
    try std.testing.expectEqualStrings("call_resp_0_0", helpers.str(obs.object.get("call_id").?));
    // el output renderiza el template JSON de mini.yaml (tojson)
    const out_text = helpers.str(obs.object.get("output").?);
    try std.testing.expect(std.mem.indexOf(u8, out_text, "\"returncode\": 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_text, "\"output\": \"hello\\n\"") != null);

    // el mensaje assistant ES el objeto response completo (object=response)
    const assistant = agent.messages.items[2];
    try std.testing.expectEqualStrings("response", helpers.str(assistant.object.get("object").?));
    // system template de mini.yaml
    try std.testing.expect(std.mem.startsWith(
        u8,
        helpers.msgText(agent.messages.items[0]),
        "You are a helpful assistant that can interact with a computer.",
    ));
}

test "flujo response API: errores de formato repetidos -> RepeatedFormatError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try config.getConfigFromSpec(a, "mini", null);
    var agent_cfg = try default_agent.AgentConfig.fromValue(a, full.object.get("agent").?);
    agent_cfg.max_consecutive_format_errors = 2;

    const fe = try helpers.parseJson(a,
        \\{"type":"message","role":"user","content":[{"type":"input_text","text":"no calls"}],
        \\ "extra":{"interrupt_type":"FormatError","cost":1.0}}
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
    try o.put(a, "object", .{ .string = "response" });
    try o.put(a, "output", .{ .array = std.json.Array.init(a) });
    try o.put(a, "extra", .{ .object = extra });

    var outs = std.json.Array.init(a);
    for (0..5) |_| try outs.append(.{ .object = o });
    const model = try test_models.DeterministicResponseAPIToolcallModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});
    const agent = try default_agent.DefaultAgent.init(a, model.interface(), env.interface(), agent_cfg);
    const info = try agent.run(a, "task", null);
    try std.testing.expectEqualStrings("RepeatedFormatError", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqual(@as(u64, 2), agent.n_calls);
}
