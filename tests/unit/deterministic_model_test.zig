//! CONTRATO unit:deterministic-model — clon exacto de minisweagent/models/test_models.py
//! (make_output/make_toolcall_output/make_response_api_output, DeterministicModel
//! y variantes toolcall/response-API, acciones especiales /sleep, /warning, raise).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const exceptions = miniswe.exceptions;
const models = miniswe.models;
const test_models = miniswe.models.test_models;

fn emptyMsgs() []const std.json.Value {
    return &[_]std.json.Value{};
}

fn actions(alloc: std.mem.Allocator, command: []const u8) !std.json.Value {
    var arr = std.json.Array.init(alloc);
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", .{ .string = command });
    try arr.append(.{ .object = o });
    return .{ .array = arr };
}

test "default_observation_template exacto" {
    try std.testing.expectEqualStrings(
        "{% if output.exception_info %}<exception>{{output.exception_info}}</exception>\n{% endif %}<returncode>{{output.returncode}}</returncode>\n<output>\n{{output.output}}</output>",
        test_models.default_observation_template,
    );
}

test "makeOutput: {role, content, extra{actions, cost, timestamp}}" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try test_models.makeOutput(a, "pensando", try actions(a, "echo hi"), 1.5);
    try std.testing.expectEqualStrings("assistant", helpers.str(out.object.get("role").?));
    try std.testing.expectEqualStrings("pensando", helpers.str(out.object.get("content").?));
    const extra = out.object.get("extra").?;
    try std.testing.expectEqual(@as(f64, 1.5), helpers.f64v(extra.object.get("cost").?));
    try std.testing.expect(extra.object.get("timestamp").? == .float);
    try std.testing.expectEqual(@as(usize, 1), extra.object.get("actions").?.array.items.len);
}

test "makeToolcallOutput: content null + tool_calls + cost 1.0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tcs = try helpers.parseJson(a,
        \\[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{\"command\": \"ls\"}"}}]
    );
    const acts = try helpers.parseJson(a, "[{\"command\":\"ls\",\"tool_call_id\":\"c1\"}]");
    const out = try test_models.makeToolcallOutput(a, null, tcs, acts);
    try std.testing.expectEqualStrings("assistant", helpers.str(out.object.get("role").?));
    try std.testing.expect(out.object.get("content").? == .null);
    try std.testing.expect(out.object.get("tool_calls") != null);
    const extra = out.object.get("extra").?;
    try std.testing.expectEqual(@as(f64, 1.0), helpers.f64v(extra.object.get("cost").?));
    try std.testing.expectEqual(@as(usize, 1), extra.object.get("actions").?.array.items.len);
}

test "makeResponseApiOutput: objeto response con message + function_call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const acts = try helpers.parseJson(a, "[{\"command\":\"ls\",\"tool_call_id\":\"call_resp_0_0\"}]");
    const out = try test_models.makeResponseApiOutput(a, "texto", acts);
    try std.testing.expectEqualStrings("response", helpers.str(out.object.get("object").?));
    const items = out.object.get("output").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("message", helpers.str(items[0].object.get("type").?));
    try std.testing.expectEqualStrings(
        "texto",
        helpers.str(items[0].object.get("content").?.array.items[0].object.get("text").?),
    );
    try std.testing.expectEqualStrings("function_call", helpers.str(items[1].object.get("type").?));
    try std.testing.expectEqualStrings("bash", helpers.str(items[1].object.get("name").?));
    try std.testing.expectEqualStrings("call_resp_0_0", helpers.str(items[1].object.get("call_id").?));
}

test "DeterministicModel: devuelve outputs en secuencia y cobra cost_per_call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    models.resetGlobalStatsForTests();
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "uno", try actions(a, "echo 1"), 1.0));
    try outs.append(try test_models.makeOutput(a, "dos", try actions(a, "echo 2"), 1.0));
    const m = try test_models.DeterministicModel.init(a, .{
        .outputs = outs.items,
        .cost_per_call = 2.0,
    });
    var ib = exceptions.InterruptBuffer{};
    const m1 = try m.query(a, emptyMsgs(), &ib);
    const m2 = try m.query(a, emptyMsgs(), &ib);
    try std.testing.expectEqualStrings("uno", helpers.str(m1.object.get("content").?));
    try std.testing.expectEqualStrings("dos", helpers.str(m2.object.get("content").?));
    // stats globales: 2 llamadas * 2.0
    try std.testing.expectEqual(@as(f64, 4.0), models.globalStats().cost());
    models.resetGlobalStatsForTests();
}

test "DeterministicModel: /sleep consume el output y avanza al siguiente sin cobrar" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    models.resetGlobalStatsForTests();
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "durmiendo", try actions(a, "/sleep 0.01"), 1.0));
    try outs.append(try test_models.makeOutput(a, "real", try actions(a, "echo"), 1.0));
    const m = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    var ib = exceptions.InterruptBuffer{};
    const m1 = try m.query(a, emptyMsgs(), &ib);
    try std.testing.expectEqualStrings("real", helpers.str(m1.object.get("content").?));
    // solo se cobró el output retornado
    try std.testing.expectEqual(@as(u64, 1), models.globalStats().nCalls());
    models.resetGlobalStatsForTests();
}

test "DeterministicModel: /warning consume el output y avanza" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    models.resetGlobalStatsForTests();
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "aviso", try actions(a, "/warning cuidado"), 1.0));
    try outs.append(try test_models.makeOutput(a, "siguiente", try actions(a, "echo"), 1.0));
    const m = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    var ib = exceptions.InterruptBuffer{};
    const m1 = try m.query(a, emptyMsgs(), &ib);
    try std.testing.expectEqualStrings("siguiente", helpers.str(m1.object.get("content").?));
    models.resetGlobalStatsForTests();
}

test "DeterministicModel: acción raise propaga el error con sus mensajes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    models.resetGlobalStatsForTests();
    const fe_msg = try helpers.parseJson(a,
        \\{"role":"user","content":"No tool calls found in the response.",
        \\ "extra":{"interrupt_type":"FormatError","cost":1.0}}
    );
    var raise_action: std.json.ObjectMap = .empty;
    var spec: std.json.ObjectMap = .empty;
    try spec.put(a, "error", .{ .string = "FormatError" });
    var arr = std.json.Array.init(a);
    try arr.append(fe_msg);
    try spec.put(a, "messages", .{ .array = arr });
    try raise_action.put(a, "raise", .{ .object = spec });

    var acts = std.json.Array.init(a);
    try acts.append(.{ .object = raise_action });
    var outs = std.json.Array.init(a);
    var extra: std.json.ObjectMap = .empty;
    try extra.put(a, "actions", .{ .array = acts });
    try extra.put(a, "cost", .{ .float = 1.0 });
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "role", .{ .string = "assistant" });
    try o.put(a, "content", .{ .string = "fallo" });
    try o.put(a, "extra", .{ .object = extra });
    try outs.append(.{ .object = o });

    const m = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    var ib = exceptions.InterruptBuffer{};
    const r = m.query(a, emptyMsgs(), &ib);
    try std.testing.expectError(error.FormatError, r);
    const interrupt = ib.take().?;
    try std.testing.expect(interrupt.err == error.FormatError);
    try helpers.expectJsonEq(fe_msg, interrupt.messages[0]);
    models.resetGlobalStatsForTests();
}

test "DeterministicModel: format_observation_messages (formato texto) con template default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try test_models.DeterministicModel.init(a, .{
        .outputs = &[_]std.json.Value{try test_models.makeOutput(a, "x", try actions(a, "echo"), 1.0)},
    });
    const message = try helpers.parseJson(a,
        \\{"role":"assistant","content":"x","extra":{"actions":[{"command":"echo hi"}]}}
    );
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"hi\n","returncode":0,"exception_info":""}
    )};
    const msgs = try m.formatObservationMessages(a, message, &outputs, null);
    try std.testing.expectEqual(@as(usize, 1), msgs.len);
    try std.testing.expectEqualStrings("user", helpers.str(msgs[0].object.get("role").?));
    try std.testing.expectEqualStrings(
        "<returncode>0</returncode>\n<output>\nhi\n</output>",
        helpers.str(msgs[0].object.get("content").?),
    );
    try std.testing.expect(msgs[0].object.get("extra").?.object.get("timestamp").? == .float);
}

test "DeterministicModel: getTemplateVars y serialize" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try test_models.DeterministicModel.init(a, .{
        .outputs = &[_]std.json.Value{try test_models.makeOutput(a, "x", try actions(a, "echo"), 1.0)},
        .cost_per_call = 0.5,
    });
    const vars = try m.getTemplateVars(a);
    try std.testing.expectEqualStrings("deterministic", helpers.str(vars.object.get("model_name").?));
    try std.testing.expectEqual(@as(f64, 0.5), helpers.f64v(vars.object.get("cost_per_call").?));
    try std.testing.expect(vars.object.get("outputs") != null);
    try std.testing.expect(vars.object.get("observation_template") != null);
    try std.testing.expect(vars.object.get("multimodal_regex") != null);

    const s = try m.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.models.test_models.DeterministicModel",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("model_type").?),
    );
    // model dump fiel a model_dump() de pydantic: defaults SIEMPRE presentes
    // (también cuando el modelo se construye con struct literal, como aquí).
    const mc = s.object.get("info").?.object.get("config").?.object.get("model").?;
    try std.testing.expectEqualStrings("deterministic", helpers.str(mc.object.get("model_name").?));
    try std.testing.expectEqual(@as(f64, 0.5), helpers.f64v(mc.object.get("cost_per_call").?));
    try std.testing.expectEqualStrings(
        test_models.default_observation_template,
        helpers.str(mc.object.get("observation_template").?),
    );
    try std.testing.expectEqualStrings("", helpers.str(mc.object.get("multimodal_regex").?));
    // los outputs reales van en el dump (no una lista vacía)
    const dumped = mc.object.get("outputs").?;
    try std.testing.expect(dumped == .array);
    try std.testing.expectEqual(@as(usize, 1), dumped.array.items.len);
    try std.testing.expectEqualStrings("x", helpers.str(dumped.array.items[0].object.get("content").?));
}

test "DeterministicConfig.fromValue: defaults y overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try helpers.parseJson(a, "{\"outputs\":[],\"cost_per_call\":0.25,\"model_name\":\"mi-det\"}");
    const cfg = try test_models.DeterministicConfig.fromValue(a, v);
    try std.testing.expectEqualStrings("mi-det", cfg.model_name);
    try std.testing.expectEqual(@as(f64, 0.25), cfg.cost_per_call);
    try std.testing.expectEqualStrings(test_models.default_observation_template, cfg.observation_template);
    try std.testing.expectEqualStrings("", cfg.multimodal_regex);
    try std.testing.expectEqual(@as(usize, 0), cfg.outputs.len);
}

test "DeterministicToolcallModel: observaciones formato toolcall con tool_call_id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tcs = try helpers.parseJson(a,
        \\[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{\"command\": \"echo hi\"}"}}]
    );
    const acts = try helpers.parseJson(a, "[{\"command\":\"echo hi\",\"tool_call_id\":\"c1\"}]");
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeToolcallOutput(a, "corriendo", tcs, acts));
    const m = try test_models.DeterministicToolcallModel.init(a, .{ .outputs = outs.items });
    const message = try helpers.parseJson(a,
        \\{"role":"assistant","content":"corriendo","extra":{"actions":[{"command":"echo hi","tool_call_id":"c1"}]}}
    );
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"hi\n","returncode":0,"exception_info":""}
    )};
    const msgs = try m.formatObservationMessages(a, message, &outputs, null);
    try std.testing.expectEqualStrings("tool", helpers.str(msgs[0].object.get("role").?));
    try std.testing.expectEqualStrings("c1", helpers.str(msgs[0].object.get("tool_call_id").?));
    const s = try m.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.models.test_models.DeterministicToolcallModel",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("model_type").?),
    );
}

test "DeterministicToolcallModel: padding not_executed cuando no hay outputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outs = std.json.Array.init(a);
    const acts = try helpers.parseJson(a, "[{\"command\":\"x\",\"tool_call_id\":\"c9\"}]");
    try outs.append(try test_models.makeToolcallOutput(a, null, try helpers.arrayOf(a, &.{}), acts));
    const m = try test_models.DeterministicToolcallModel.init(a, .{ .outputs = outs.items });
    const message = try helpers.parseJson(a,
        \\{"role":"assistant","content":null,"extra":{"actions":[{"command":"x","tool_call_id":"c9"}]}}
    );
    const msgs = try m.formatObservationMessages(a, message, &[_]std.json.Value{}, null);
    try std.testing.expectEqual(@as(usize, 1), msgs.len);
    const extra = msgs[0].object.get("extra").?;
    try std.testing.expectEqual(@as(i64, -1), helpers.i64v(extra.object.get("returncode").?));
    try std.testing.expectEqualStrings("action was not executed", helpers.str(extra.object.get("exception_info").?));
}

test "DeterministicResponseAPIToolcallModel: model_type y observaciones con call_id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const acts = try helpers.parseJson(a, "[{\"command\":\"ls\",\"tool_call_id\":\"call_resp_0_0\"}]");
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeResponseApiOutput(a, null, acts));
    const m = try test_models.DeterministicResponseAPIToolcallModel.init(a, .{ .outputs = outs.items });
    const message = try helpers.parseJson(a,
        \\{"object":"response","extra":{"actions":[{"command":"ls","tool_call_id":"call_resp_0_0"}]}}
    );
    const outputs = [_]std.json.Value{try helpers.parseJson(a,
        \\{"output":"file1\n","returncode":0,"exception_info":""}
    )};
    const msgs = try m.formatObservationMessages(a, message, &outputs, null);
    try std.testing.expectEqual(@as(usize, 1), msgs.len);
    // function_call_output lleva la salida bajo "output" (no bajo "content"),
    // tal como fijan actions_toolcall_response y integration:agent-response-api-run.
    try std.testing.expect(std.mem.indexOf(u8, helpers.str(msgs[0].object.get("output").?), "file1") != null);
    const s = try m.serialize(a);
    try std.testing.expectEqualStrings(
        "minisweagent.models.test_models.DeterministicResponseAPIToolcallModel",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("model_type").?),
    );
}

test "interface() expone el protocolo Model" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    models.resetGlobalStatsForTests();
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "por interfaz", try actions(a, "echo"), 1.0));
    const m = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const iface = m.interface();
    var ib = exceptions.InterruptBuffer{};
    const msg = try iface.query(a, emptyMsgs(), &ib);
    try std.testing.expectEqualStrings("por interfaz", helpers.str(msg.object.get("content").?));
    _ = try iface.getTemplateVars(a);
    _ = try iface.serialize(a);
    models.resetGlobalStatsForTests();
}
