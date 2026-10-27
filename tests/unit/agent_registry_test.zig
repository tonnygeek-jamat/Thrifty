//! CONTRATO unit:agent-registry — clon de minisweagent/agents/__init__.py
//! (_AGENT_MAPPING, get_agent con default_type y config kwargs).
const std = @import("std");
const miniswe = @import("miniswe");
const helpers = @import("test_helpers");
const agents = miniswe.agents;
const test_models = miniswe.models.test_models;
const local = miniswe.environments.local;

fn oneAction(alloc: std.mem.Allocator, command: []const u8) !std.json.Value {
    var arr = std.json.Array.init(alloc);
    var o: std.json.ObjectMap = .empty;
    try o.put(alloc, "command", .{ .string = command });
    try arr.append(.{ .object = o });
    return .{ .array = arr };
}

test "AGENT_SHORTCUTS exactos: default e interactive" {
    const got = agents.AGENT_SHORTCUTS;
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("default", got[0]);
    try std.testing.expectEqualStrings("interactive", got[1]);
}

test "resolveAgentClass: shortcuts ok; desconocido lanza UnknownAgent" {
    try std.testing.expectEqual(agents.AgentKind.default, try agents.resolveAgentClass("default"));
    try std.testing.expectEqual(agents.AgentKind.interactive, try agents.resolveAgentClass("interactive"));
    try std.testing.expectError(error.UnknownAgent, agents.resolveAgentClass("bogus"));
}

test "getAgent: default_type interactive construye InteractiveAgent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "x", try oneAction(a, "echo"), 1.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});
    const NoopIO = struct {
        fn readLine(ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?[]const u8 {
            _ = ctx;
            _ = alloc;
            return "";
        }
        fn write(ctx: *anyopaque, bytes: []const u8) void {
            _ = ctx;
            _ = bytes;
        }
    };
    var io_ctx: u8 = 0;
    const io = agents.interactive.IO{ .ctx = &io_ctx, .readLine = NoopIO.readLine, .write = NoopIO.write };
    const instance = try agents.getAgent(a, model.interface(), env.interface(), try helpers.parseJson(a, "{}"), "interactive", io);
    try std.testing.expect(instance == .interactive);
    const s = try instance.save(a, null, &.{});
    try std.testing.expectEqualStrings(
        "minisweagent.agents.interactive.InteractiveAgent",
        helpers.str(s.object.get("info").?.object.get("config").?.object.get("agent_type").?),
    );
}

test "getAgent: agent_class del config pisa al default y consume la clave" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(a, "x", try oneAction(a, "echo"), 1.0));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});
    const cfg = try helpers.parseJson(a,
        \\{"agent_class":"default","system_template":"S","instance_template":"T: {{task}}","cost_limit":10.0}
    );
    const instance = try agents.getAgent(a, model.interface(), env.interface(), cfg, "interactive", null);
    try std.testing.expect(instance == .default);
    // la clave agent_class ya no forma parte del config del agente
    const dump = try instance.default.config.dump(a);
    try std.testing.expect(dump.object.get("agent_class") == null);
    try std.testing.expectEqualStrings("S", instance.default.config.system_template);
}

test "getAgent + AgentInstance.run flujo mínimo (default)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var outs = std.json.Array.init(a);
    try outs.append(try test_models.makeOutput(
        a,
        "fin",
        try oneAction(a, "echo 'COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT'\necho 'listo'"),
        1.0,
    ));
    const model = try test_models.DeterministicModel.init(a, .{ .outputs = outs.items });
    const env = try local.LocalEnvironment.init(a, .{});
    const cfg = try helpers.parseJson(a,
        \\{"agent_class":"default","system_template":"S","instance_template":"T: {{task}}","cost_limit":10.0}
    );
    const instance = try agents.getAgent(a, model.interface(), env.interface(), cfg, "interactive", null);
    const info = try instance.run(a, "mi tarea");
    try std.testing.expectEqualStrings("Submitted", helpers.str(info.object.get("exit_status").?));
    try std.testing.expectEqualStrings("listo\n", helpers.str(info.object.get("submission").?));
}
